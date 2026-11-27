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

节点配置在 `/etc/digen-bot/digen-bot.env`。脚本第一次运行时会生成它，并随机 `DIGEN_SERVICE_TOKEN` 和 `DIGEN_VIEWER_SECRET`。要改 `DIGEN_NODE_ID`、监听地址或 NAS 路径，在 `install` 之前写好这个文件，或者装完后改完再 `systemctl restart digen-bot`。

默认 `DIGEN_LISTEN=0.0.0.0:8000`（所有网卡）。`/metrics` 不鉴权，所以请用防火墙 /
安全组只放行可信网段；只想本机访问就设 `DIGEN_LISTEN=127.0.0.1:8000`。

## 升级、检查、卸载

```bash
sudo ./install.sh upgrade --version v2026.11.13
sudo ./install.sh check
sudo ./install.sh uninstall [--purge]
```
