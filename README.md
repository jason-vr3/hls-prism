# hls-prism

轻量级、**零磁盘写入**、**0 秒真按需**的私有 HLS 边缘代理与清晰度分光网关。

把你有权访问的标准 HLS（RFC 8216）直播源通过自有节点中转，支持**按清晰度动态拆分**（一条主列表自动分光出 `720p` 低带宽路和 `1080p` 高清路）、**每用户独立 Token 鉴权**、**内存微缓存多人共享回源**，以及 **TiviMate / APTV 在线 M3U 订阅**。

## 核心特性

- **0 秒真按需，极度省流量**：纯请求驱动代理，没人看时 0 CPU、0 回源流量；换台或关播放器当秒停止回源，无后台空转浪费。
- **动态分光 720p / 1080p**：自动解析标准 HLS Master Playlist 的 `RESOLUTION` / `BANDWIDTH`，无需硬编码特定源站路径；同时自动保留音视频分离轨（含多语音轨）与合流轨，并自动中转跨域名 AES-128 密钥。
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

首次启动会自动生成 `config/tokens/main.txt`，在菜单主界面或 `docker logs hls-prism` 即可看到在线 M3U 订阅地址。

### 方式二：纯软件裸机一键安装（Ubuntu / Debian VPS & OpenWrt）

```bash
git clone https://github.com/jason-vr3/hls-prism.git
cd hls-prism
sudo sh scripts/install.sh
hls-prism-menu                            # 进入交互式管理菜单
```

---

## 频道配置（`config/channels.conf`）

一行一个源，用 `|` 分隔，改完后 **3 秒内自动热重载**（无需重启服务）：

```text
# 格式：频道id|显示名|分组名|主列表URL|输出档位(720p,1080p,auto)
ch1|示例频道 1|Live|https://origin.example.com/live/ch1/master.m3u8|720p,1080p
ch2|示例频道 2|Live|https://origin.example.com/live/ch2/master.m3u8|720p,1080p
```

对应输出链接：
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
