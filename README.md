# HLS-Prism

轻量级 HLS 按需代理，支持多用户订阅、清晰度选择和内存缓存。适用于 Ubuntu、Debian 和 OpenWrt，可直接运行或使用 Docker Compose。

## 一键安装

以 root 登录，确认 `/root/hls-prism` 尚不存在。选择 **1 裸机** 或 **2 Docker Compose**，填写播放器可访问的 IPv4 或域名及端口（默认 8080）。

```sh
curl -fsSL https://github.com/jason-vr3/hls-prism/releases/latest/download/install.sh | sh
```

安装完成后输入 **`hls-menu`**，按 **2 → 2** 添加单个 M3U8，或按 **2 → 5** 导入远程 [channels.m3u](config/channels.example.m3u)。按 **2 → 9** 导出上游清单。返回首页复制播放器订阅地址。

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

OpenWrt 请准备 Bash、支持 HTTPS 的 Git、curl、CA 证书、sha256sum 和 pgrep，并确认 `/root` 可持久保存且空间充足。Docker 部署还需提前启动 Docker 并安装 Compose 插件。

</details>

## 分步安装

与一键安装二选一。以下两组命令只执行一组，任一步失败即停止。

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
  git clone https://github.com/jason-vr3/hls-prism.git || return 1
  cd hls-prism || return 1
  sh scripts/setup.sh docker
}
prism_docker
```

## 日常管理

在宿主机运行 `hls-menu`。如果 OpenWrt 找不到命令，先执行 `bash /root/hls-prism/scripts/menu.sh`，升级后执行 `bash /root/hls-prism/scripts/menu.sh --install-command` 注册快捷命令。

| 操作 | 菜单 |
| --- | --- |
| 频道、用户、清晰度 | 2、3、5 |
| 升级 | 6 → `YES` |
| 保留配置卸载 | 7 → 1 → `DELETE` |
| 彻底卸载 | 7 → 2 → `DELETE ALL` |
| 备份与恢复 | 8 |

彻底卸载会删除整个项目目录，请提前将备份复制到目录外。仅转发有权使用的媒体流，订阅地址含 Token，请勿公开。

[使用指南](docs/usage.md) · [版本下载](https://github.com/jason-vr3/hls-prism/releases) · [MIT](LICENSE)
