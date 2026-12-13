# hls-prism

轻量级、**零磁盘写入**、**0 秒真按需**的私有 HLS 边缘代理与清晰度分光网关。

把你有权访问的标准 HLS（RFC 8216）直播源通过自有节点中转，支持**按清晰度动态拆分**（按源站档位提供 480p、720p 和 1080p）、**每用户独立 Token 鉴权**、**内存微缓存多人共享回源**，以及 **TiviMate / APTV 在线 M3U 订阅**。

## 核心特性

- **0 秒真按需，极度省流量**：纯请求驱动代理，没人看时 0 CPU、0 回源流量；换台或关播放器当秒停止回源，无后台空转浪费。
- **动态分光 480p / 720p / 1080p**：自动解析标准 HLS Master Playlist 的 `RESOLUTION` / `BANDWIDTH`，无需硬编码特定源站路径；同时自动保留音视频分离轨（含多语音轨）与合流轨，并自动中转跨域名 AES-128 密钥。
- **内存微缓存 + `singleflight` 去重**：分片缓存全在 RAM 中（默认上限 128MB），**零硬盘写入**（保护路由器闪存与 VPS SSD）；多人同时看同一台、或同时看 720p/1080p 共用音轨时，节点只向源站拉 1 份流量。
- **全平台统一部署**：单二进制零外部依赖（无需安装 FFmpeg、Nginx、Python），一套代码同时支持：
  - **Docker**（约 14MB 多架构镜像：`linux/amd64`、`linux/arm64`、`linux/arm/v7`）
  - **VPS 裸机**（Ubuntu / Debian `systemd` 一键安装）
  - **OpenWrt 路由器**（支持 Docker 或原生 `procd` 裸机直接运行）
- **完善的安全与运维**：
  - 每用户独立 Token，热重载秒级生效且**不断开其他观众**；
  - 单 Token 并发连接限制 + 按用户统计累计流量（MB/GB）与近 5 分钟在线观众；
  - 内置 `/<token>/playlist.m3u` 在线订阅地址与交互式管理菜单 `menu.sh`。

---

## 快速开始

### 方式一：Docker Compose（推荐，VPS 与 OpenWrt 通用）

```bash
git clone https://github.com/jason-vr3/hls-prism.git
cd hls-prism
cp .env.example .env                      # 修改 RELAY_HOST 和 RELAY_PORT
cp config/channels.example.conf config/channels.conf  # 填入你有权转发的标准 HLS 源
docker compose up -d
bash scripts/menu.sh                      # 进入交互式管理菜单
```

首次启动会自动生成 `config/tokens/main.txt`，在菜单主界面 即可看到在线 M3U 订阅地址。

### 方式二：纯软件裸机一键安装（Ubuntu / Debian VPS & OpenWrt）

```bash
git clone https://github.com/jason-vr3/hls-prism.git
cd hls-prism
sudo sh scripts/install.sh
hls-prism-menu                            # 进入交互式管理菜单
```

---

## v2.2.1 安装、升级与卸载

**已有安装请先确认当前服务路径，直接使用下方升级步骤。** 全新裸机安装默认使用执行安装脚本的项目根目录。请将项目放在长期保留、仅管理员可写的位置，例如 `/root/hls-prism`。程序 `hls-prism`、`prism.env`、`config/` 和 `scripts/menu.sh` 位于同一目录，`/usr/local/bin/` 下的程序和菜单命令均为软链接。删除或移动项目会导致服务重启失败。安装到自定义目录可执行 `sudo INSTALL_DIR=/srv/hls-prism sh scripts/install.sh`。

| 当前部署 | 升级入口和实际位置 |
|---|---|
| 项目目录裸机 | 在原项目目录执行 `bash scripts/menu.sh` 或使用 `hls-prism-menu`。沿用注册服务的程序路径和配置。 |
| 旧版独立目录裸机 | 继续使用原先的 `prism.env` 与程序，例如 `/opt/hls-prism` 和 `/usr/local/bin/hls-prism`。只有运行目录时可直接在该目录升级。 |
| 源码和服务分开 | 从源码目录发起升级可同时快进 Git 源码和升级运行程序。服务配置以 systemd 的 EnvironmentFile 或 procd 引用为准。两份 prism.env 冲突时停止，请核对实际使用的文件。 |
| OpenWrt Docker Compose | 进入原 Compose 目录，保留 .env、端口及挂载的 config。可位于 SSD、U 盘等自定义目录。 |

systemd 可执行 `systemctl show hls-prism -p EnvironmentFiles -p ActiveState` 确认目录。Docker 可执行 `docker inspect -f '{{range .Mounts}}{{println .Source .Destination}}{{end}}' hls-prism` 核对 /app/config 对应的宿主路径。手工运行的二进制、自定义服务或 LuCI 独立容器需要按原方式维护。

裸机运行 `hls-prism-menu`，Docker 在原 Compose 目录运行 `bash scripts/menu.sh`。第 6 项输入 `YES` 升级到最新正式版，播放会短暂中断。保持原公网地址、端口、频道和用户 Token 即可继续使用原订阅。完成后重新打开菜单，在播放器中刷新订阅并重新开台。

### 旧版首次升级

**包括 v2.2.0 用户**，第一次请使用以下临时菜单。先进入原项目目录（例如 `cd /root/hls-prism`），只有独立运行目录时进入该目录。需要 Bash、curl、sha256sum、HTTPS 证书，Git 项目还需 Git。以 root 操作裸机。OpenWrt Docker 用户进入原 Compose 目录后将第一行改为 `backend=docker`。核对菜单显示的配置目录，按 6，输入 YES。完成后运行 `hls-prism version` 或 `docker exec hls-prism hls-prism version`，刷新原订阅并试播。

```sh
backend=baremetal
(
  set -eu
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  url=https://github.com/jason-vr3/hls-prism/releases/download/v2.2.1
  curl -fsSL "$url/menu.sh" -o "$work/menu.sh"
  curl -fsSL "$url/checksums.txt" -o "$work/checksums.txt"
  (cd "$work" && grep '  menu.sh$' checksums.txt | sha256sum -c -)
  PRISM_BACKEND="$backend" PRISM_PROJECT_DIR="$PWD" bash "$work/menu.sh"
)
```

### 双目录与本地修改

从原 Git 项目升级时，仅支持干净的 main 分支和官方发布标签的快进更新。若检测到本地修改，请先执行 `git status --short`、`git diff` 核对并另存自定义内容。菜单不会强制重置。升级不会迁移或合并两份频道和用户数据。非 Git 目录只更新运行文件和菜单。

针对旧版独立菜单，升级后可在原 Git 项目执行 `bash scripts/menu.sh`，按 8 并输入 `LINK`。仅在两个菜单内容一致且配置无冲突时，将旧 menu.sh 改为指向项目 scripts/menu.sh 的链接。以后请保留该项目。若要解除关联，先在服务目录执行 `cp -L menu.sh menu.sh.copy && mv menu.sh.copy menu.sh`。保留独立菜单时无需执行此步骤。

* 裸机支持官方 systemd / procd 安装。程序按 CPU 架构下载并校验，服务定义与环境文件沿用原值。旧版等待片参数仅作启动兼容。
* Docker 支持官方 Compose V2 或 docker-compose V1、运行中的 `hls-prism` 服务、默认 GHCR latest 镜像和 `./config:/app/config` 挂载。菜单拉取正式版本镜像并重建该服务。Git 快进会更新受版本控制的 Compose 模板，保留 .env。若旧模板使用 LOADING_MODE，首次升级后再执行一次 `docker compose up -d hls-prism` 以应用新模板。LuCI 或 docker run 创建的独立容器需先核对挂载、端口和环境变量，再按原方式换镜像。配置仅存在容器内时，先导出 /app/config。
* 升级前会在安装目录或 Compose 目录创建私有 `.prism-backup.*`，包含配置和旧菜单，裸机还包含旧程序。Docker 保留本机镜像标签 `hls-prism:rollback`，下次升级会更新该标签。重启、健康检查或版本核对失败时自动尝试回滚。备份包含凭据，请妥善保管。确认稳定后可清理过期备份。
* 升级成功后保留最近 3 份由新版菜单标记成功的备份。失败的备份及旧版备份保留供人工核对。
* 第 7 项输入 `DELETE` 才会卸载。裸机移除服务、主程序、关联快捷命令和旧版独立菜单，保留项目脚本。Docker 仅停止并删除目标服务容器。配置、Token、环境文件、备份和 Docker 镜像保留。恢复时裸机按原目录重新安装，旧版分离目录请显式指定原 `INSTALL_DIR`，Docker 在原目录执行 `docker compose up -d hls-prism`。

## 频道配置（`config/channels.conf`）

一行一个源，用 `|` 分隔，改完后 **3 秒内自动热重载**（无需重启服务）：

```text
# 格式：频道id|显示名|分组名|主列表URL|输出档位(480p,720p,1080p,auto)
ch1|示例频道 1|Live|https://origin.example.com/live/ch1/master.m3u8|480p,720p,1080p
ch2|示例频道 2|Live|https://origin.example.com/live/ch2/master.m3u8|720p,1080p
```

对应输出链接：
- 480p：`http://<HOST>:<PORT>/<token>/ch1-sd/index.m3u8`
- 720p：`http://<HOST>:<PORT>/<token>/ch1/index.m3u8`
- 1080p：`http://<HOST>:<PORT>/<token>/ch1-fhd/index.m3u8`
- 在线 M3U 订阅：`http://<HOST>:<PORT>/<token>/playlist.m3u`

---

## 备选方案：纯 Nginx + `njs` + `tmpfs`

如果你偏好纯 Nginx 配置、只用 Docker 部署，仓库同时提供了轻量级 Nginx + `njs` 参考实现，详见 [alternatives/nginx-njs/README.md](alternatives/nginx-njs/README.md)。

---

## 使用须知

- 本项目为通用 HLS 反向代理与清晰度过滤工具，**不包含任何直播源地址**。
- 请仅用于你有合法权限访问或转发的媒体流，并遵守当地法律法规与源站服务条款。

## License

MIT

## 开发版运行说明

主菜单第 5 项按用户名选择 1080p、720p、480p，允许多选，例如输入 `2,3`。选择 0 恢复频道默认。覆盖配置在 `config/tokens/用户名.profiles`，内容示例为 `720p,480p`。不要将此目录提交到仓库。管理员更改后，客户端刷新原 `playlist.m3u` 即可。已经取消的档位在下次请求时失效，可能中断该档位的观看。

用户配置覆盖每个频道的默认档位。在线订阅并发检查主列表（最多五路，等待上限 2.5 秒），已知分辨率只列出精确匹配的档位。探测失败时保留配置项，避免暂时丢失频道。无分辨率信息的主列表仅能按最低带宽选流，单码率媒体列表直接透传，均不能保证实际分辨率。没有转码。命令行离线清单只展示配置，实际可用性以在线订阅为准。

`PLAYBACK_MODE=balanced` 默认在媒体列表刷新时预取最新一片，`smooth` 尝试最近两片。全局最多四个并行预取，不轮询空闲频道，不主动改变播放器直播延迟。修改模式后重启服务或重新创建容器。建议 OpenWrt 先使用 balanced。大于 16 MiB 的单个对象会明确报错，Range 在完整对象缓存后处理，不支持超大单文件分段。切换版本或服务重启后，已打开的频道如访问旧子链接，请重新开台。

旧版 OpenWrt procd 启动脚本可继续使用均衡模式。切换模式时需同步新版脚本中的 PLAYBACK_MODE 环境变量设置。Docker 本地开发版使用 `docker compose up -d --build --pull never`，并检查实际运行版本。仅在可信网络或 HTTPS 反向代理后使用，管理端口保持在回环地址。

在 Linux 上使用 Go 1.23 或更高版本运行 `bash scripts/verify.sh`，执行脚本语法检查、静态检查、模拟源测试和临时编译。安装 GCC 并启用 CGO 时还运行竞态检测。该脚本不启动生产服务。
