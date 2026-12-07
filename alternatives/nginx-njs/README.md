# hls-prism (Nginx + njs + tmpfs 备选方案)

本目录提供纯 `nginx:alpine` + 内置 `njs` 模块 + `tmpfs` 内存微缓存的 Docker 实现，适合偏好纯 Nginx 配置的用户。

## 特性
- **0 秒真按需**、**零磁盘写入**（缓存挂载在 `tmpfs` 128MB 内存盘）
- 通过 `njs` 动态拆分 `720p` / `1080p` 主列表，并自动签名代理跨域名 AES-128 密钥
- 基于 Nginx `map` 做 Token 鉴权与 `limit_conn` 并发限制
- 修改 `config/channels.conf` 或 `config/tokens/*.txt` 后执行热重载即可不断流生效：
  ```bash
  docker exec hls-prism-nginx reload-config.sh
  ```

## 快速启动
```bash
cp .env.example .env
cp config/channels.example.conf config/channels.conf
# 编辑 config/channels.conf 填入你有权转发的标准 HLS 源
docker compose up -d --build
docker logs hls-prism-nginx
```
