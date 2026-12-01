#!/usr/bin/env bash
#
# digen-bot 单节点安装/升级脚本（不编译、不构建镜像）。
#
#   sudo ./install.sh install                  # 首次安装
#   sudo ./install.sh upgrade                  # 升级到当前 VERSION
#   sudo ./install.sh upgrade --version vX     # 升级/回滚到指定版本
#   sudo ./install.sh check                    # 只读检查
#   sudo ./install.sh login --username robot   # 写入 Docker Hub 凭据
#   sudo ./install.sh uninstall [--purge]      # 卸载
#
# 产物来自 Docker Hub：
#   <registry>/digen-bot-release:<version>   二进制 + systemd unit + 本脚本
#   <registry>/digen-vm-base:<version>       qcow2 + vmlinuz + initrd
#
# 默认 registry 是 docker.io/deppcyan，可在 deploy/digen-bot.env 或命令行覆盖。
# 节点只需要 Docker（用于拉取制品）、QEMU 和 nft/iptables。
# workspace 主数据在节点本地盘（DIGEN_WORKSPACE_ROOT，建议 btrfs），
# guest 经 virtio-9p 挂载为 /data；S3 / NFS 只作为 restic 备份后端。
set -euo pipefail

# 解析 symlink，保证从任意路径调用时都能找到脚本旁边的 release 文件。
if [ -n "${BASH_SOURCE[0]:-}" ]; then
    SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
    SELF_DIR="$(cd "$(dirname "$SELF_PATH")" && pwd)"
else
    SELF_DIR="$PWD"
fi

ENV_DIR="/etc/digen-bot"
ENV_FILE="$ENV_DIR/digen-bot.env"
DOCKER_CONFIG_DIR="${DOCKER_CONFIG:-$ENV_DIR/docker}"
UNIT_DIR="/etc/systemd/system"
BIN_DIR="/usr/local/bin"
SERVICE="digen-bot.service"
NET_SERVICE="digen-net.service"

REGISTRY="${DIGEN_REGISTRY:-docker.io/deppcyan}"
STATE_DIR="${DIGEN_STATE_DIR:-/var/lib/digen-bot}"
VM_DIR="${DIGEN_VM_DIR:-$STATE_DIR/vm}"
BASE_DIR="$VM_DIR/base"
VERSION=""
RELEASE_REF=""
BASE_REF=""
LOCAL_DIR=""
LOGIN_USER=""
ENV_FILE_OVERRIDE=""
REGISTRY_CLI=0

COMMAND="install"
NO_DEPS=0
NO_START=0
SKIP_BASE=0
STAGE_BASE=0
FORCE_BASE=0
UPDATE_WORKSPACES=0
PURGE=0

# workspace 备份后端（首次 install 时选择；s3 | nfs | none | existing）。
# 命令行参数优先，其次 DIGEN_* 环境变量；AK/SK 只走环境变量或隐藏输入。
BACKUP_BACKEND=""
BACKUP_REPO_ID=""
BACKUP_S3_ENDPOINT=""
BACKUP_S3_BUCKET=""
BACKUP_S3_PREFIX=""
BACKUP_S3_REGION=""
BACKUP_NFS_PATH=""
BACKUP_AK=""
BACKUP_SK=""
BACKUP_REPO_DEFAULT=1
NODE_REGION=""
BACKUP_REPOS_FILE=""
NEED_RESTIC=0

log()  { printf '\033[1;34m[digen]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ ok ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
用法:
  sudo $0 [install|upgrade|check|rollback|uninstall|login] [选项]

命令:
  install     首次安装或修复：拉取 release/base、装 systemd、生成 env、启动。
  upgrade     升级/切换版本：拉取新 release，默认同时切换 base。
  rollback    同 upgrade，语义化别名；用 --version <旧版本>。
  check       只读检查环境、配置、base、服务和健康状态。
  login       把 Docker Hub 凭据写入 $DOCKER_CONFIG_DIR/config.json。
  uninstall   停止并移除服务和二进制；--purge 同时删除 state/env。

选项:
  --version VER        发布版本（默认读脚本旁的 VERSION 文件）
  --release-ref REF    完整 release 镜像引用（默认 \$REGISTRY/digen-bot-release:VER）
  --base-ref REF       完整 base 镜像引用（默认 \$REGISTRY/digen-vm-base:VER）
  --registry REG       默认 docker.io/deppcyan
  --docker-config DIR  Docker 凭据目录（默认 /etc/digen-bot/docker）
  --local-dir DIR      使用已解包的 release 目录，不拉 release 镜像
  --skip-base          不拉取、不切换 VM base
  --stage-base         拉取 base 但不切换 current 符号链
  --force-base         同版本 base 已存在时也覆盖（默认保留）
  --update-workspaces  安装完成后执行 update-workspaces.sh --yes
  --no-deps            不自动 apt 安装依赖
  --no-start           只安装文件，不 enable/restart systemd
  --username USER      login 用户名（密码/OAT 从 stdin 读）
  --env-file PATH      覆盖默认 $ENV_FILE
  --backup-backend K   workspace 备份后端: s3 | nfs | none（不给则交互选择）
  --backup-repo-id ID  repo id（默认 s3-wasabi / nfs-<region>）
  --backup-endpoint U  S3 endpoint（必须带 http(s)://）
  --backup-bucket B    S3 bucket
  --backup-prefix P    S3 prefix（默认 persistent/bot-workspaces）
  --backup-region R    S3 region（可选）
  --backup-nfs-path P  NFS/本地目录 repo 路径（nfs 后端必填）
  --backup-not-default 不把该 repo 设为本 region 的默认后端
  -h, --help           显示帮助

环境:
  DIGEN_REGISTRY, DIGEN_ENV_FILE, DOCKER_CONFIG
  DIGEN_BACKUP_BACKEND, DIGEN_BACKUP_REPO_ID, DIGEN_BACKUP_S3_ENDPOINT,
  DIGEN_BACKUP_S3_BUCKET, DIGEN_BACKUP_S3_PREFIX, DIGEN_BACKUP_S3_REGION,
  DIGEN_BACKUP_NFS_PATH, DIGEN_BACKUP_AK, DIGEN_BACKUP_SK,
  DIGEN_NODE_REGION, DIGEN_RESTIC_PASSWORD

  AK/SK 不接受命令行参数（避免 ps / history 泄露），只能用环境变量或交互输入。
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        install|upgrade|check|rollback|uninstall|login) COMMAND="$1" ;;
        --version) VERSION="${2:?--version 需要参数}"; shift ;;
        --release-ref) RELEASE_REF="${2:?--release-ref 需要参数}"; shift ;;
        --base-ref) BASE_REF="${2:?--base-ref 需要参数}"; shift ;;
        --registry) REGISTRY="${2:?--registry 需要参数}"; REGISTRY_CLI=1; shift ;;
        --docker-config) DOCKER_CONFIG_DIR="${2:?--docker-config 需要参数}"; shift ;;
        --local-dir) LOCAL_DIR="${2:?--local-dir 需要参数}"; shift ;;
        --env-file) ENV_FILE_OVERRIDE="${2:?--env-file 需要参数}"; shift ;;
        --skip-base) SKIP_BASE=1 ;;
        --stage-base) STAGE_BASE=1 ;;
        --force-base) FORCE_BASE=1 ;;
        --update-workspaces) UPDATE_WORKSPACES=1 ;;
        --no-deps) NO_DEPS=1 ;;
        --no-start) NO_START=1 ;;
        --purge) PURGE=1 ;;
        --username) LOGIN_USER="${2:?--username 需要参数}"; shift ;;
        --backup-backend) BACKUP_BACKEND="${2:?--backup-backend 需要参数}"; shift ;;
        --backup-repo-id) BACKUP_REPO_ID="${2:?--backup-repo-id 需要参数}"; shift ;;
        --backup-endpoint) BACKUP_S3_ENDPOINT="${2:?--backup-endpoint 需要参数}"; shift ;;
        --backup-bucket) BACKUP_S3_BUCKET="${2:?--backup-bucket 需要参数}"; shift ;;
        --backup-prefix) BACKUP_S3_PREFIX="${2:?--backup-prefix 需要参数}"; shift ;;
        --backup-region) BACKUP_S3_REGION="${2:?--backup-region 需要参数}"; shift ;;
        --backup-nfs-path) BACKUP_NFS_PATH="${2:?--backup-nfs-path 需要参数}"; shift ;;
        --backup-not-default) BACKUP_REPO_DEFAULT=0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数: $1（用 --help 查看用法）" ;;
    esac
    shift
done

[ -n "$ENV_FILE_OVERRIDE" ] && ENV_FILE="$ENV_FILE_OVERRIDE"
[ -n "${DIGEN_ENV_FILE:-}" ] && [ -z "$ENV_FILE_OVERRIDE" ] && ENV_FILE="$DIGEN_ENV_FILE"
export DOCKER_CONFIG="$DOCKER_CONFIG_DIR"

check_root() {
    [ "$(id -u)" -eq 0 ] || die "需要 root：请用 sudo $0"
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

make_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
    else
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

docker_run() {
    DOCKER_CONFIG="$DOCKER_CONFIG_DIR" docker "$@"
}

# ---------------------------------------------------------------- dependencies

ensure_kvm_module() {
    [ -e /dev/kvm ] && return 0
    command -v modprobe >/dev/null 2>&1 || { warn "/dev/kvm 不存在，QEMU 可能无法使用 KVM"; return 0; }
    modprobe kvm 2>/dev/null || true
    if grep -q AuthenticAMD /proc/cpuinfo 2>/dev/null; then
        modprobe kvm_amd 2>/dev/null || true
    else
        modprobe kvm_intel 2>/dev/null || true
    fi
    [ -e /dev/kvm ] || warn "/dev/kvm 不存在：QEMU 可能无法使用 KVM 加速"
}

ensure_docker() {
    mkdir -p "$DOCKER_CONFIG_DIR"
    chmod 0700 "$DOCKER_CONFIG_DIR"
    if ! command -v docker >/dev/null 2>&1; then
        [ "$NO_DEPS" -eq 0 ] || die "缺少 docker，且指定了 --no-deps"
        command -v apt-get >/dev/null 2>&1 || die "缺少 docker，且没有 apt-get"
        log "安装 Docker: docker.io"
        DEBIAN_FRONTEND=noninteractive apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io
    fi
    if ! docker_run info >/dev/null 2>&1; then
        systemctl enable --now docker.service >/dev/null 2>&1 || true
        local i
        for i in $(seq 1 20); do
            docker_run info >/dev/null 2>&1 && break
            sleep 0.5
        done
    fi
    docker_run info >/dev/null 2>&1 || die "Docker 守护进程未运行"
}

ensure_apt_deps() {
    [ "$NO_DEPS" -eq 0 ] || return 0
    command -v apt-get >/dev/null 2>&1 || return 0

    local qemu qemu_img missing=()
    qemu="${DIGEN_QEMU_BIN:-qemu-system-x86_64}"
    qemu_img="${DIGEN_QEMU_IMG_BIN:-qemu-img}"
    command -v "$qemu" >/dev/null 2>&1 || missing+=(qemu-system-x86)
    command -v "$qemu_img" >/dev/null 2>&1 || missing+=(qemu-utils)
    command -v curl >/dev/null 2>&1 || missing+=(curl ca-certificates)
    command -v logrotate >/dev/null 2>&1 || missing+=(logrotate)
    # workspace 本地盘备份：首次安装时 env 还没生成，按本次选择判断（NEED_RESTIC）。
    if [ "$NEED_RESTIC" -eq 1 ]; then
        command -v "${DIGEN_RESTIC_BIN:-restic}" >/dev/null 2>&1 || missing+=(restic)
        command -v python3 >/dev/null 2>&1 || missing+=(python3)
    fi
    if [ -n "${DIGEN_WORKSPACE_QUOTA_BYTES:-0}" ] && [ "${DIGEN_WORKSPACE_QUOTA_BYTES:-0}" != "0" ]; then
        command -v btrfs >/dev/null 2>&1 || missing+=(btrfs-progs)
    fi
    if [ "$UPDATE_WORKSPACES" -eq 1 ]; then
        command -v python3 >/dev/null 2>&1 || missing+=(python3)
    fi
    if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
        missing+=(nftables)
    fi
    # mkfs.ext4 只用于本机调试/构建；生产节点不构建 base，因此只做软检查。

    [ "${#missing[@]}" -eq 0 ] && return 0
    log "安装系统依赖: ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

ensure_dir_with_perms() {
    local d="$1"
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$d"; then
        log "跳过 chmod（挂载点，保持现状）: $d"
        return 0
    fi
    if chmod 0755 "$d" 2>/dev/null; then
        return 0
    fi
    [ -d "$d" ] || die "目录不存在: $d"
    warn "无法修改权限，保持现状: $d"
}

# ---------------------------------------------------------------- env / dirs

# 在生成/校验 env 之前先读取已有配置，让 DIGEN_REGISTRY / DIGEN_STATE_DIR
# 能影响制品拉取位置。缺失时静默返回。
preload_env() {
    [ -r "$ENV_FILE" ] || return 0
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
    [ "$REGISTRY_CLI" -eq 1 ] || REGISTRY="${DIGEN_REGISTRY:-$REGISTRY}"
    STATE_DIR="${DIGEN_STATE_DIR:-$STATE_DIR}"
    VM_DIR="${DIGEN_VM_DIR:-$VM_DIR}"
    BASE_DIR="$VM_DIR/base"
}

load_env() {
    [ -r "$ENV_FILE" ] || die "缺少配置文件: $ENV_FILE（先执行 install）"
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a

    [ "$REGISTRY_CLI" -eq 1 ] || REGISTRY="${DIGEN_REGISTRY:-$REGISTRY}"
    STATE_DIR="${DIGEN_STATE_DIR:-/var/lib/digen-bot}"
    VM_DIR="${DIGEN_VM_DIR:-$STATE_DIR/vm}"
    BASE_DIR="$VM_DIR/base"
    WORKSPACE_ROOT="${DIGEN_WORKSPACE_ROOT:-/var/lib/digen/workspaces}"
    SNAPSHOT_ROOT="${DIGEN_SNAPSHOT_ROOT:-/var/lib/digen/snapshots}"
    LISTEN="${DIGEN_LISTEN:-0.0.0.0:8000}"
    AUTH_MODE="${DIGEN_AUTH_MODE:-token}"
}

# ---------------------------------------------------------------- backup
#
# workspace 备份后端选择。节点侧的 backup-repos.json 与控制面的 bot.backup_repos
# 必须成对配置（同 id / 同 region），否则节点回 404/409。设计见 digen-agent
# docs/BOT_WORKSPACE_BACKUP.md；凭证只留在节点，控制面只存 repo 描述。

# 归一化路径：realpath -m 不要求路径存在（WORKSPACE_ROOT 首次安装时可能还没建）。
normalize_path() {
    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$1"
    elif command -v readlink >/dev/null 2>&1; then
        readlink -f "$1" 2>/dev/null || printf '%s' "$1"
    else
        printf '%s' "$1"
    fi
}

ask_value() {
    local name="$1" prompt="$2" default="${3:-}" answer
    if [ -n "${!name:-}" ]; then
        printf '  %s: %s\n' "$prompt" "${!name}" >&2
        return 0
    fi
    # 非交互（CI / curl | bash）：不能 read，会偷脚本自身的输入；只用默认值或报错。
    if [ ! -t 0 ]; then
        [ -n "$default" ] || die "非交互安装缺少 $name（用 --backup-* 参数或 DIGEN_* 环境变量提供）"
        printf -v "$name" '%s' "$default"
        printf '  %s: %s（非交互，取默认值）\n' "$prompt" "$default" >&2
        return 0
    fi
    if [ -n "$default" ]; then
        read -r -p "  $prompt [$default]: " answer || answer=""
        answer="${answer:-$default}"
    else
        read -r -p "  $prompt: " answer || answer=""
    fi
    printf -v "$name" '%s' "$answer"
}

ask_secret() {
    local name="$1" prompt="$2" answer
    if [ -n "${!name:-}" ]; then
        printf '  %s: ********（来自环境变量）\n' "$prompt" >&2
        return 0
    fi
    if [ ! -t 0 ]; then
        die "非交互安装缺少 $prompt（用环境变量预置，不要走命令行参数）"
    fi
    printf '  %s（输入不回显）: ' "$prompt" >&2
    IFS= read -rs answer || answer=""
    printf '\n' >&2
    printf -v "$name" '%s' "$answer"
}

choose_backup_backend() {
    cat >&2 <<'EOF'

[digen] workspace 备份后端（节点本地盘 -> restic 增量备份；可跳过，后续再开）
  1) S3 / S3 兼容（Wasabi 等）  推荐：全局可用，跨 region 迁移不受限
  2) NFS 共享目录              同 region 节点共用；跨 region 迁移会被拒绝
  3) 暂不启用                  备份端点 503，其它功能不受影响
EOF
    local choice
    read -r -p "选择 [1/2/3]（默认 3）: " choice || choice=""
    case "${choice:-3}" in
        1) BACKUP_BACKEND=s3 ;;
        2) BACKUP_BACKEND=nfs ;;
        3) BACKUP_BACKEND=none ;;
        *) die "无效选择: $choice" ;;
    esac
}

choose_s3_bucket() {
    local def_bucket="ribo-bot-backup-prod" test_bucket="ribo-bot-backup-test" choice
    # 命令行 / 环境变量已指定时不再追问。
    if [ -n "${BACKUP_S3_BUCKET:-}" ]; then
        printf '  bucket: %s\n' "$BACKUP_S3_BUCKET" >&2
        return 0
    fi
    # 非交互（CI / curl | bash）不能 read，取生产桶默认值。
    if [ ! -t 0 ]; then
        BACKUP_S3_BUCKET="$def_bucket"
        printf '  bucket: %s（非交互，取默认值）\n' "$BACKUP_S3_BUCKET" >&2
        return 0
    fi
    cat >&2 <<EOF
  选择 bucket：
    1) $def_bucket（生产备份桶）
    2) $test_bucket（测试备份桶）
EOF
    read -r -p "  选择 [1/2]（默认 1）: " choice || choice=""
    case "${choice:-1}" in
        1) BACKUP_S3_BUCKET="$def_bucket" ;;
        2) BACKUP_S3_BUCKET="$test_bucket" ;;
        *) die "无效选择: $choice（1=生产桶，2=测试桶）" ;;
    esac
}

collect_s3() {
    # 默认值 = Wasabi 新加坡 + 生产备份桶；回车接受，非交互（EOF）也走默认。
    local def_endpoint="https://s3.ap-southeast-1.wasabisys.com"
    local def_prefix="persistent/bot-workspaces"
    local def_region="ap-southeast-1"

    ask_value BACKUP_S3_ENDPOINT "S3 endpoint（回车用 Wasabi 新加坡）" "$def_endpoint"
    choose_s3_bucket
    ask_value BACKUP_S3_PREFIX "prefix" "$def_prefix"
    ask_value BACKUP_S3_REGION "S3 region" "$def_region"
    ask_secret BACKUP_AK "access key id"
    ask_secret BACKUP_SK "secret access key"

    case "$BACKUP_S3_ENDPOINT" in
        http://*|https://*) ;;
        *) die "S3 endpoint 必须带 http(s)://：$BACKUP_S3_ENDPOINT" ;;
    esac
    [ -n "$BACKUP_S3_BUCKET" ] || die "S3 bucket 不能为空"
    [ -n "$BACKUP_AK" ] || die "access key id 不能为空（也可用 DIGEN_BACKUP_AK 预置）"
    [ -n "$BACKUP_SK" ] || die "secret access key 不能为空（也可用 DIGEN_BACKUP_SK 预置）"
    BACKUP_REPO_ID="${BACKUP_REPO_ID:-s3-wasabi}"
}

collect_nfs() {
    ask_value NODE_REGION "节点 region（必须与控制面 bot.nodes.region 一致）"
    [ -n "$NODE_REGION" ] || die "NFS 备份后端必须指定节点 region（DIGEN_NODE_REGION）"

    local default_path ws_base real_path real_ws
    # 默认放 workspace 本地盘的兄弟目录；生产应换成共享 NFS 挂载点（
    # 同 region 节点共用，挂载由管理员在 fstab 里做好）。
    ws_base="$(dirname "${DIGEN_WORKSPACE_ROOT:-/var/lib/digen/workspaces}")"
    default_path="$ws_base/backup/workspaces"
    ask_value BACKUP_NFS_PATH "备份目录" "$default_path"

    real_path="$(normalize_path "$BACKUP_NFS_PATH")"
    real_ws="$(normalize_path "${DIGEN_WORKSPACE_ROOT:-/var/lib/digen/workspaces}")"
    # 落在 workspace 主数据目录里 = 备份会被卷进备份自身，必须拒绝。
    if [ -n "$real_ws" ]; then
        case "$real_path/" in
            "$real_ws"/*) die "备份目录不能位于 workspace 主数据目录内：$BACKUP_NFS_PATH" ;;
        esac
    fi

    if [ -d "$BACKUP_NFS_PATH" ]; then
        log "备份目录已存在: $BACKUP_NFS_PATH"
    else
        mkdir -p "$BACKUP_NFS_PATH"
        ok "已创建备份目录: $BACKUP_NFS_PATH"
    fi
    # 同 region 共用的备份目录应该是外挂 NFS 挂载点；不是挂载点时提醒，
    # 避免运维以为有共享备份实际只写了本机目录。
    if command -v mountpoint >/dev/null 2>&1; then
        if ! mountpoint -q "$BACKUP_NFS_PATH"; then
            warn "$BACKUP_NFS_PATH 不是挂载点：这只是本机目录，其他节点读不到这里的备份"
        fi
    fi

    BACKUP_REPO_ID="${BACKUP_REPO_ID:-nfs-$NODE_REGION}"
}

resolve_restic_password() {
    DIGEN_RESTIC_PASSWORD="${DIGEN_RESTIC_PASSWORD:-}"
    if [ -z "$DIGEN_RESTIC_PASSWORD" ]; then
        [ -t 0 ] || die "非交互安装缺少 DIGEN_RESTIC_PASSWORD（所有节点必须一致）"
        cat >&2 <<'EOF'
  restic 仓库口令：备份在桶里是加密的，这串就是解密钥匙（不是 S3 secret key）。
  同一个 repo 的所有节点必须完全一致；丢了 = 备份全部不可恢复，请存进 vault。
  首个节点：openssl rand -base64 24 生成后保存；其它节点：粘贴同一串，不要重新生成。
EOF
        printf '  restic 仓库密码（输入不回显）: ' >&2
        IFS= read -rs DIGEN_RESTIC_PASSWORD || DIGEN_RESTIC_PASSWORD=""
        printf '\n' >&2
    fi
    [ -n "$DIGEN_RESTIC_PASSWORD" ] || die "restic 仓库密码不能为空（丢失 = 全部备份不可恢复）"
}

resolve_backup_backend() {
    # 命令行 > 环境变量；都没有才算“用户没选”。
    BACKUP_BACKEND="${BACKUP_BACKEND:-${DIGEN_BACKUP_BACKEND:-}}"
    BACKUP_REPO_ID="${BACKUP_REPO_ID:-${DIGEN_BACKUP_REPO_ID:-}}"
    BACKUP_S3_ENDPOINT="${BACKUP_S3_ENDPOINT:-${DIGEN_BACKUP_S3_ENDPOINT:-}}"
    BACKUP_S3_BUCKET="${BACKUP_S3_BUCKET:-${DIGEN_BACKUP_S3_BUCKET:-}}"
    BACKUP_S3_PREFIX="${BACKUP_S3_PREFIX:-${DIGEN_BACKUP_S3_PREFIX:-}}"
    BACKUP_S3_REGION="${BACKUP_S3_REGION:-${DIGEN_BACKUP_S3_REGION:-}}"
    BACKUP_NFS_PATH="${BACKUP_NFS_PATH:-${DIGEN_BACKUP_NFS_PATH:-}}"
    BACKUP_AK="${BACKUP_AK:-${DIGEN_BACKUP_AK:-${WASABI_BACKUP_AK:-}}}"
    BACKUP_SK="${BACKUP_SK:-${DIGEN_BACKUP_SK:-${WASABI_BACKUP_SK:-}}}"
    NODE_REGION="${NODE_REGION:-${DIGEN_NODE_REGION:-}}"

    local configured="${DIGEN_BACKUP_REPOS_FILE:-}"
    if [ -n "$configured" ] && [ -f "$configured" ]; then
        # 已配过就不骚扰升级；换后端需要显式操作（保留旧条目，避免历史快照 restore 不了）。
        case "$BACKUP_BACKEND" in
            s3|nfs) warn "已存在备份注册表 $configured，本次不覆盖；换后端请先备份并移走该文件" ;;
            none) warn "备份已配置（$configured），--backup-backend none 不会关闭；需手工移走该文件并注释 DIGEN_BACKUP_REPOS_FILE" ;;
        esac
        BACKUP_BACKEND=existing
        BACKUP_REPOS_FILE="$configured"
        NEED_RESTIC=1
        log "保留现有备份配置: $configured"
        return 0
    fi

    if [ -z "$BACKUP_BACKEND" ]; then
        if [ -f "$ENV_FILE" ]; then
            # 已有节点不该在每次 upgrade 时被追问；要补配后端显式传 --backup-backend。
            BACKUP_BACKEND=none
            log "workspace 备份: 未启用（已有配置；启用请加 --backup-backend s3|nfs）"
            return 0
        fi
        if [ -t 0 ]; then
            choose_backup_backend
        else
            BACKUP_BACKEND=none
            warn "非交互安装且未指定 --backup-backend，跳过 workspace 备份配置"
        fi
    fi

    case "$BACKUP_BACKEND" in
        none)
            BACKUP_REPOS_FILE=""
            log "workspace 备份: 未启用（备份端点返回 503）" ;;
        s3|nfs)
            BACKUP_REPOS_FILE="$(dirname "$ENV_FILE")/backup-repos.json"
            NEED_RESTIC=1
            if [ "$BACKUP_BACKEND" = "s3" ]; then collect_s3; else collect_nfs; fi
            resolve_restic_password ;;
        *)
            die "backup-backend 只能是 s3 / nfs / none：$BACKUP_BACKEND" ;;
    esac
}

# 替换或追加 env 键；用 ENVIRON 传值，避免 awk -v 解释转义序列。
set_env_var() {
    local file="$1" key="$2" value="$3" tmp="$1.new"
    # umask 077：临时文件里含 restic 密码 / AK，落盘瞬间也不能是全局可读。
    if ! ( umask 077; KEY="$key" VALUE="$value" awk '
        BEGIN { done = 0 }
        index($0, ENVIRON["KEY"] "=") == 1 || index($0, "#" ENVIRON["KEY"] "=") == 1 {
            if (!done) { print ENVIRON["KEY"] "=" ENVIRON["VALUE"]; done = 1 }
            next
        }
        { print }
        END { if (!done) print ENVIRON["KEY"] "=" ENVIRON["VALUE"] }
    ' "$file" >"$tmp" ); then
        rm -f "$tmp"
        die "写入配置文件失败: $file"
    fi
    mv -f "$tmp" "$file"
}

write_backup_env() {
    local file="$1"
    set_env_var "$file" DIGEN_BACKUP_REPOS_FILE "$BACKUP_REPOS_FILE"
    case "$BACKUP_BACKEND" in
        s3)
            set_env_var "$file" DIGEN_BACKUP_S3_ENDPOINT "$BACKUP_S3_ENDPOINT"
            set_env_var "$file" DIGEN_BACKUP_S3_BUCKET "$BACKUP_S3_BUCKET"
            set_env_var "$file" DIGEN_BACKUP_S3_PREFIX "$BACKUP_S3_PREFIX"
            set_env_var "$file" DIGEN_BACKUP_AK "$BACKUP_AK"
            set_env_var "$file" DIGEN_BACKUP_SK "$BACKUP_SK"
            if [ -n "$BACKUP_S3_REGION" ]; then
                set_env_var "$file" DIGEN_BACKUP_S3_REGION "$BACKUP_S3_REGION"
            fi ;;
        nfs)
            set_env_var "$file" DIGEN_NODE_REGION "$NODE_REGION" ;;
    esac
    if [ -n "${DIGEN_RESTIC_PASSWORD:-}" ]; then
        set_env_var "$file" DIGEN_RESTIC_PASSWORD "$DIGEN_RESTIC_PASSWORD"
    fi
}

# 输出 id\x1f type\x1f region\x1f extra（s3=bucket，nfs=path），供校验/展示复用。
backup_repos_entries() {
    python3 - "$1" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    repos = json.load(fh).get("repos", [])
for repo in repos:
    config = repo.get("config") or {}
    extra = config.get("bucket", "") if repo.get("type") == "s3" else config.get("path", "")
    # \x1f 而不是 tab：tab 属于 IFS 空白，连续 tab 会被 read 折叠，空 region 会串列。
    print("{}\x1f{}\x1f{}\x1f{}".format(
        repo.get("id", ""), repo.get("type", ""), repo.get("region", ""), extra
    ))
PY
}

# 控制面只存 repo 描述：把 *_env 这类凭证引用字段剔掉。
write_control_plane_payload() {
    local src="$1" dest
    dest="$(dirname "$ENV_FILE")/backup-repo-register.json"
    python3 - "$src" "$dest" "$BACKUP_REPO_DEFAULT" <<'PY'
import json, os, sys

src, dest, is_default = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(src, encoding="utf-8") as fh:
    repos = json.load(fh).get("repos", [])
out = []
for repo in repos:
    config = {k: v for k, v in (repo.get("config") or {}).items() if not k.endswith("_env")}
    out.append({
        "id": repo["id"],
        "type": repo["type"],
        "region": repo.get("region", ""),
        "config": config,
        "is_default": is_default,
        "enabled": True,
    })
payload = out[0] if len(out) == 1 else {"repos": out}
fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
    chmod 0600 "$dest"
    ok "控制面登记 payload: $dest"
}

# repo id 是控制面 bot.backup_repos.id 与节点 backup-repos.json 的共同 key：
# 落库后改不了（bot.workspace_backup.repo_id 是外键），控制面登记接口
# （POST /api/v1/admin/bots/cloud/backup/repos）只接受
# ^[a-z0-9][a-z0-9-]{1,40}$。所以生成时先按同一规则拦，别等 POST 被 400。
# 命名约定 `<type>-<位置或角色>`：s3-wasabi / s3-mirror / nfs-cn-1。
repo_id_valid() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9-]{1,40}$ ]]
}

validate_backup_repos() {
    # 安装期严格模式：配置错误直接 die，别拖到第一次备份才暴露。
    local file="${DIGEN_BACKUP_REPOS_FILE:-}"
    [ -n "$file" ] || return 0
    [ -r "$file" ] || die "备份注册表不可读: $file"
    command -v python3 >/dev/null 2>&1 || die "缺少 python3，无法校验备份注册表"
    python3 -m json.tool "$file" >/dev/null 2>&1 || die "备份注册表不是合法 JSON: $file"

    if [ -n "$id" ] && ! repo_id_valid "$id"; then
        # 老装机可能已经有不合规的 id（大写/下划线）：升级时只提醒不拦，
        # 因为 repo_id 已经写进 bot.workspace_backup，改名要人工迁移。
        warn "repo id 不合规: $id（控制面只接受小写字母/数字/中划线，2-41 字符；登记时会 400）"
    fi
    local restic="${DIGEN_RESTIC_BIN:-restic}"
    command -v "$restic" >/dev/null 2>&1 || die "缺少 $restic（--no-deps 时需自行安装）"
    if [ -z "${DIGEN_RESTIC_PASSWORD:-}" ]; then
        warn "DIGEN_RESTIC_PASSWORD 未设置：首次备份会因缺少 restic 仓库口令而失败"
    fi

    local id type region extra
    while IFS=$'\x1f' read -r id type region extra; do
        [ -n "$id" ] || continue
        case "$type" in
            s3|nfs) ;;
            *) die "repo $id 的 type 非法: $type（只能是 s3 / nfs）" ;;
        esac
        if [ "$type" = "nfs" ] && [ "$region" != "${DIGEN_NODE_REGION:-}" ]; then
            die "repo $id 是 nfs 且 region='$region'，节点 DIGEN_NODE_REGION='${DIGEN_NODE_REGION:-}'；节点会拒绝写备份"
        fi
        ok "备份 repo: $id ($type${region:+, region=$region})"
    done < <(backup_repos_entries "$file")
}

check_backup() {
    local file="${DIGEN_BACKUP_REPOS_FILE:-}"
    log "检查 workspace 备份"
    if [ -z "$file" ]; then
        log "未启用（DIGEN_BACKUP_REPOS_FILE 为空，备份端点返回 503）"
        return 0
    fi
    local failed=0 restic
    restic="${DIGEN_RESTIC_BIN:-restic}"
    if [ -r "$file" ]; then ok "备份注册表: $file"; else warn "备份注册表不可读: $file"; failed=1; fi
    if command -v "$restic" >/dev/null 2>&1; then
        ok "$restic: $("$restic" version 2>/dev/null | head -1)"
    else
        warn "缺少 $restic"; failed=1
    fi
    if [ -n "${DIGEN_RESTIC_PASSWORD:-}" ]; then
        ok "restic 密码已配置"
    else
        warn "DIGEN_RESTIC_PASSWORD 未设置：首次备份会因缺少 restic 仓库口令而失败"
    fi
    if [ -r "$file" ] && command -v python3 >/dev/null 2>&1 \
        && python3 -m json.tool "$file" >/dev/null 2>&1; then
        local id type region extra
        while IFS=$'\x1f' read -r id type region extra; do
            [ -n "$id" ] || continue
            if [ "$type" = "nfs" ]; then
                if [ "$region" != "${DIGEN_NODE_REGION:-}" ]; then
                    warn "repo $id: region='$region' 与节点 region='${DIGEN_NODE_REGION:-}' 不一致（备份会被拒绝）"
                    failed=1
                elif [ -d "$extra" ]; then
                    ok "repo $id (nfs, region=$region, path=$extra)"
                else
                    warn "repo $id: 备份目录不存在或未挂载: $extra"; failed=1
                fi
            else
                ok "repo $id (s3, bucket=$extra)"
            fi
        done < <(backup_repos_entries "$file")
    fi
    if [ -n "${DIGEN_BACKUP_S3_ENDPOINT:-}" ] && command -v curl >/dev/null 2>&1; then
        local code
        code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' \
            "${DIGEN_BACKUP_S3_ENDPOINT%/}/${DIGEN_BACKUP_S3_BUCKET:-}" || true)"
        case "$code" in
            000|"") warn "S3 endpoint 不可达: $DIGEN_BACKUP_S3_ENDPOINT（检查网络/防火墙）" ;;
            *) ok "S3 endpoint 可达: HTTP $code" ;;
        esac
    fi
    if [ -f "$(dirname "$ENV_FILE")/backup-repo-register.json" ]; then
        log "控制面登记需人工确认: bot.backup_repos 要有同 id、is_default 与 region 一致"
    fi
    return "$failed"
}

resolve_listen() {
    # 已有配置不重问：升级保留现有 DIGEN_LISTEN。
    [ -f "$ENV_FILE" ] && return 0
    # 环境变量显式指定时优先（含完整 host:port）。
    if [ -n "${DIGEN_LISTEN:-}" ]; then
        LISTEN="$DIGEN_LISTEN"
        printf '  API 监听: %s（来自 DIGEN_LISTEN）\n' "$LISTEN" >&2
        return 0
    fi

    local host="0.0.0.0" port="8000"
    if [ -t 0 ]; then
        read -r -p "  API 端口 [8000]（回车用默认，绑定 $host；也可输入其它端口）: " port || port=""
        port="${port:-8000}"
    else
        printf '  API 端口: 8000（非交互，取默认值）\n' >&2
    fi
    case "$port" in
        ''|*[!0-9]*) die "API 端口必须是 1-65535 的数字：$port" ;;
    esac
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        die "API 端口超出范围（1-65535）：$port"
    fi
    LISTEN="$host:$port"
}

ensure_env() {
    local env_dir
    env_dir="$(dirname "$ENV_FILE")"
    mkdir -p "$env_dir"
    chmod 0755 "$env_dir"

    if [ -f "$ENV_FILE" ]; then
        log "保留现有配置: $ENV_FILE"
        # 已有节点上显式启用备份：只补备份相关键，其它配置原样保留。
        if [ "$NEED_RESTIC" -eq 1 ] && [ "$BACKUP_BACKEND" != "existing" ]; then
            write_backup_env "$ENV_FILE"
            chmod 0600 "$ENV_FILE"
            log "已写入备份配置: $ENV_FILE"
        fi
        return
    fi

    local example="$SELF_DIR/env.example"
    [ -f "$example" ] || example="$REL_DIR/env.example"
    [ -f "$example" ] || die "找不到 env.example"

    local token viewer listen tmp
    token="$(make_secret)"
    viewer="$(make_secret)"
    # 首次安装时由 resolve_listen 询问端口；非交互默认 0.0.0.0:8000。
    listen="${LISTEN:-${DIGEN_LISTEN:-0.0.0.0:8000}}"
    tmp="$(mktemp "$env_dir/.digen-bot.env.XXXXXX")"
    if ! sed \
        -e "s|^DIGEN_LISTEN=.*|DIGEN_LISTEN=$listen|" \
        -e "s|^DIGEN_SERVICE_TOKEN=.*|DIGEN_SERVICE_TOKEN=$token|" \
        -e "s|^DIGEN_VIEWER_SECRET=.*|DIGEN_VIEWER_SECRET=$viewer|" \
        "$example" >"$tmp"; then
        rm -f "$tmp"
        die "生成 $ENV_FILE 失败"
    fi
    # env.example 缺这一行时补上，保证默认值不依赖模板版本。
    grep -q '^DIGEN_LISTEN=' "$tmp" || printf 'DIGEN_LISTEN=%s\n' "$listen" >>"$tmp"
    # 备份后端：把本次选择写进新生成的 env（upgrade 走“保留现有配置”分支，不会到这里）。
    if [ "$NEED_RESTIC" -eq 1 ]; then
        write_backup_env "$tmp"
    fi
    chmod 0600 "$tmp"
    mv "$tmp" "$ENV_FILE"
    log "已生成配置: $ENV_FILE（token 已随机化，listen=$listen）"
}

ensure_backup_repos() {
    # 备份注册表：首次安装按向导答案生成；已存在则永不覆盖（远端快照的
    # repo_id 还指着旧条目，删/改会让历史备份 restore 不了）。
    [ -z "${DIGEN_BACKUP_REPOS_FILE:-}" ] && return 0
    mkdir -p "$(dirname "$DIGEN_BACKUP_REPOS_FILE")"
    if [ -f "$DIGEN_BACKUP_REPOS_FILE" ]; then
        log "保留现有备份注册表: $DIGEN_BACKUP_REPOS_FILE"
        return 0
    fi
    command -v python3 >/dev/null 2>&1 \
        || die "生成备份注册表需要 python3（可在安装前手工装）"
    if [ -n "$BACKUP_REPO_ID" ] && ! repo_id_valid "$BACKUP_REPO_ID"; then
        die "repo id 非法: $BACKUP_REPO_ID（只允许小写字母/数字/中划线，2-41 字符，例如 s3-wasabi / nfs-cn-1；控制面登记时会按同一规则 400）"
    fi

    case "$BACKUP_BACKEND" in
        s3|nfs)
            python3 - "$BACKUP_REPOS_FILE" "$BACKUP_BACKEND" "$BACKUP_REPO_ID" \
                "${NODE_REGION:-}" "$BACKUP_S3_ENDPOINT" "$BACKUP_S3_BUCKET" \
                "$BACKUP_S3_PREFIX" "$BACKUP_NFS_PATH" <<'PY'
import json, os, sys

dest, backend, repo_id, region, endpoint, bucket, prefix, nfs_path = sys.argv[1:9]
if backend == "s3":
    repo = {
        "id": repo_id or "s3-wasabi",
        "type": "s3",
        "region": "",
        "config": {
            "endpoint": endpoint,
            "bucket": bucket,
            "prefix": prefix,
            "access_key_env": "DIGEN_BACKUP_AK",
            "secret_key_env": "DIGEN_BACKUP_SK",
        },
    }
else:
    repo = {
        "id": repo_id or ("nfs-" + region),
        "type": "nfs",
        "region": region,
        "config": {"path": nfs_path},
    }
fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    json.dump({"repos": [repo]}, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
            ok "备份注册表: $DIGEN_BACKUP_REPOS_FILE"
            write_control_plane_payload "$DIGEN_BACKUP_REPOS_FILE" ;;
        *)
            # 非向导场景（手工设了 DIGEN_BACKUP_REPOS_FILE）：仍然播种一份模板草稿。
            local example="$SELF_DIR/backup-repos.example.json"
            [ -f "$example" ] || example="${REL_DIR:-}/backup-repos.example.json"
            [ -f "$example" ] || die "找不到 backup-repos.example.json（release 包 / 部署仓库均应包含）"
            install -m 0600 "$example" "$DIGEN_BACKUP_REPOS_FILE"
            warn "已生成备份注册表草稿: $DIGEN_BACKUP_REPOS_FILE"
            warn "请编辑其中的 endpoint / bucket / region / path，并在 $ENV_FILE 里补凭证变量" ;;
    esac
}

validate_env() {
    if [ "$AUTH_MODE" = "none" ]; then
        warn "DIGEN_AUTH_MODE=none：API 不鉴权，只能用于本机调试"
    elif [ -z "${DIGEN_SERVICE_TOKEN:-}" ] || [ "${DIGEN_SERVICE_TOKEN:-}" = "change-me" ]; then
        die "DIGEN_SERVICE_TOKEN 未设置或仍是 change-me，请编辑 $ENV_FILE"
    fi
    if [ -z "${DIGEN_VIEWER_SECRET:-}" ] || [ "${DIGEN_VIEWER_SECRET:-}" = "change-me-too" ]; then
        die "DIGEN_VIEWER_SECRET 未设置或仍是 change-me-too，请编辑 $ENV_FILE"
    fi
    case "$LISTEN" in
        *:*) ;;
        *) die "DIGEN_LISTEN 格式不对: $LISTEN" ;;
    esac
    case "${LISTEN%:*}" in
        ""|"0.0.0.0"|"::"|"[::]"|"*")
            warn "API 监听 $LISTEN（对外暴露）：/metrics 不鉴权，请用防火墙或内网边界限制 ${LISTEN##*:}"
            ;;
    esac
    if [ -n "${DIGEN_TLS_CERT:-}" ] || [ -n "${DIGEN_TLS_KEY:-}" ]; then
        [ -n "${DIGEN_TLS_CERT:-}" ] && [ -n "${DIGEN_TLS_KEY:-}" ] \
            || die "DIGEN_TLS_CERT 和 DIGEN_TLS_KEY 必须同时配置"
        [ -r "${DIGEN_TLS_CERT}" ] || die "TLS 证书不可读: $DIGEN_TLS_CERT"
        [ -r "${DIGEN_TLS_KEY}" ] || die "TLS 私钥不可读: $DIGEN_TLS_KEY"
    fi
    if [ -n "${DIGEN_AUDIT_LOG:-}" ]; then
        mkdir -p "$(dirname "$DIGEN_AUDIT_LOG")"
    fi
    validate_backup_repos()

    # install.sh 管理的是 $VM_DIR/base 下的标准布局；自定义 base 路径需要
    # 自己准备镜像，脚本不应静默写错位置。
    if [ -n "${DIGEN_BASE_QCOW2:-}" ] && [ "$DIGEN_BASE_QCOW2" != "$BASE_DIR/current.qcow2" ]; then
        die "install.sh 不支持自定义 DIGEN_BASE_QCOW2（当前: $DIGEN_BASE_QCOW2）；请用默认 $BASE_DIR/current.qcow2"
    fi
    if [ -n "${DIGEN_BASE_VERSION:-}" ] && [ "$DIGEN_BASE_VERSION" != "dev" ] \
        && [ "$DIGEN_BASE_VERSION" != "$VERSION" ]; then
        warn "DIGEN_BASE_VERSION=$DIGEN_BASE_VERSION 已钉住，实例不会迁到本次安装的 $VERSION"
    fi
}

ensure_dirs() {
    mkdir -p "$STATE_DIR" "$VM_DIR" "$BASE_DIR"
    chmod 0755 "$STATE_DIR" "$VM_DIR" "$BASE_DIR"
    mkdir -p "$WORKSPACE_ROOT" "$SNAPSHOT_ROOT"
    ensure_dir_with_perms "$WORKSPACE_ROOT"
    ensure_dir_with_perms "$SNAPSHOT_ROOT"
}

ensure_btrfs_quota() {
    local quota="${DIGEN_WORKSPACE_QUOTA_BYTES:-0}"
    [ -n "$quota" ] && [ "$quota" != "0" ] || return 0
    if ! command -v btrfs >/dev/null 2>&1; then
        warn "已配置 workspace 配额但缺少 btrfs 命令（btrfs-progs），跳过"
        return 0
    fi
    if [ "$(stat -f -c %T "$WORKSPACE_ROOT" 2>/dev/null)" != "btrfs" ]; then
        warn "$WORKSPACE_ROOT 不是 btrfs，workspace 配额不会生效"
        return 0
    fi
    if btrfs qgroup show "$WORKSPACE_ROOT" >/dev/null 2>&1; then
        log "btrfs quota 已启用: $WORKSPACE_ROOT"
        return 0
    fi
    log "启用 btrfs quota（可能触发 rescan）: $WORKSPACE_ROOT"
    local cmd=(btrfs quota enable "$WORKSPACE_ROOT")
    command -v timeout >/dev/null 2>&1 && cmd=(timeout 600 "${cmd[@]}")
    "${cmd[@]}" || warn "btrfs quota enable 失败或超时；请手工执行: btrfs quota enable $WORKSPACE_ROOT"
}



# ---------------------------------------------------------------- registry

pull_image() {
    local ref="$1"
    log "拉取 $ref"
    if ! docker_run pull -q "$ref"; then
        die "拉取失败: $ref（私有仓库请先执行: sudo $0 login --username <user>）"
    fi
}

image_digest() {
    local ref="$1"
    docker_run inspect --format '{{index .RepoDigests 0}}' "$ref" 2>/dev/null || true
}

# 把镜像根目录解到 dest；镜像是 FROM scratch 的普通镜像，docker cp 即可。
extract_image() {
    local ref="$1" dest="$2" cid
    rm -rf "$dest"
    mkdir -p "$dest"
    cid="$(docker_run create "$ref" /digen-noop)"
    if ! docker_run cp "$cid:/." "$dest/"; then
        docker_run rm -f "$cid" >/dev/null 2>&1 || true
        die "从镜像复制文件失败: $ref"
    fi
    docker_run rm -f "$cid" >/dev/null 2>&1 || true
}

verify_sums() {
    local dir="$1"
    [ -f "$dir/SHA256SUMS" ] || die "缺少 $dir/SHA256SUMS"
    (cd "$dir" && sha256sum -c --quiet SHA256SUMS) || die "校验失败: $dir"
    ok "校验通过: $dir"
}

resolve_version() {
    REGISTRY="${REGISTRY%/}"
    if [ -z "$VERSION" ] && [ -f "$SELF_DIR/VERSION" ]; then
        VERSION="$(cat "$SELF_DIR/VERSION")"
    fi
    if [ -z "$VERSION" ] && [ -n "$LOCAL_DIR" ] && [ -f "$LOCAL_DIR/VERSION" ]; then
        VERSION="$(cat "$LOCAL_DIR/VERSION")"
    fi
    [ -n "$VERSION" ] || die "缺少 --version（脚本旁也没有 VERSION 文件）"
    case "$VERSION" in
        latest|dev) die "请使用具体版本号（例如 v2026.11.13），不要用 $VERSION" ;;
        .*|*[!A-Za-z0-9._-]*) die "非法版本号: $VERSION" ;;
    esac
    [ -n "$RELEASE_REF" ] || RELEASE_REF="$REGISTRY/digen-bot-release:$VERSION"
    [ -n "$BASE_REF" ] || BASE_REF="$REGISTRY/digen-vm-base:$VERSION"
}

fetch_release() {
    if [ -n "$LOCAL_DIR" ]; then
        REL_DIR="$LOCAL_DIR"
    elif [ -f "$SELF_DIR/digen-bot" ] && [ -f "$SELF_DIR/VERSION" ] \
        && [ -f "$SELF_DIR/SHA256SUMS" ]; then
        REL_DIR="$SELF_DIR"
    else
        REL_DIR="$STATE_DIR/downloads/release-$VERSION"
        mkdir -p "$STATE_DIR/downloads"
        pull_image "$RELEASE_REF"
        extract_image "$RELEASE_REF" "$REL_DIR"
    fi
    [ -x "$REL_DIR/digen-bot" ] || die "$REL_DIR 不是有效的 release 目录"
    verify_sums "$REL_DIR"
}

# ---------------------------------------------------------------- install

install_bin() {
    local src="$1" dst="$2" mode="${3:-0755}"
    install -m "$mode" "$src" "$dst.new"
    mv -f "$dst.new" "$dst"
}

install_release() {
    log "安装 host 二进制与 systemd unit"
    install_bin "$REL_DIR/digen-bot" "$BIN_DIR/digen-bot"
    if [ -f "$REL_DIR/digenctl" ]; then
        install_bin "$REL_DIR/digenctl" "$BIN_DIR/digenctl"
    fi

    install -m 0755 "$REL_DIR/units/host-net.sh" "$BIN_DIR/host-net.sh"
    # 把安装脚本本身也留一个入口，后续升级用：sudo digen-install upgrade --version vX
    # 用 copy 而不是 symlink：避免 upgrade 时从旧 release 目录读到旧 VERSION。
    install -m 0755 "$REL_DIR/install.sh" "$BIN_DIR/digen-install"
    install -m 0644 "$REL_DIR/units/$SERVICE" "$UNIT_DIR/$SERVICE"
    install -m 0644 "$REL_DIR/units/$NET_SERVICE" "$UNIT_DIR/$NET_SERVICE"
    install -d /etc/logrotate.d
    install -m 0644 "$REL_DIR/logrotate/digen-bot" /etc/logrotate.d/digen-bot
    install_docker_net_integration
    systemctl daemon-reload

    local binver
    if ! binver="$("$BIN_DIR/digen-bot" version 2>/dev/null)"; then
        die "安装后的 digen-bot 无法执行（架构或动态库不匹配）"
    fi
    ok "文件安装完成: $binver"
}

install_docker_net_integration() {
    # docker 启动时会重建 iptables 链并把 FORWARD policy 置 drop；VM 网段的
    # 放行在 digen-bot 的 net-ensure 里（network.go ensureDockerForward）。
    # 这里让 docker 每次（重）启动后补一次 net-ensure，幂等。
    install -d "$UNIT_DIR/docker.service.d"
    cat >"$UNIT_DIR/docker.service.d/digen-bot.conf" <<EOF
[Service]
# digen-bot 需要 Docker 的 DOCKER-USER 链放行 VM 网段；docker 每次启动
# 重建链后补一次 net-ensure（幂等，docker 未装时该 drop-in 不生效）。
ExecStartPost=$BIN_DIR/digen-bot net-ensure
EOF
}

base_complete() {
    local tag="$1"
    [ -f "$BASE_DIR/base-$tag.qcow2" ] \
        && [ -f "$BASE_DIR/vmlinuz-$tag" ] \
        && [ -f "$BASE_DIR/initrd-$tag" ]
}

switch_current() {
    local tag="$1" name target
    for name in qcow2 vmlinuz initrd; do
        case "$name" in
            qcow2) target="base-$tag.qcow2" ;;
            vmlinuz) target="vmlinuz-$tag" ;;
            initrd) target="initrd-$tag" ;;
        esac
        ln -sfn "$target" "$BASE_DIR/.current.$name"
        mv -Tf "$BASE_DIR/.current.$name" "$BASE_DIR/current.$name"
    done
    ok "已切换 current -> $tag"
}

install_base() {
    if [ "$SKIP_BASE" -eq 1 ]; then
        [ -e "$BASE_DIR/current.qcow2" ] || die "--skip-base 但 $BASE_DIR/current.qcow2 不存在"
        log "--skip-base：不处理 VM base"
        return 0
    fi

    local tag="$VERSION" incoming="$BASE_DIR/.incoming-$VERSION"
    if base_complete "$tag" && [ "$FORCE_BASE" -eq 0 ]; then
        if [ "$STAGE_BASE" -eq 1 ]; then
            log "VM base 已就位（未切换）: $tag"
            return 0
        fi
        if [ "$(readlink "$BASE_DIR/current.qcow2" 2>/dev/null || true)" = "base-$tag.qcow2" ]; then
            log "VM base 已存在且已生效: $tag"
            return 0
        fi
        switch_current "$tag"
        return 0
    fi

    mkdir -p "$BASE_DIR"
    pull_image "$BASE_REF"
    extract_image "$BASE_REF" "$incoming"
    verify_sums "$incoming"

    local f
    for f in "base-$tag.qcow2" "vmlinuz-$tag" "initrd-$tag"; do
        [ -f "$incoming/$f" ] || die "base 镜像缺少 $f"
        if [ -f "$BASE_DIR/$f" ] && [ "$FORCE_BASE" -eq 0 ]; then
            warn "保留已存在的 $f（同版本内容不覆盖；需要强制替换加 --force-base）"
        else
            # 同一文件系统内 rename，避免读者看到半个文件。
            mv -f "$incoming/$f" "$BASE_DIR/$f"
            chmod 0444 "$BASE_DIR/$f"
        fi
    done
    if [ -f "$incoming/meta.json" ]; then
        install -m 0444 "$incoming/meta.json" "$BASE_DIR/meta-$tag.json"
    fi
    rm -rf "$incoming"

    if [ "$STAGE_BASE" -eq 1 ]; then
        log "--stage-base：base 已就位，但不切换 current"
        return 0
    fi
    switch_current "$tag"
}

write_deployed() {
    mkdir -p "$STATE_DIR"
    cat >"$STATE_DIR/deployed.json.tmp" <<EOF
{
  "version": "$VERSION",
  "release_ref": "$RELEASE_REF",
  "release_digest": "$(image_digest "$RELEASE_REF")",
  "base_ref": "$BASE_REF",
  "base_digest": "$(image_digest "$BASE_REF")",
  "installed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
    mv -f "$STATE_DIR/deployed.json.tmp" "$STATE_DIR/deployed.json"
}

start_services() {
    if [ "$NO_START" -eq 1 ]; then
        log "--no-start：跳过 enable/restart"
        return 0
    fi
    systemctl enable "$NET_SERVICE" "$SERVICE" >/dev/null
    systemctl restart "$NET_SERVICE"
    systemctl restart "$SERVICE"
    ok "服务已启动"
}

health_check() {
    local scheme="http" host port url
    if [ -n "${DIGEN_TLS_CERT:-}" ] && [ -n "${DIGEN_TLS_KEY:-}" ]; then
        scheme="https"
    fi
    host="${LISTEN%:*}"
    port="${LISTEN##*:}"
    case "$host" in
        ""|"0.0.0.0"|"::"|"[::]") host="127.0.0.1" ;;
    esac
    url="$scheme://$host:$port/health"

    if [ "$scheme" = "https" ] && [ "${DIGEN_TLS_REQUIRE_CLIENT:-false}" = "true" ]; then
        warn "启用了 mTLS 强制客户端证书，跳过 curl 健康检查"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        warn "未安装 curl，跳过健康检查"
        return 0
    fi

    local i args=(-fsS --max-time 5)
    [ "$scheme" = "https" ] && args=(-kfsS --max-time 5)
    for i in $(seq 1 10); do
        if curl "${args[@]}" "$url" >/dev/null 2>&1; then
            ok "健康检查通过: $url"
            return 0
        fi
        sleep 0.5
    done
    die "健康检查失败: $url（查看 journalctl -u $SERVICE -n 100）"
}

run_update_workspaces() {
    [ "$UPDATE_WORKSPACES" -eq 1 ] || return 0
    local script="$REL_DIR/update-workspaces.sh"
    [ -f "$script" ] || script="$SELF_DIR/update-workspaces.sh"
    [ -f "$script" ] || die "--update-workspaces 但找不到 update-workspaces.sh"
    command -v python3 >/dev/null 2>&1 || die "--update-workspaces 需要 python3"
    log "更新已有 workspace 到当前 base..."
    "$script" --yes
}

backup_summary_line() {
    local file="${DIGEN_BACKUP_REPOS_FILE:-}" id type region extra
    if [ -z "$file" ]; then
        printf '%s' "未启用（备份端点 503）"
        return 0
    fi
    [ -r "$file" ] || { printf '%s' "$file（不可读）"; return 0; }
    while IFS=$'\x1f' read -r id type region extra; do
        [ -n "$id" ] || continue
        printf '%s (%s, %s)' "$id" "$type" "${region:-全局}"
        return 0
    done < <(backup_repos_entries "$file" 2>/dev/null)
    printf '%s' "$file"
}

summary() {
    cat <<EOF

部署完成
  version : $VERSION
  service : $SERVICE
  binary  : $BIN_DIR/digen-bot
  config  : $ENV_FILE
  state   : $STATE_DIR
  base    : $BASE_DIR/current.qcow2
  backup  : $(backup_summary_line)
  listen  : $LISTEN
  logs    : journalctl -u $SERVICE -f
  audit   : ${DIGEN_AUDIT_LOG:-<disabled>}
EOF
    if [ -f "$(dirname "$ENV_FILE")/backup-repo-register.json" ]; then
        warn "还差一步：控制面必须登记同一个 repo_id，否则 :backup 会 404/409"
        printf '  POST <control-plane>/api/v1/admin/bots/cloud/backup/repos  < %s\n' \
            "$(dirname "$ENV_FILE")/backup-repo-register.json"
        printf '  并把该节点的 region 设为 %s（S3 后端用全局空 region）\n' \
            "${DIGEN_NODE_REGION:-\"\"}"
    fi
}

# ---------------------------------------------------------------- commands

cmd_login() {
    check_root
    ensure_docker
    mkdir -p "$DOCKER_CONFIG_DIR"
    chmod 0700 "$DOCKER_CONFIG_DIR"

    [ -n "$LOGIN_USER" ] || read -r -p "Docker Hub username: " LOGIN_USER
    [ -n "$LOGIN_USER" ] || die "username 不能为空"

    local pass
    printf 'Docker Hub password/OAT (输入不回显): ' >&2
    IFS= read -rs pass
    printf '\n' >&2
    [ -n "$pass" ] || die "password/OAT 不能为空"

    printf '%s' "$pass" | docker_run login -u "$LOGIN_USER" --password-stdin docker.io
    chmod 0600 "$DOCKER_CONFIG_DIR/config.json"
    ok "凭据已写入 $DOCKER_CONFIG_DIR/config.json"
}

cmd_install() {
    check_root
    preload_env
    resolve_version
    resolve_backup_backend
    resolve_listen
    ensure_docker
    ensure_apt_deps
    ensure_kvm_module
    fetch_release
    ensure_env
    load_env
    ensure_backup_repos
    validate_env
    ensure_dirs
    ensure_btrfs_quota
    install_release
    install_base
    write_deployed
    if [ "$NO_START" -eq 1 ]; then
        warn "--no-start：跳过服务启动与健康检查"
        [ "$UPDATE_WORKSPACES" -eq 1 ] && warn "--no-start 与 --update-workspaces 冲突，跳过 workspace 更新"
    else
        start_services
        health_check
        run_update_workspaces
    fi
    summary
}

cmd_upgrade() {
    cmd_install
}

cmd_check() {
    load_env

    local failed=0
    log "检查命令与凭据"
    for c in systemctl docker curl; do
        command -v "$c" >/dev/null 2>&1 && ok "$c" || { warn "缺少 $c"; failed=1; }
    done
    local qemu qemu_img
    qemu="${DIGEN_QEMU_BIN:-qemu-system-x86_64}"
    qemu_img="${DIGEN_QEMU_IMG_BIN:-qemu-img}"
    command -v "$qemu" >/dev/null 2>&1 && ok "$qemu" || { warn "缺少 $qemu"; failed=1; }
    command -v "$qemu_img" >/dev/null 2>&1 && ok "$qemu_img" || { warn "缺少 $qemu_img"; failed=1; }
    command -v exportfs >/dev/null 2>&1 && ok "exportfs" || warn "缺少 exportfs"
    if docker_run info >/dev/null 2>&1; then
        ok "docker daemon"
    else
        warn "docker daemon 不可用"; failed=1
    fi
    if [ -f "$DOCKER_CONFIG_DIR/config.json" ]; then
        ok "docker 凭据: $DOCKER_CONFIG_DIR/config.json"
    else
        warn "缺少 docker 凭据（私有仓库需要先 login）"
    fi

    log "检查配置"
    if [ -r "$ENV_FILE" ]; then ok "$ENV_FILE"; else warn "缺少 $ENV_FILE"; failed=1; fi
    if [ "$AUTH_MODE" = "none" ]; then
        warn "AUTH_MODE=none"
    elif [ -n "${DIGEN_SERVICE_TOKEN:-}" ] && [ "${DIGEN_SERVICE_TOKEN:-}" != "change-me" ]; then
        ok "service token 已配置"
    else
        warn "service token 未配置"; failed=1
    fi

    check_backup || failed=1

    log "检查目录与 base"
    local d
    for d in "$STATE_DIR" "$VM_DIR" "$WORKSPACE_ROOT" "$SNAPSHOT_ROOT"; do
        [ -d "$d" ] && ok "$d" || { warn "目录不存在: $d"; failed=1; }
    done
    if [ -e "$BASE_DIR/current.qcow2" ] && [ -e "$BASE_DIR/current.vmlinuz" ] && [ -e "$BASE_DIR/current.initrd" ]; then
        ok "base: $(readlink "$BASE_DIR/current.qcow2")"
    else
        warn "base 不完整: $BASE_DIR"; failed=1
    fi

    log "检查 systemd 与版本"
    [ -f "$UNIT_DIR/$SERVICE" ] && ok "$UNIT_DIR/$SERVICE" || { warn "缺少 unit"; failed=1; }
    systemctl is-enabled --quiet "$SERVICE" 2>/dev/null && ok "$SERVICE enabled" || { warn "$SERVICE 未 enable"; failed=1; }
    systemctl is-active --quiet "$SERVICE" 2>/dev/null && ok "$SERVICE active" || { warn "$SERVICE 未运行"; failed=1; }
    systemctl is-active --quiet "$NET_SERVICE" 2>/dev/null && ok "$NET_SERVICE active" || { warn "$NET_SERVICE 未运行"; failed=1; }
    if [ -x "$BIN_DIR/digen-bot" ]; then
        ok "$("$BIN_DIR/digen-bot" version)"
    fi
    if [ -f "$STATE_DIR/deployed.json" ]; then
        log "deployed.json"
        cat "$STATE_DIR/deployed.json"
    fi

    [ "$failed" -eq 0 ] || die "检查发现 $failed 项问题"
    health_check
}

cmd_uninstall() {
    check_root
    preload_env
    log "停止服务"
    systemctl disable --now "$SERVICE" "$NET_SERVICE" >/dev/null 2>&1 || true
    warn "KillMode=process：正在运行的 QEMU 实例不会随 daemon 停止，需自行确认"
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$NET_SERVICE"
    rm -f "$UNIT_DIR/docker.service.d/digen-bot.conf"
    rmdir "$UNIT_DIR/docker.service.d" 2>/dev/null || true
    systemctl daemon-reload
    rm -f "$BIN_DIR/digen-bot" "$BIN_DIR/digenctl" "$BIN_DIR/host-net.sh" "$BIN_DIR/digen-install"
    rm -f /etc/logrotate.d/digen-bot
    if [ "$PURGE" -eq 1 ]; then
        warn "--purge：删除 state / base / env（不可恢复）"
        rm -rf "${DIGEN_STATE_DIR:-/var/lib/digen-bot}" "$ENV_DIR"
        if [ -n "${DIGEN_BACKUP_REPOS_FILE:-}" ]; then
            warn "远端 restic 备份不会被删除；重装需同样的 repo 配置和 DIGEN_RESTIC_PASSWORD 才能恢复"
        fi
    fi
    ok "卸载完成"
}

main() {
    case "$COMMAND" in
        login) cmd_login ;;
        install|upgrade|rollback) cmd_install ;;
        check) cmd_check ;;
        uninstall) cmd_uninstall ;;
        *) die "未知命令: $COMMAND" ;;
    esac
}

main "$@"
