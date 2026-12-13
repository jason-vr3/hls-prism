# HLS-Prism

按需转发 HLS，支持多用户订阅、清晰度选择和内存缓存。仅使用有权转发的频道，订阅地址含 Token，请勿公开。

## 全新安装

以 root 操作。裸机、普通 Docker 和 OpenWrt Docker 统一使用 `/root/hls-prism`，同一目录只选一种部署。**已有安装直接看[升级与卸载](#升级与卸载)，不要重复克隆。**

Ubuntu / Debian 先执行 `apt-get update && apt-get install -y git curl bash ca-certificates coreutils`。OpenWrt 请准备 Bash、支持 HTTPS 的 Git、curl、CA 证书、sha256sum 和 pgrep，确认 `/root` 可持久保存且空间充足。

```sh
cd /root && git clone https://github.com/jason-vr3/hls-prism.git && cd hls-prism
```

克隆成功后，在项目目录选择以下一种方式。

### VPS 裸机

```sh
sh scripts/install.sh
```

默认端口 8080。用 `systemctl status hls-prism` 查状态，`journalctl -u hls-prism -n 30` 查日志。

### 普通 Docker 和 OpenWrt Docker

先安装 Docker 和 Compose 插件。将下方 IP 换成播放器可访问的服务器或路由器地址。配置保存在 `.env` 和 `./config`，不改变 Docker 数据盘位置。

```sh
cd /root/hls-prism && docker compose version &&
test ! -e prism.env && test ! -e .env && test ! -e config/channels.conf &&
sed 's/^RELAY_HOST=.*/RELAY_HOST=192.168.1.1/' .env.example > .env &&
cp config/channels.example.conf config/channels.conf &&
docker compose pull && docker compose up -d &&
bash scripts/menu.sh --install-command
```

在原项目目录用 `docker compose ps` 查状态，`docker compose logs --tail 30` 查日志。

### OpenWrt 原生

使用 procd，先替换路由器地址。重启命令为 `/etc/init.d/hls-prism restart`。

```sh
RELAY_HOST=192.168.1.1 CACHE_MB=32 sh scripts/install.sh
```

## 升级与卸载

在宿主机输入 `hls-menu`，或进入原项目目录运行 `bash scripts/menu.sh`。旧版 VPS 沿用注册的服务路径，旧 Compose 沿用原目录，均无需搬迁。

| 操作 | 菜单 |
| --- | --- |
| 导入频道 / 设置清晰度 | 2 / 5，订阅地址在首页 |
| 升级 | 6 → `YES`，播放短暂中断，Git 工作区须干净 |
| 保留配置卸载 | 7 → 1 → `DELETE` |
| 彻底卸载 | 7 → 2 → `DELETE ALL` |
| 备份或恢复 | 8，彻底卸载前请把备份复制到目录外 |

**彻底卸载会删除确认列表内的整个项目目录**，包括 Git 仓库、用户和备份。旧 VPS 检查 `/opt/hls-prism` 和 `/root/hls-prism`。Compose 删除服务与项目网络，闲置官方镜像（含可确认归属的无标签镜像）逐个确认。卸载后复查标准路径及项目名称，外部卷、外部备份、共享资源和来源不明的镜像保留。

### 旧版没有卸载菜单

VPS 用默认值。普通及 OpenWrt Compose 把第一行改为 `backend=docker`，先进入原项目目录。可用以下命令查目录，若为空请核实是否为 LuCI 或 docker run 部署。

```sh
docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' hls-prism
```

```sh
backend=baremetal
(
  set -eu
  work=$(mktemp -d)
  trap 'rm -f "$work/menu.sh" "$work/checksums.txt"; rmdir "$work"' EXIT
  url=https://github.com/jason-vr3/hls-prism/releases/download/v2.3.5
  curl -fsSL "$url/menu.sh" -o "$work/menu.sh"
  curl -fsSL "$url/checksums.txt" -o "$work/checksums.txt"
  (cd "$work" && grep '  menu.sh$' checksums.txt | sha256sum -c -)
  PRISM_BACKEND="$backend" PRISM_PROJECT_DIR="$PWD" bash "$work/menu.sh" --uninstall
)
```

选 **2**，核对完整路径后输入 `DELETE ALL`，完成后执行 `cd /root`。仅剩目录时改用 `--purge-leftovers`，仅清理镜像用 `--clean-images`，要打开升级菜单则去掉 `--uninstall`。

**LuCI / docker run** 请先用 `docker inspect -f '{{json .Mounts}}' hls-prism` 核实挂载。通过原工具删除对应容器，单独检查配置和卷的归属。升级时保留挂载和环境参数，用新版镜像重建容器。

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
