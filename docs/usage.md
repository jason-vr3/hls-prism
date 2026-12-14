# HLS-Prism 使用指南

## 上游清单 channels.m3u

用 UTF-8 保存 [channels.m3u 示例](../config/channels.example.m3u)，每个频道由一行 `#EXTINF` 和下一行 HTTP(S) 地址组成。可省略台标和节目单。建议为每个频道设置唯一、稳定的 `tvg-id`，例如 `ch76`。

```m3u
#EXTM3U x-tvg-url="https://example.org/epg.xml"
#EXTINF:-1 tvg-id="ch76" tvg-name="频道一" tvg-logo="https://example.org/76.png" group-title="香港频道",频道一
https://example.org/live/76/master.m3u8
```

| 管理菜单 | 用途 |
| --- | --- |
| 2 → 2 | 单个 M3U8 直链，输入名称和分组 |
| 2 → 3 | 粘贴清单，单独输入 END 完成 |
| 2 → 4 | 输入宿主机上的文件路径 |
| 2 → 5 | 输入远程清单直链。遇到 HLS 播放清单时按单频道添加 |
| 2 → 9 | 导出当前上游地址到 `config/channels.m3u`，已有文件需确认覆盖 |

导入清单最大 4 MiB，兼容 TXT 和 channels.conf。选择 **追加** 跳过重复地址，**合并** 更新频道并保留原顺序和未列出的频道，**覆盖** 按新清单顺序重建，需输入 `REPLACE`。合并优先匹配唯一的 tvg-id，也可通过相同网址或唯一同组同名匹配。重复的 tvg-id 仍用于 EPG，不能单独作为换源依据。

可把有权公开的清单托管到 GitHub Pages 或 Cloudflare Pages。远程地址明文显示，每次操作只导入一次。更新后重新导入，播放器刷新原订阅。导出文件含真实源地址，发布前检查密钥。台标和节目单地址随订阅下发，请使用允许分享的链接。

`channels.m3u` 用于维护和交换上游清单。确认导入后，程序将运行配置写到 `config/channels.conf` 并热重载。用户的 `playlist.m3u` 使用代理地址，按个人清晰度设置输出。主菜单按 8 备份或恢复频道和用户。

## 频道配置（`config/channels.conf`）

以下为内部格式。第六列可选，存放导入的 tvg 属性。一行一个源，用 `|` 分隔，改完后 **3 秒内自动热重载**（无需重启服务）：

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

如果你偏好纯 Nginx 配置、只用 Docker 部署，仓库同时提供了轻量级 Nginx + `njs` 参考实现，详见 [alternatives/nginx-njs/README.md](../alternatives/nginx-njs/README.md)。

---

## 开发版运行说明

主菜单第 5 项按用户名选择 1080p、720p、480p，允许多选，例如输入 `2,3`。选择 4 同时列出 720p 和 480p，5 恢复频道默认，0 返回。覆盖配置在 `config/tokens/用户名.profiles`，内容示例为 `720p,480p`。不要将此目录提交到仓库。管理员更改后，客户端刷新原 `playlist.m3u` 即可。已经取消的档位在下次请求时失效，可能中断该档位的观看。

用户配置覆盖每个频道的默认档位。在线订阅并发检查主列表（最多五路，等待上限 5 秒），已知分辨率只列出精确匹配的档位。探测超时或失败时暂不列出该源的具体档位，稍后刷新重试。无分辨率信息时只列一条“清晰度未知”，auto 保持原样。无分辨率信息的主列表仅能按最低带宽选流，单码率媒体列表直接透传，均不能保证实际分辨率。没有转码。用户管理的链接列表和命令行 `token m3u` 直接读取本机运行服务的订阅。条数按播放链接计算，同一频道有两档时计两条。

默认均衡。管理菜单 **4 → 播放模式** 切换后会重启服务。环境变量 `PLAYBACK_MODE` 可选 low（3 秒）、balanced（8 秒）、stable（16 秒）、ultra（24 秒），旧 smooth 对应 stable。

普通直播按完整分片延后发布，至少保留三片和三个目标分片时长。打开媒体清单后才开始后台刷新，同源共享，约 35 秒无人刷新后停止。短时回源失败时逐片释放预留内容，临时错误在超时预算内退避重试。短清单、内存不足或长时间断网都可能造成卡顿。点播、字节范围、低延迟 HLS 等特殊清单不调整播放窗口。

**1 → 1** 查看各流连续缓存、延后时长、后台清单请求耗时和恢复次数。连续缓存只计算尚未发布、分片及所需密钥与初始化文件均在内存中的连续时长，不含播放器缓冲。同一时间最多跟踪 32 条流、并发预取 4 个对象。

大于 16 MiB 的单个对象会明确报错，Range 在完整对象缓存后处理，不支持超大单文件分段。切换版本或服务重启后，已打开的频道如访问旧子链接，请重新开台。

Docker 本地开发版使用 `docker compose up -d --build --pull never`，并检查实际运行版本。仅在可信网络或 HTTPS 反向代理后使用，管理端口保持在回环地址。

在 Linux 上使用 Go 1.23 或更高版本运行 `bash scripts/verify.sh`，执行脚本语法检查、静态检查、模拟源测试和临时编译。安装 GCC 并启用 CGO 时还运行竞态检测。该脚本不启动生产服务。

## 迁移旧 Docker

仅在旧 Docker 占用 `/root/hls-prism` 且需要同时安装裸机时执行。先将重要数据备份到项目目录外，通过菜单 6 升级到 v2.5.0 或更新版本。确保原容器运行，关闭其他菜单，执行以下命令。

```sh
bash /root/hls-prism/scripts/migrate-docker.sh
```

核对目录，输入 `MIGRATE`。迁移会短暂停播，将整个目录移至 `/root/hls-prism-docker`，沿用原端口、用户、配置和备份。成功后用 `hls-docker-menu` 管理，安装裸机时选不同端口。若新容器启动失败，脚本会尝试移回并启动原实例。若回退也失败，请保留现场，勿重复安装或卸载。

## OpenWrt 环境管理

在一键安装主菜单选 **6**。选 **1** 检查系统、架构、内存、依赖、Docker 服务、Compose 和存储。选 **5** 查看项目与 Docker 数据目录。两项均不更新软件源或安装软件。

- **2** 补齐 Bash、Git HTTPS、curl、CA 证书、sha256sum、readlink、stty 等缺失依赖。
- **3** 通过当前固件的 opkg 或 apk 安装缺少的 Docker 组件。确认后才更新索引、模拟并执行安装。软件包可能自行启动服务、创建网络或改变防火墙。若依赖不匹配，请核对固件和软件源，勿强制安装内核模块。
- **4** 单独启动 dockerd。已运行时跳过，不重启现有容器。
- **0** 返回主菜单，选 **2** 安装 HLS-Prism。镜像支持 x86_64、ARM64、ARMv7，OpenWrt 默认缓存 32 MB。

检测结果反映本机状态，不验证远程仓库连通性。存储低于 64 MiB 时会提醒，实际需求取决于依赖、镜像和日志。安装器不会迁移 Docker 数据目录。优先使用 `docker compose`，备用 `docker-compose` 需支持项目使用的 Compose 命令及配置格式。

## OpenWrt 网桥与防火墙

一键安装菜单选 **6 → 6**，或在 `hls-docker-menu` 选 **4 → 5**。检查只读，列出项目网桥、容器 IP、发布端口、UCI 涵盖设备和显式的 docker → wan 转发。逻辑接口、通配符或其他规则也可能生效，检查结果不能代替实际连通性测试。

v2.5.4 起，安装器为新 Docker 实例选用 `docker-compose.bridge.yml`，网桥固定为 `br-hls-prism`。已占用时停止，不接管。升级保留已有网络，旧实例请按检测显示的 `br-…` 操作。重装前先核对同名设备已有的权限。网桥名称固定后，容器 IP 仍可能变化。

### 上游正常、下游返回 502

1. 登录 LuCI，打开 **网络 → 防火墙 → docker 区域 → 编辑 → 高级设置 → 涵盖设备**。部分版本在「常规设置」页列出区域。
2. 核对区域的输入、转发权限。仅在权限合适时勾选当前实例的实际网桥，保存并应用。不要选择全部网桥。没有 docker 区域时，先核对当前固件的网络分区。
3. 检查容器的 DNS、出口以及 docker 到 wan 的转发，再用频道管理 **2 → 8** 复测。已有 HTTP 502 时不需要为此开放公网入站。

### 播放器无法连接时检查通信规则

在 LuCI 打开 **网络 → 防火墙 → 通信规则（Traffic Rules）**。登录后也可以在管理地址打开 `/cgi-bin/luci/admin/network/firewall/rules`。检测会列出名称含 HLS-Prism 的候选项，不能据此判断权限或归属。先查看已有规则，确实被拦截时才点「添加」。填写名称 HLS-Prism、协议 TCP、实际受信来源区域（如 LAN 或 VPN）和允许的源 IP。根据实际匹配位置选一行。

| 流量匹配位置 | 目标区域 | 目标地址及端口 |
| --- | --- | --- |
| 已完成 Docker 目的地址转换的转发流量 | docker | 当前容器 IP，TCP 8080 |
| 本机进程接收流量 | 本设备（输入） | 路由器地址，实际发布端口 |

选择「接受」并保存，核对规则启用状态后「保存并应用」。仅允许需要的来源，避免整个 WAN 放行，不开放 19090 管理端口。修改后从播放器所在网络复测。[LuCI 页面](https://github.com/openwrt/luci/blob/master/applications/luci-app-firewall/root/usr/share/luci/menu.d/luci-app-firewall.json) · [Docker 端口转换](https://docs.docker.com/engine/network/firewall-iptables/)

### 卸载与失效记录

彻底卸载时可选查看手动清理清单。安装器没有创建 UCI 防火墙规则，不会自动移除用户配置。Docker 自行管理其容器和网络产生的运行时规则。卸载后若不再使用，回到上述页面核对专用通信规则与涵盖设备，保留共享项。

仅当设备不存在、Docker 网络和系统网络配置均未引用时，才提示疑似失效的 `br-<12位十六进制>` 或 `br-hls-prism`。停用但仍存在的网桥不会被当成残留。提示不代表设备曾属于本项目。
