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
# 节点只需要 Docker（用于拉取制品）、QEMU、NFS server 和 nft/iptables。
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
  -h, --help           显示帮助

环境:
  DIGEN_REGISTRY, DIGEN_ENV_FILE, DOCKER_CONFIG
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
    if [ "${DIGEN_MANAGE_NFS:-true}" = "true" ] && [ -z "${DIGEN_NFS_HOST:-}" ]; then
        command -v exportfs >/dev/null 2>&1 || missing+=(nfs-kernel-server)
    fi
    command -v curl >/dev/null 2>&1 || missing+=(curl ca-certificates)
    command -v logrotate >/dev/null 2>&1 || missing+=(logrotate)
    # workspace 本地盘备份（DIGEN_BACKUP_REPOS_FILE 配置了才需要）。
    if [ -n "${DIGEN_BACKUP_REPOS_FILE:-}" ]; then
        command -v "${DIGEN_RESTIC_BIN:-restic}" >/dev/null 2>&1 || missing+=(restic)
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
    NAS_ROOT="${DIGEN_NAS_ROOT:-/srv/nas/export/users}"
    SNAPSHOT_ROOT="${DIGEN_SNAPSHOT_ROOT:-/srv/nas/snapshots}"
    LISTEN="${DIGEN_LISTEN:-0.0.0.0:8000}"
    AUTH_MODE="${DIGEN_AUTH_MODE:-token}"
    MANAGE_NFS="${DIGEN_MANAGE_NFS:-true}"
    NFS_HOST="${DIGEN_NFS_HOST:-}"
    NFS_EXPORT_ROOT="${DIGEN_NFS_EXPORT_ROOT:-}"
}

ensure_env() {
    local env_dir
    env_dir="$(dirname "$ENV_FILE")"
    mkdir -p "$env_dir"
    chmod 0755 "$env_dir"

    if [ -f "$ENV_FILE" ]; then
        log "保留现有配置: $ENV_FILE"
        return
    fi

    local example="$SELF_DIR/env.example"
    [ -f "$example" ] || example="$REL_DIR/env.example"
    [ -f "$example" ] || die "找不到 env.example"

    local token viewer listen tmp
    token="$(make_secret)"
    viewer="$(make_secret)"
    # 默认对外监听；首次安装前可用 DIGEN_LISTEN=127.0.0.1:8000 收回到本机。
    listen="${DIGEN_LISTEN:-0.0.0.0:8000}"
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
    chmod 0600 "$tmp"
    mv "$tmp" "$ENV_FILE"
    log "已生成配置: $ENV_FILE（token 已随机化，listen=$listen）"
}

ensure_backup_repos() {
    # 备份注册表：设了 DIGEN_BACKUP_REPOS_FILE 但文件不存在时，从模板播种
    # 一份草稿（与 ensure_env 生成 digen-bot.env 同一语义），管理员只需
    # 编辑占位值。未设置 = 备份未启用，跳过。
    [ -z "${DIGEN_BACKUP_REPOS_FILE:-}" ] && return 0
    if [ -f "$DIGEN_BACKUP_REPOS_FILE" ]; then
        log "保留现有备份注册表: $DIGEN_BACKUP_REPOS_FILE"
        return 0
    fi
    local example="$SELF_DIR/backup-repos.example.json"
    [ -f "$example" ] || example="$REL_DIR/backup-repos.example.json"
    [ -f "$example" ] || die "找不到 backup-repos.example.json（release 包 / 部署仓库均应包含）"
    install -m 0600 "$example" "$DIGEN_BACKUP_REPOS_FILE"
    warn "已生成备份注册表草稿: $DIGEN_BACKUP_REPOS_FILE"
    warn "请编辑其中的 endpoint / bucket / region / path，并在 $(dirname "$ENV_FILE")/digen-bot.env 里补凭证变量"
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
            warn "API 监听 $LISTEN（对外暴露）：/metrics 不鉴权，请用防火墙或内网边界限制 8000"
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
    # workspace 备份：注册表文件设置了就必须可读且是合法 JSON，否则节点
    # 起来后备份端点全部 503，问题会被拖到第一次备份才暴露。
    if [ -n "${DIGEN_BACKUP_REPOS_FILE:-}" ]; then
        [ -r "$DIGEN_BACKUP_REPOS_FILE" ] || die "备份注册表不可读: $DIGEN_BACKUP_REPOS_FILE"
        command -v python3 >/dev/null 2>&1 \
            && ! python3 -m json.tool "$DIGEN_BACKUP_REPOS_FILE" >/dev/null 2>&1 \
            && die "备份注册表不是合法 JSON: $DIGEN_BACKUP_REPOS_FILE"
        [ -z "${DIGEN_RESTIC_PASSWORD:-}" ] \
            && warn "DIGEN_RESTIC_PASSWORD 未设置：restic 仓库未加密，生产环境不建议"
    fi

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
    mkdir -p "$NAS_ROOT" "$SNAPSHOT_ROOT"
    ensure_dir_with_perms "$NAS_ROOT"
    ensure_dir_with_perms "$SNAPSHOT_ROOT"
}

ensure_btrfs_quota() {
    local quota="${DIGEN_WORKSPACE_QUOTA_BYTES:-0}"
    [ -n "$quota" ] && [ "$quota" != "0" ] || return 0
    if ! command -v btrfs >/dev/null 2>&1; then
        warn "已配置 workspace 配额但缺少 btrfs 命令（btrfs-progs），跳过"
        return 0
    fi
    if [ "$(stat -f -c %T "$NAS_ROOT" 2>/dev/null)" != "btrfs" ]; then
        warn "$NAS_ROOT 不是 btrfs，workspace 配额不会生效"
        return 0
    fi
    if btrfs qgroup show "$NAS_ROOT" >/dev/null 2>&1; then
        log "btrfs quota 已启用: $NAS_ROOT"
        return 0
    fi
    log "启用 btrfs quota（可能触发 rescan）: $NAS_ROOT"
    local cmd=(btrfs quota enable "$NAS_ROOT")
    command -v timeout >/dev/null 2>&1 && cmd=(timeout 600 "${cmd[@]}")
    "${cmd[@]}" || warn "btrfs quota enable 失败或超时；请手工执行: btrfs quota enable $NAS_ROOT"
}

ensure_nfs_server() {
    [ "$MANAGE_NFS" = "true" ] || return 0
    [ -z "$NFS_HOST" ] || { log "使用外部 NFS: $NFS_HOST"; return 0; }
    command -v exportfs >/dev/null 2>&1 || return 0
    if systemctl list-unit-files nfs-server.service >/dev/null 2>&1; then
        systemctl enable --now nfs-server.service >/dev/null 2>&1 \
            || warn "nfs-server.service 启动失败，请检查 NFS 配置"
    fi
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

summary() {
    cat <<EOF

部署完成
  version : $VERSION
  service : $SERVICE
  binary  : $BIN_DIR/digen-bot
  config  : $ENV_FILE
  state   : $STATE_DIR
  base    : $BASE_DIR/current.qcow2
  listen  : $LISTEN
  logs    : journalctl -u $SERVICE -f
  audit   : ${DIGEN_AUDIT_LOG:-<disabled>}
EOF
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
    ensure_nfs_server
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

    log "检查目录与 base"
    local d
    for d in "$STATE_DIR" "$VM_DIR" "$NAS_ROOT" "$SNAPSHOT_ROOT"; do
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
