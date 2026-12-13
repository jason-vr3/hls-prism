#!/bin/sh
# hls-prism 一键裸机安装脚本（支持 Ubuntu/Debian systemd 与 OpenWrt procd）
# 用法：sudo sh scripts/install.sh
# 特性：单二进制零依赖，不装 nginx/ffmpeg/python，不覆盖已有频道和 token 配置。
set -eu

REPO="${PRISM_REPO:-jason-vr3/hls-prism}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
INSTALL_DIR="${INSTALL_DIR:-$ROOT_DIR}"
case "$INSTALL_DIR" in
  /|*/../*|*/..|*[!a-zA-Z0-9_./-]*|[!/]*) echo "请使用独立的绝对安装路径"; exit 1 ;;
esac
BIN_PATH="$INSTALL_DIR/hls-prism"

if [ "$(id -u)" != "0" ]; then
  echo "请使用 root 权限运行：sudo sh $0"
  exit 1
fi

# 1. 检测架构
ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64)   ARCH="amd64" ;;
  aarch64|arm64)  ARCH="arm64" ;;
  armv7*|armhf)   ARCH="armv7" ;;
  mipsel|mipsle)  ARCH="mipsle" ;;
  *) echo "暂不支持的架构: $ARCH_RAW"; exit 1 ;;
esac

# 2. 检测初始化系统
INIT_SYS="unknown"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT_SYS="systemd"
elif [ -f /etc/openwrt_release ] || [ -x /etc/init.d/rcS ] || command -v procd >/dev/null 2>&1; then
  INIT_SYS="openwrt"
fi

echo "== 1/4 准备 hls-prism 二进制 ($ARCH, $INIT_SYS) =="
if [ -e /etc/systemd/system/hls-prism.service ] || [ -e /etc/init.d/hls-prism ] ||
   [ -e /usr/local/bin/hls-prism ] || [ -L /usr/local/bin/hls-prism ] ||
   [ -e /usr/local/bin/hls-prism-menu ] || [ -L /usr/local/bin/hls-prism-menu ]; then
  echo "检测到已有安装，请使用新版菜单第 6 项升级。旧版迁移见 README。"
  exit 1
fi
if [ "$INIT_SYS" = unknown ]; then
  echo "需要 systemd 或 OpenWrt procd，已停止安装"; exit 1
fi
if [ "$INSTALL_DIR" = "$ROOT_DIR" ] && [ -d "$ROOT_DIR/.git" ] &&
   command -v git >/dev/null && ! git -C "$ROOT_DIR" diff --quiet -- scripts/menu.sh; then
  echo "菜单存在本地修改，请先核对"; exit 1
fi
if [ -f "$ROOT_DIR/.env" ] && [ -f "$ROOT_DIR/docker-compose.yml" ] && [ ! -f "$INSTALL_DIR/prism.env" ]; then
  echo "检测到 Compose 配置，请核实部署方式，避免共用同一配置目录"; exit 1
fi
mkdir -p /usr/local/bin "$INSTALL_DIR/scripts" "$INSTALL_DIR/config/tokens"
INSTALL_DIR=$(cd "$INSTALL_DIR" && pwd -P)
BIN_PATH="$INSTALL_DIR/hls-prism"
staged=$(mktemp "$BIN_PATH.new.XXXXXX")
trap 'rm -f "$staged" "$staged.sha256"' EXIT

if [ -x "$ROOT_DIR/hls-prism" ]; then
  echo "使用本地已编译的二进制：$ROOT_DIR/hls-prism"
  cp "$ROOT_DIR/hls-prism" "$staged"
elif [ -x "$ROOT_DIR/dist/hls-prism-linux-$ARCH" ]; then
  echo "使用本地预编译二进制：$ROOT_DIR/dist/hls-prism-linux-$ARCH"
  cp "$ROOT_DIR/dist/hls-prism-linux-$ARCH" "$staged"
elif command -v go >/dev/null 2>&1 && [ -f "$ROOT_DIR/go.mod" ]; then
  echo "检测到本地 Go，正在从源码编译..."
  (cd "$ROOT_DIR" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$staged" ./cmd/hls-prism)
else
  URL="https://github.com/${REPO}/releases/latest/download/hls-prism-linux-${ARCH}"
  echo "正在下载预编译二进制：$URL"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$URL" -o "$staged"
    curl -fsSL "${URL%/*}/checksums.txt" -o "$staged.sha256"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$staged" "$URL"
    wget -qO "$staged.sha256" "${URL%/*}/checksums.txt"
  else
    echo "错误：未找到 curl/wget，且本地未提供编译好的二进制。"
    exit 1
  fi
  awk -v name="hls-prism-linux-$ARCH" -v file="$staged" '$2==name {print $1 "  " file}' "$staged.sha256" | sha256sum -c -
fi
chmod 755 "$staged"
"$staged" version
mv -f "$staged" "$BIN_PATH"

echo "== 2/4 初始化配置目录 ($INSTALL_DIR) =="
if [ "$ROOT_DIR" != "$INSTALL_DIR" ] && [ -f "$ROOT_DIR/config/channels.example.conf" ]; then
  cp "$ROOT_DIR/config/channels.example.conf" "$INSTALL_DIR/config/channels.example.conf"
fi
if [ ! -f "$INSTALL_DIR/config/channels.conf" ]; then
  if [ -f "$ROOT_DIR/config/channels.conf" ]; then
    cp "$ROOT_DIR/config/channels.conf" "$INSTALL_DIR/config/channels.conf"
  elif [ -f "$INSTALL_DIR/config/channels.example.conf" ]; then
    cp "$INSTALL_DIR/config/channels.example.conf" "$INSTALL_DIR/config/channels.conf"
  fi
else
  echo "保留已有配置：$INSTALL_DIR/config/channels.conf"
fi

if [ -f "$ROOT_DIR/scripts/menu.sh" ]; then
  if [ "$ROOT_DIR" != "$INSTALL_DIR" ]; then
    cp "$ROOT_DIR/scripts/menu.sh" "$INSTALL_DIR/scripts/menu.sh"
  fi
  chmod 755 "$INSTALL_DIR/scripts/menu.sh"
  ln -s "$INSTALL_DIR/scripts/menu.sh" /usr/local/bin/hls-prism-menu
  ln -s "$BIN_PATH" /usr/local/bin/hls-prism
fi

echo "== 3/4 端口与公网地址配置 =="
ENV_FILE="$INSTALL_DIR/prism.env"
if [ -f "$ENV_FILE" ]; then
  echo "保留已有环境文件：$ENV_FILE"
  . "$ENV_FILE"
else
  IP_AUTO=""
  if command -v curl >/dev/null 2>&1; then
    IP_AUTO="$(curl -4 -s --max-time 4 https://ifconfig.me 2>/dev/null || true)"
  fi
  [ -z "$IP_AUTO" ] && IP_AUTO="$(hostname -I 2>/dev/null | awk '{print $1}' || echo 127.0.0.1)"
  if [ -t 0 ]; then
    printf "对外监听端口 [默认 8080]: "
    read -r RELAY_PORT || true
    printf "公网 IP 或域名 [默认 %s]: " "$IP_AUTO"
    read -r RELAY_HOST || true
    printf "内存微缓存上限 MB [默认 128]: "
    read -r CACHE_MB || true
  fi
  RELAY_PORT="${RELAY_PORT:-8080}"
  RELAY_HOST="${RELAY_HOST:-$IP_AUTO}"
  CACHE_MB="${CACHE_MB:-128}"
  MAX_CONNS_PER_TOKEN="${MAX_CONNS_PER_TOKEN:-8}"
  cat > "$ENV_FILE" <<EOF
RELAY_HOST=$RELAY_HOST
RELAY_PORT=$RELAY_PORT
LISTEN_ADDR=:$RELAY_PORT
ADMIN_ADDR=127.0.0.1:19090
CONFIG_DIR=$INSTALL_DIR/config
CACHE_MB=$CACHE_MB
MAX_CONNS_PER_TOKEN=$MAX_CONNS_PER_TOKEN
PLAYBACK_MODE=${PLAYBACK_MODE:-balanced}
TZ=Asia/Hong_Kong
EOF
  chmod 600 "$ENV_FILE"
fi

echo "== 4/4 注册并启动系统服务 ($INIT_SYS) =="
if [ "$INIT_SYS" = "systemd" ]; then
  cat > /etc/systemd/system/hls-prism.service <<EOF
[Unit]
Description=hls-prism lightweight on-demand HLS edge proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$ENV_FILE
ExecStart=$BIN_PATH serve
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now hls-prism.service
  systemctl restart hls-prism.service
  sleep 1
  systemctl is-active hls-prism.service
elif [ "$INIT_SYS" = "openwrt" ]; then
  cat > /etc/init.d/hls-prism <<EOF
#!/bin/sh /etc/rc.common
START=95
STOP=10
USE_PROCD=1

start_service() {
  [ -f "$ENV_FILE" ] && . "$ENV_FILE"
  procd_open_instance
  procd_set_param env PLAYBACK_MODE="\${PLAYBACK_MODE:-balanced}"
  procd_set_param command "$BIN_PATH" serve \
    --config-dir "\${CONFIG_DIR:-$INSTALL_DIR/config}" \
    --listen "\${LISTEN_ADDR:-:8080}" \
    --admin "\${ADMIN_ADDR:-127.0.0.1:19090}" \
    --public-host "\${RELAY_HOST:-127.0.0.1}" \
    --public-port "\${RELAY_PORT:-8080}" \
    --cache-mb "\${CACHE_MB:-64}" \
    --max-conns "\${MAX_CONNS_PER_TOKEN:-8}"
  procd_set_param respawn
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
EOF
  chmod 755 /etc/init.d/hls-prism
  /etc/init.d/hls-prism enable
  /etc/init.d/hls-prism restart
else
  echo "未识别到 systemd 或 OpenWrt procd，请手动运行：$BIN_PATH serve --config-dir $INSTALL_DIR/config"
fi

echo ""
echo "安装完成！"
echo "  频道配置：$INSTALL_DIR/config/channels.conf（改完 3 秒内自动热重载）"
echo "  管理菜单：bash $INSTALL_DIR/scripts/menu.sh  或直接输入  hls-prism-menu"
echo ""
CONFIG_DIR="$INSTALL_DIR/config" RELAY_HOST="${RELAY_HOST:-127.0.0.1}" RELAY_PORT="${RELAY_PORT:-8080}" \
  "$BIN_PATH" token list 2>/dev/null | head -20 || true
