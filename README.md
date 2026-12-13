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

### 方式二：裸机安装（Ubuntu / Debian VPS 和 OpenWrt）

以 root 登录。全新安装固定在 `/root/hls-prism`，主程序、`prism.env`、`config/` 和 `scripts/menu.sh` 都在这里。两个全局命令是软链接，请保留项目目录。

```sh
git clone https://github.com/jason-vr3/hls-prism.git /root/hls-prism
cd /root/hls-prism
sh scripts/install.sh
```

安装完成后单独执行 `hls-prism-menu`。安装脚本采用默认端口 8080、缓存 128 MB、均衡模式，自动获取公网 IPv4。需要指定参数时，把安装命令换成 `RELAY_HOST=tv.example.com RELAY_PORT=8088 CACHE_MB=128 sh scripts/install.sh`，将域名换成自己的地址。管理端口 19090 保留给本机。

## 升级与卸载

* 裸机运行 `hls-prism-menu`。历史版本如已注册 `EnvironmentFile=/opt/hls-prism/prism.env` 和 `ExecStart=/usr/local/bin/hls-prism serve`，升级沿用这套路径。用 `systemctl show hls-prism -p EnvironmentFiles -p ActiveState` 确认实际目录。无需重复安装或手动复制配置。
* Docker 继续在原 Compose 目录运行 `bash scripts/menu.sh`，保留 `.env` 和 `./config:/app/config` 挂载。使用 LuCI 或 docker run 的用户请先确认配置已持久化，按原参数换镜像。
* 进入菜单按 6，输入 YES，等待升级完成后刷新原订阅。

### 旧版首次升级

先进入原项目目录，裸机通常为 `cd /root/hls-prism`。仅有旧版运行目录时进入 `/opt/hls-prism`。需要 Bash、curl、sha256sum、HTTPS 证书，Git 项目还需 Git。OpenWrt Docker 在原 Compose 目录执行，把第一行改为 `backend=docker`。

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
* 第 7 项输入 `DELETE` 卸载，保留配置、用户和备份。裸机移除服务、主程序和快捷命令，Docker 仅删除目标容器。

### 裸机启动失败

执行 `journalctl -u hls-prism -n 20 --no-pager`。若提示 `unknown port`，检查服务实际引用的 prism.env。旧安装脚本可能把粘贴的下一条命令作为端口读入。请先备份该文件，再将 RELAY_PORT 改为有效端口（如 8080），LISTEN_ADDR 对应改为 `:8080`。执行 `systemctl restart hls-prism`，用 `curl -fsS http://127.0.0.1:19090/healthz` 验证。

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
