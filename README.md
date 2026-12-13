# hls-prism

轻量级、**零磁盘写入**、**0 秒真按需**的私有 HLS 边缘代理与清晰度分光网关。

把你有权访问的标准 HLS（RFC 8216）直播源通过自有节点中转，支持**按清晰度动态拆分**（按源站档位提供 480p、720p 和 1080p）、**每用户独立 Token 鉴权**、**内存微缓存多人共享回源**，以及 **TiviMate / APTV 在线 M3U 订阅**。

各级菜单的选项均为竖排。主菜单每 2 秒刷新，进入或返回下级菜单时更新顶部状态，输入期间不自动清屏。在线人数按近 5 分钟活跃的用户与 IP 组合统计，下载与上传为宿主机默认网卡总速率。主用户订阅地址包含密钥，分享截图前请遮挡。

## 核心特性

- **0 秒真按需，极度省流量**：纯请求驱动代理，没人看时 0 CPU、0 回源流量；换台或关播放器当秒停止回源，无后台空转浪费。
- **动态分光 480p / 720p / 1080p**：自动解析标准 HLS Master Playlist 的 `RESOLUTION` / `BANDWIDTH`，无需硬编码特定源站路径；同时自动保留音视频分离轨（含多语音轨）与合流轨，并自动中转跨域名 AES-128 密钥。
- **内存微缓存 + `singleflight` 去重**：分片缓存全在 RAM 中（默认上限 128MB），**零硬盘写入**（保护路由器闪存与 VPS SSD）；多人同时看同一台、或同时看 720p/1080p 共用音轨时，节点只向源站拉 1 份流量。
- **全平台统一部署**：单二进制零外部依赖（无需安装 FFmpeg、Nginx、Python），一套代码同时支持：
  - **Docker**（约 14MB 多架构镜像：`linux/amd64`、`linux/arm64`、`linux/arm/v7`）
  - **VPS 裸机**（Ubuntu / Debian `systemd`）
  - **OpenWrt 路由器**（支持 Docker 或原生 `procd` 裸机直接运行）
- **完善的安全与运维**：
  - 每用户独立 Token，热重载秒级生效且**不断开其他观众**；
  - 单 Token 并发连接限制 + 按用户统计累计流量（MB/GB）与近 5 分钟在线观众；
  - 内置 `/<token>/playlist.m3u` 在线订阅地址与交互式管理菜单 `menu.sh`。

---

## 快速开始

**已有安装？** 直接看[升级与卸载](#升级与卸载)。不要重复克隆，也不要用示例文件覆盖现有配置。

| 全新安装方式 | 项目目录 | 服务管理 |
| --- | --- | --- |
| [Ubuntu / Debian VPS 裸机](#ubuntu-与-debian-vps-裸机) | 固定 `/root/hls-prism` | systemd |
| [普通 Docker Compose](#普通-docker-compose) | 自选，示例 `/srv/hls-prism` | Docker Compose |
| [OpenWrt Docker Compose](#openwrt-docker-compose) | 持久化磁盘上的专用目录 | Docker Compose |
| [OpenWrt 原生](#openwrt-原生) | 固定 `/root/hls-prism` | procd |

选择其中一种方式，以 root 在宿主机上操作。每个代码块执行成功后再继续。安装后单独输入 `hls-menu`，按 **2** 导入有权使用的频道，回到首页复制主用户订阅地址。订阅地址包含 Token，请勿公开。请只在可信网络或 HTTPS 反向代理后使用。

### Ubuntu 与 Debian VPS 裸机

适用于使用 systemd 的 VPS。先安装工具，再进入 `/root` 克隆项目。克隆完成后，项目路径为 `/root/hls-prism`。

```sh
apt-get update &&
apt-get install -y git curl bash ca-certificates coreutils &&
cd /root &&
git clone https://github.com/jason-vr3/hls-prism.git &&
cd hls-prism &&
sh scripts/install.sh
```

默认端口 8080，缓存上限 128 MB。脚本尝试获取公网 IPv4。如需指定地址，先把上面最后一行换成 `RELAY_HOST=tv.example.com RELAY_PORT=8088 sh scripts/install.sh`，并替换示例域名。管理端口 19090 仅供本机访问。

- **管理**　运行 `hls-menu`。用 `systemctl status hls-prism --no-pager` 查看状态，用 `journalctl -u hls-prism -n 50 --no-pager` 查看日志。
- **升级**　按 **6**，输入 `YES`。完成后重新运行 `hls-menu`。
- **卸载**　按 **7**，选 **1** 保留配置，选 **2** 删除整个项目目录。

主程序、`prism.env`、`config/` 和 `scripts/menu.sh` 都在项目目录内。`/usr/local/bin/hls-prism` 与 `/usr/local/bin/hls-menu` 是软链接，运行期间请保留项目目录。

### 普通 Docker Compose

在 Linux 宿主机上准备 Git、Bash、curl、CA 证书、sha256sum 和文本编辑器。下例在 `/srv/hls-prism` 新建项目，已有安装请沿用原目录。以下命令要求 Docker 正在运行，并已安装 Compose 插件。

```sh
docker info && docker compose version
mkdir -p /srv
```

确认检查通过后再克隆。只在首次安装时复制示例文件。

```sh
cd /srv &&
git clone https://github.com/jason-vr3/hls-prism.git hls-prism &&
cd hls-prism &&
test ! -e .env && test ! -e config/channels.conf &&
cp .env.example .env &&
cp config/channels.example.conf config/channels.conf
```

在项目目录用 `vi .env` 或其他编辑器设置 `RELAY_HOST` 为播放器能访问的 IP 或域名，不要带协议或端口。设置 `RELAY_PORT` 为宿主机端口，默认 8080。保存后运行以下命令。

```sh
docker compose pull &&
docker compose up -d &&
docker compose ps &&
bash scripts/menu.sh --install-command
```

- **管理**　在宿主机输入 `hls-menu`。在原项目目录用 `docker compose logs --tail 50 hls-prism` 查看日志。
- **升级**　在原目录运行 `bash scripts/menu.sh`，按 **6**，输入 `YES`。保留 `.env` 和 `./config:/app/config`。
- **卸载**　在同一菜单按 **7**。选 **1** 保留配置，选 **2** 删除整个项目目录。

### OpenWrt Docker Compose

先确认 `/bin/bash` 可执行，`/usr/local/bin` 在 PATH 中。再确认 Docker 数据盘已挂载、可写且重启后仍会挂载。下例用 `/mnt/sda1`，请替换成实际挂载点。使用固件的软件包管理器准备 Bash、支持 HTTPS 的 Git、curl、CA 证书和 sha256sum。以下命令要求 Docker 正在运行，并已安装 Compose 插件。

```sh
docker info && docker compose version
df -h /mnt/sda1
```

确认检查通过后再克隆。只在首次安装时复制示例文件。

```sh
cd /mnt/sda1 &&
git clone https://github.com/jason-vr3/hls-prism.git hls-prism &&
cd hls-prism &&
test ! -e .env && test ! -e config/channels.conf &&
cp .env.example .env &&
cp config/channels.example.conf config/channels.conf
```

在项目目录用 `vi .env` 或其他编辑器设置 `RELAY_HOST` 为路由器的局域网 IP，不要带协议或端口。设置 `RELAY_PORT` 为宿主机端口，默认 8080。保存后运行以下命令。

```sh
docker compose pull &&
docker compose up -d &&
docker compose ps &&
bash scripts/menu.sh --install-command
```

- **管理**　在宿主机输入 `hls-menu`。在原项目目录用 `docker compose logs --tail 50 hls-prism` 查看日志。
- **升级**　在原目录运行 `bash scripts/menu.sh`，按 **6**，输入 `YES`。保留 `.env` 和 `./config:/app/config`。
- **卸载**　在同一菜单按 **7**。选 **1** 保留配置，选 **2** 删除整个项目目录。请核对挂载点，项目应放在磁盘下的独立子目录。

#### LuCI 或 docker run 创建的容器

这类容器不能直接用 Compose 菜单升级或卸载。先用 `docker inspect -f '{{json .Mounts}}' hls-prism` 核对挂载，容器名按实际修改。先进入持久化磁盘上的备份目录。若 `/app/config` 未持久化，先用 `docker cp hls-prism:/app/config ./prism-config-backup` 复制到新的持久化备份目录并核对频道和用户文件。另行记录端口、环境变量和重启策略。

升级时拉取 `docker pull ghcr.io/jason-vr3/hls-prism:latest`，再通过原管理工具按原参数重建容器，确保挂载回原配置。卸载时从原管理工具停止并删除对应容器。外部配置和卷需单独核对，确认没有其他服务使用后再决定是否清理。

### OpenWrt 原生

适用于 procd，直接运行 Linux 二进制。先检查设备架构、持久化空间及可用内存。当前安装脚本识别 x86_64/amd64、aarch64/arm64、armv7*/armhf、mipsel/mipsle。若 `uname -m` 只显示 `mips`，脚本会停止，请勿猜测字节序。

```sh
uname -m
df -h /root
free
```

使用固件的软件包管理器准备 Bash、Git 及其 HTTPS 支持、curl、CA 证书、sha256sum 和 pgrep。确认 `/bin/bash` 可执行。将下方 `192.168.1.1` 换成播放器可访问的路由器地址，缓存上限按设备可用内存调整。

```sh
cd /root &&
git clone https://github.com/jason-vr3/hls-prism.git &&
cd hls-prism &&
RELAY_HOST=192.168.1.1 CACHE_MB=32 sh scripts/install.sh
```

- **管理**　运行 `hls-menu`。若 PATH 不含 `/usr/local/bin`，运行 `bash /root/hls-prism/scripts/menu.sh`。用 `/etc/init.d/hls-prism restart` 重启，用 `logread | grep hls-prism` 查日志。
- **升级**　按 **6**，输入 `YES`，完成后重新打开菜单。
- **卸载**　按 **7**，选 **1** 保留配置，选 **2** 删除整个项目目录。

## 升级与卸载

先把需要保留的配置和用户数据备份到项目目录外。升级会短暂中断播放。当前菜单按 **6** 升级、按 **7** 卸载。没有这些选项时，使用[旧版首次升级](#旧版首次升级)中的临时菜单。

- **历史裸机**　已注册 `/opt/hls-prism/prism.env` 和 `/usr/local/bin/hls-prism` 的服务沿用原路径。systemd 用 `systemctl cat hls-prism` 核对，OpenWrt 用 `grep -E 'prism.env|/hls-prism serve' /etc/init.d/hls-prism` 核对。不要自行移动配置。
- **保留配置后重装**　新式裸机在原 `/root/hls-prism` 执行 `sh scripts/install.sh`。Compose 在原目录执行 `docker compose up -d`，再运行 `bash scripts/menu.sh --install-command`。两种方式均无需重新克隆。历史分离安装应先备份原配置，不能直接按新式路径重装。

### 旧版完整卸载

旧版仍在运行时，可使用下方临时菜单，按 7 进入卸载。裸机选择 `backend=baremetal`，Docker 和 OpenWrt Compose 进入原项目目录后选择 `backend=docker`。

| 选择 | 确认词 | 结果 |
|---|---|---|
| 1 保留配置 | `DELETE` | 移除裸机服务、程序和快捷方式，或移除 Compose 服务容器。保留频道、环境文件、Token 和备份。 |
| 2 彻底卸载 | `DELETE ALL` | 删除整个专用项目目录，包括 Git 仓库、配置、用户、备份及自行放入的其他文件。旧订阅立即失效。 |

请先复制需要保留的文件到目录外。核对预览中的绝对路径，再输入确认词。裸机清理 /root/hls-prism；旧版分离安装会同时检查 /opt/hls-prism 和 /root/hls-prism。单服务 Docker Compose 会执行 down，删除项目目录。遇到其他服务、共享配置或嵌套挂载请先检查部署。外部备份、镜像缓存、独立卷和 LuCI 或 docker run 创建的容器需单独管理。

### 旧版已卸载但目录还在

以 root 执行下方命令。裸机可直接运行，Docker 和 OpenWrt Compose 先进入原项目目录，把第一行改为 `backend=docker`。仅在原服务或容器已移除时使用。提示后输入 `DELETE ALL`，退出后先执行 `cd /root` 再重装。

```sh
backend=baremetal
(
  set -eu
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  url=https://github.com/jason-vr3/hls-prism/releases/download/v2.3.2
  curl -fsSL "$url/menu.sh" -o "$work/menu.sh"
  curl -fsSL "$url/checksums.txt" -o "$work/checksums.txt"
  (cd "$work" && grep '  menu.sh$' checksums.txt | sha256sum -c -)
  PRISM_BACKEND="$backend" PRISM_PROJECT_DIR="$PWD" bash "$work/menu.sh" --purge-leftovers
)
```

### 旧版首次升级

以下命令也能直接打开旧版卸载入口。升级按 6 输入 YES，卸载按 7。先进入原项目目录，裸机通常为 `cd /root/hls-prism`。仅有旧版运行目录时进入 `/opt/hls-prism`。需要 Bash、curl、sha256sum、HTTPS 证书，Git 项目还需 Git。普通 Docker 和 OpenWrt Docker 均在原 Compose 目录执行，把第一行改为 `backend=docker`。

```sh
backend=baremetal
(
  set -eu
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  url=https://github.com/jason-vr3/hls-prism/releases/latest/download
  curl -fsSL "$url/menu.sh" -o "$work/menu.sh"
  curl -fsSL "$url/checksums.txt" -o "$work/checksums.txt"
  (cd "$work" && grep '  menu.sh$' checksums.txt | sha256sum -c -)
  PRISM_BACKEND="$backend" PRISM_PROJECT_DIR="$PWD" bash "$work/menu.sh"
)
```

### 升级前检查

Git 项目仅自动快进干净的 main 分支。若有本地修改，先用 `git status --short`、`git diff` 核对并另存改动。Docker 支持运行中的官方 Compose 服务和默认 latest 镜像。
* 升级前会在安装目录或 Compose 目录创建私有 `.prism-backup.*`，包含配置和旧菜单，裸机还包含旧程序。Docker 保留本机镜像标签 `hls-prism:rollback`，下次升级会更新该标签。重启、健康检查或版本核对失败时自动尝试回滚。备份包含凭据，请妥善保管。确认稳定后可清理过期备份。
* 升级成功后保留最近 3 份由新版菜单标记成功的备份。失败的备份及旧版备份保留供人工核对。
* 升级成功后使用 `hls-menu`，旧命令的项目软链接将被移除。

### Ubuntu / Debian 裸机启动失败

执行 `journalctl -u hls-prism -n 20 --no-pager`。若提示 `unknown port`，检查服务实际引用的 prism.env。旧安装脚本可能把粘贴的下一条命令作为端口读入。请先备份该文件，再将 RELAY_PORT 改为有效端口（如 8080），LISTEN_ADDR 对应改为 `:8080`。执行 `systemctl restart hls-prism`，用 `curl -fsS http://127.0.0.1:19090/healthz` 验证。

## 频道导入与备份

运行 `hls-menu` 按 2，可选择单个直播地址、整段粘贴（单独一行 END 结束）、宿主机文件或远程清单。支持 UTF-8 的 M3U、TXT、channels.conf，最大 4 MiB。单频道填写播放地址、名称和可选分组。远程清单只在操作时下载一次，请使用可信来源。

```text
新闻,#genre#
频道一,https://example.org/live/1/index.m3u8
频道二,https://example.org/live/2/index.m3u8
```

预览最多显示 12 条及统计。追加跳过重复地址，合并按显式 ID、已有地址或唯一同组同名匹配并保留原 ID，覆盖需要输入 REPLACE。列表解析失败时先检查报错行。写入后自动热重载，刷新播放器订阅时探测实际可用清晰度。按 5 设置用户档位。

主菜单按 8 备份或恢复频道和用户，快照保存在实例目录的 .prism-snapshot.* 下。恢复需要输入 RESTORE，恢复前会创建快照。环境参数独立保留。备份内含访问凭据，请限制读取权限。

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
