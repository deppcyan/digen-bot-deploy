# digen-bot-deploy

digen-bot 节点安装入口。这个仓库是公开的，里面只有 `install.sh`。二进制和 VM base 仍在私有镜像里：

- `docker.io/deppcyan/digen-bot-release:<version>`
- `docker.io/deppcyan/digen-vm-base:<version>`

节点不需要克隆 `digen-bot`，也不需要在本机编译。

## 安装

先拿到脚本，再用只读账号登录 Docker Hub，然后指定要装的版本：

```bash
curl -fsSL https://raw.githubusercontent.com/deppcyan/digen-bot-deploy/main/install.sh -o install.sh
sudo ./install.sh login --username digen-deploy
sudo ./install.sh install --version v2026.11.13
```

`login` 把凭据写到 `/etc/digen-bot/docker/config.json`。`install` 拉取上面两个镜像，校验 `SHA256SUMS`，安装 systemd 服务并做健康检查。

节点配置在 `/etc/digen-bot/digen-bot.env`。脚本第一次运行时会生成它，并随机 `DIGEN_SERVICE_TOKEN` 和 `DIGEN_VIEWER_SECRET`。要改 `DIGEN_NODE_ID`、监听地址或 workspace 数据目录（`DIGEN_WORKSPACE_ROOT`，节点本地盘，guest 经 virtio-9p 挂载为 `/data`），在 `install` 之前写好这个文件，或者装完后改完再 `systemctl restart digen-bot`。

首次 `install` 会询问 API 端口，默认 `8000`（绑定 `0.0.0.0`，所有网卡）。直接回车接受默认，
也可以输入其它端口（1-65535）。写成 `DIGEN_LISTEN=0.0.0.0:8000` 形式的环境变量可跳过该询问。

`/metrics` 不鉴权，所以请用防火墙 / 安全组只放行可信网段；只想本机访问就设
`DIGEN_LISTEN=127.0.0.1:8000`。

## workspace 备份后端（首次安装时选择）

首次 `install` 会问一次备份存哪（节点本地盘才是 workspace 唯一读写路径，这里选的只是
restic 备份后端）：

```
workspace 备份后端（节点本地盘 -> restic 增量备份；可跳过，后续再开）
  1) S3 / S3 兼容（Wasabi 等）  推荐：全局可用，跨 region 迁移不受限
  2) NFS 共享目录              同 region 节点共用；跨 region 迁移会被拒绝
  3) 暂不启用                  备份端点 503，其它功能不受影响
选择 [1/2/3]（默认 3）:
```

选 S3 后 bucket 会给出二选一（直接回车 = 生产桶）：

```
选择 bucket：
  1) ribo-bot-backup-prod（生产备份桶）
  2) ribo-bot-backup-test（测试备份桶）
选择 [1/2]（默认 1）:
```

其余字段都有默认值，直接回车即可（非交互安装也取这些默认）：

| 字段 | 默认值 |
|---|---|
| repo id | `s3-wasabi`（NFS 后端为 `nfs-<region>`） |
| endpoint | `https://s3.ap-southeast-1.wasabisys.com`（Wasabi 新加坡） |
| bucket | `ribo-bot-backup-prod`（可选 `ribo-bot-backup-test`） |
| prefix | `persistent/bot-workspaces` |
| region | `ap-southeast-1` |

AK/SK 与 restic 密码没有默认值，必须输入或由环境变量提供。

装完会生成：

```
/etc/digen-bot/backup-repos.json          节点侧 repo 注册表（0600）
/etc/digen-bot/backup-repo-register.json  给控制面登记的 payload（0600）
```

**还差一步（脚本会提示）**：控制面 `digen-agent` 必须登记同一个 `repo_id`，否则节点收到
`:backup` 请求会 404/409：

```bash
curl -X POST "$ADMIN/api/v1/admin/bots/cloud/backup/repos" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H 'Content-Type: application/json' \
  --data @/etc/digen-bot/backup-repo-register.json
```

同时把节点的 region 改成与 repo 一致（S3 为全局，留空；NFS 必须同 region）。凭证（AK/SK、
`DIGEN_RESTIC_PASSWORD`）只存在节点 `/etc/digen-bot/digen-bot.env`，不进数据库。

同一 repo 的所有节点必须使用一致的 `DIGEN_RESTIC_PASSWORD`——迁移是“目标节点从 repo
restore”，密码不一致等于备份在新节点上不可用。丢了密码 = 备份全部不可恢复，请进 vault。

### 非交互 / 批量装机

```bash
sudo ./install.sh install --version v2026.11.13 \
  --backup-backend s3 \
  --backup-endpoint https://s3.ap-southeast-1.wasabisys.com \
  --backup-bucket ribo-bot-backup-prod \
  --backup-prefix persistent/bot-workspaces
# AK/SK 与 restic 密码只从环境变量取（避免 ps/history 泄露）
export DIGEN_BACKUP_AK=... DIGEN_BACKUP_SK=... DIGEN_RESTIC_PASSWORD=...

# 同 region 的第二个 NFS 节点（region 必填，repo id 默认 nfs-<region>）
sudo DIGEN_NODE_REGION=cn-1 ./install.sh install --version v2026.11.13 \
  --backup-backend nfs --backup-nfs-path /var/lib/digen/backup/workspaces
```

要点：

- 不给 `--backup-backend` 且非 TTY（CI / `curl | bash`）→ 按“不启用”处理，不会卡住。
- S3 的 endpoint / bucket 有默认值（Wasabi 新加坡 + `ribo-bot-backup-prod`），回车即接受；
  bucket 也可在交互时选 `ribo-bot-backup-test`，或用 `--backup-bucket` 覆盖。非交互时取生产桶默认，
  但 AK/SK 和 restic 密码只能由环境变量提供（缺失会直接报错）。
- API 端口默认 `8000` 且只在首次安装时询问；非交互安装取默认，也可用 `DIGEN_LISTEN` 指定完整
  `host:port`。升级/重装不会重问，保留现有配置。
- 已存在 `backup-repos.json` 时升级/重装一律不覆盖，也不会再问；要换后端请先移走该文件。
  （旧条目别删：`bot.workspace_backup.repo_id` 还指着它，删了历史快照 restore 不了。）
- repo id 约定 `<type>-<位置或角色>`：`s3-wasabi`、`s3-mirror`、`nfs-cn-1`。
  **不要写 `default` / `enabled` 这类可变状态**（控制面上是独立开关，取消勾选后 id 就自相矛盾）。
  只允许小写字母 / 数字 / 中划线、2-41 字符（`^[a-z0-9][a-z0-9-]{1,40}$`）：安装时按这个规则先校验，
  控制面 `POST /backup/repos` 也按同一规则 400。id 是控制面和节点共同的 key，落库后不能原地改
  （`bot.workspace_backup.repo_id` 是外键），历史上已有不合规 id 的老机器升级时只 warn。
- NFS 后端不允许把备份目录放进 workspace 主数据目录（备份会被卷进备份自身）。
- `check` 会校验 restic 是否安装、密码是否配置、NFS region 是否一致、S3 endpoint 是否可达。

## 升级、检查、卸载

```bash
sudo ./install.sh upgrade --version v2026.11.13
sudo ./install.sh check
sudo ./install.sh uninstall [--purge]
```
