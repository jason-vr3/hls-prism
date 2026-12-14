# HLS-Prism

轻量级 HLS 按需代理，支持多用户订阅、清晰度选择和内存缓存。适用于 Ubuntu、Debian 和 OpenWrt，可直接运行或使用 Docker Compose。

直播默认使用均衡模式。支持 MPEG-TS 流式转发和短清单预取，自动启用。

## 一键安装

以 root 登录，选择安装方式，填写播放器可访问的 IPv4 或域名及端口。两种方式可同时运行，端口须不同，频道、用户和备份各自独立。

| 安装方式 | 目录 | 宿主机命令 | 默认端口 |
| --- | --- | --- | --- |
| 1 裸机 | `/root/hls-prism` | `hls-menu` | 8080 |
| 2 Docker | `/root/hls-prism-docker` | `hls-docker-menu` | 8081 |

```sh
curl -fsSL https://github.com/jason-vr3/hls-prism/releases/latest/download/install.sh | sh
```

Ubuntu / Debian 测试机未安装 Docker 时，可选 **5** 运行 [Docker 官方安装脚本](https://get.docker.com/)，返回后选 **2** 部署项目。生产环境建议按[官方文档](https://docs.docker.com/engine/install/)安装。

**OpenWrt** 选 **6 → 1** 只读检测。按需选 **2** 补基础依赖、**3** 装 Docker 和 Compose、**4** 启动服务、**5** 查看存储。按 **0** 返回后选 **2** 部署项目。

新装 Docker 使用固定网桥 `br-hls-prism`，升级保留原网桥。OpenWrt 选 **6 → 6** 或在 Docker 管理菜单选 **4 → 5**，查看[网桥检测与防火墙指引](docs/usage.md#openwrt-网桥与防火墙)。仅提示，不改防火墙。

安装完成后输入对应的管理命令，按 **2 → 2** 添加单个 M3U8，或按 **2 → 5** 导入远程 [channels.m3u](config/channels.example.m3u)。按 **2 → 9** 导出上游清单。返回首页复制播放器订阅地址。

<details>
<summary>安装前准备</summary>

Ubuntu / Debian 缺少工具时执行以下命令。

```sh
prism_deps() {
  apt-get update || return 1
  apt-get install -y git curl bash ca-certificates coreutils
}
prism_deps
```

OpenWrt 一键入口需要 curl 和 CA 证书。请确认 `/root` 可持久保存，Docker 数据盘空间充足。支持 `docker compose` 和兼容的 `docker-compose`。[环境管理说明](docs/usage.md#openwrt-环境管理)

</details>

## 分步安装

与一键安装二选一。按需选择，任一步失败即停止。

**裸机**（Ubuntu、Debian、OpenWrt 原生）

```sh
prism_native() {
  cd /root || return 1
  git clone https://github.com/jason-vr3/hls-prism.git || return 1
  cd hls-prism || return 1
  sh scripts/setup.sh native
}
prism_native
```

**Docker Compose**（普通 Linux 和 OpenWrt）

```sh
prism_docker() {
  cd /root || return 1
  git clone https://github.com/jason-vr3/hls-prism.git hls-prism-docker || return 1
  cd hls-prism-docker || return 1
  sh scripts/setup.sh docker
}
prism_docker
```

## 日常管理

找不到命令时，重新运行一键安装脚本，选 **3 管理裸机** 或 **4 管理 Docker**。旧 Docker 仍用 `/root/hls-prism` 和 `hls-menu`，升级不会自动搬移数据。若要腾出裸机目录，先选 6 升级，再按[迁移说明](docs/usage.md#迁移旧-docker)操作。

| 操作 | 菜单 |
| --- | --- |
| 频道、用户、清晰度 | 2、3、5 |
| 播放质量 | 1 → 1 |
| 播放模式 | 4 → 播放模式，默认均衡（目标 8 秒） |
| 升级 | 6 → `YES` |
| 保留配置卸载 | 7 → 1 → `DELETE` |
| 彻底卸载 | 7 → 2 → `DELETE ALL` |
| 服务已移除，检查并清理残留 | 7 → 3 → `DELETE ALL` |
| 备份与恢复 | 8 |

彻底卸载会删除整个项目目录，请提前将备份复制到目录外。仅转发有权使用的媒体流，订阅地址含 Token，请勿公开。

[使用指南](docs/usage.md) · [版本下载](https://github.com/jason-vr3/hls-prism/releases) · [MIT](LICENSE)
