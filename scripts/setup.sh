#!/bin/sh
# Fresh installs only. Read the wizard from the terminal, never the download pipe.
set -eu

stop() { printf '%s\n' "$*" >&2; exit 1; }
unused() {
  if [ -e "$1" ] || [ -L "$1" ]; then stop "已存在 $1，停止安装。"; fi
}

setup() {
  dir=/root/hls-prism
  [ "$(id -u)" = 0 ] || stop "请以 root 运行。"
  mode=${1:-}
  if [ -z "$mode" ]; then
    unused "$dir"
    printf 'HLS-Prism  ·  %s\n  1) 裸机（systemd / procd）\n  2) Docker Compose\n\n  \033[33m0) 退出\033[0m\n请选择 [1]: ' "$dir"
    IFS= read -r choice
    case "$choice" in 1|'') mode=native ;; 2) mode=docker ;; 0) exit 0 ;; *) stop "无效选项" ;; esac
  else
    [ "$(pwd -P)" = "$dir" ] || stop "请进入 $dir"
    case "$mode" in native|docker) ;; *) stop "请选择 native 或 docker" ;; esac
    unused .env
    unused prism.env
    unused config/channels.conf
    unused config/tokens/main.txt
  fi
  for item in /usr/local/bin/hls-menu /usr/local/bin/hls-prism /etc/systemd/system/hls-prism.service /etc/init.d/hls-prism; do
    unused "$item"
  done
  if [ "$#" = 0 ] && command -v apt-get >/dev/null; then
    if ! command -v git >/dev/null || ! command -v bash >/dev/null || ! command -v sha256sum >/dev/null; then
      printf '缺少工具，使用 apt 安装 Git、Bash、curl、CA 证书及 coreutils？[y/N] '
      IFS= read -r consent
      case "$consent" in y|Y) apt-get update; apt-get install -y git bash curl ca-certificates coreutils ;; *) exit 1 ;; esac
    fi
  fi
  for tool in git bash curl sha256sum; do
    command -v "$tool" >/dev/null || stop "请先安装 $tool"
  done
  if [ "$mode" = docker ]; then
    docker compose version
    names=$(docker ps -a --format '{{.Names}}')
    if printf '%s\n' "$names" | grep -qx hls-prism; then stop "已存在同名容器"; fi
  elif [ ! -d /run/systemd/system ] && [ ! -f /etc/openwrt_release ] && ! command -v procd >/dev/null; then
    stop "需要 systemd 或 OpenWrt procd"
  fi
  printf '播放器访问的 IPv4 或域名（不含协议和端口）: '
  IFS= read -r RELAY_HOST
  case "$RELAY_HOST" in ''|*[!a-zA-Z0-9.-]*|[.-]*|*..*|*[-.]) stop "地址格式错误" ;; esac
  printf '服务端口 [8080]: '
  IFS= read -r RELAY_PORT
  RELAY_PORT=${RELAY_PORT:-8080}
  case "$RELAY_PORT" in *[!0-9]*|0*|??????*|19090) stop "端口无效或已保留" ;; esac
  [ "$RELAY_PORT" -le 65535 ] || stop "端口超出范围"
  CACHE_MB=128
  if [ -f /etc/openwrt_release ]; then CACHE_MB=32; fi
  export RELAY_HOST RELAY_PORT CACHE_MB
  if [ "$#" = 0 ]; then
    mkdir -m 700 "$dir"
    if ! git clone https://github.com/jason-vr3/hls-prism.git "$dir"; then
      rmdir "$dir" 2>/dev/null || true
      stop "下载失败，请检查网络和 Git HTTPS 支持。"
    fi
    cd "$dir"
  fi
  if [ "$mode" = native ]; then
    sh scripts/install.sh
    return
  fi
  docker compose pull
  (
    umask 077
    set -C
    sed -e "s/^RELAY_HOST=.*/RELAY_HOST=$RELAY_HOST/" \
        -e "s/^RELAY_PORT=.*/RELAY_PORT=$RELAY_PORT/" \
        -e "s/^CACHE_MB=.*/CACHE_MB=$CACHE_MB/" .env.example > .env
    cat config/channels.example.conf > config/channels.conf
  )
  docker compose up -d --no-build
  attempt=0
  until docker compose exec -T hls-prism hls-prism stats --json 2>/dev/null | grep -q '"channels"'; do
    attempt=$((attempt+1))
    [ "$attempt" -lt 15 ] || stop "启动检查失败，请在项目目录查看 docker compose logs"
    sleep 1
  done
  PRISM_BACKEND=docker bash scripts/menu.sh --install-command
  echo "安装完成，输入 hls-menu 管理。"
}

setup "$@" </dev/tty
