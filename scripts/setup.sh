#!/bin/sh
# Read the wizard from the terminal, never the download pipe.
set -eu

stop() { printf '%s\n' "$*" >&2; exit 1; }
unused() {
  if [ -e "$1" ] || [ -L "$1" ]; then stop "已存在 $1，停止安装。"; fi
}

docker_ready() {
  if ! command -v docker >/dev/null; then
    if [ -f /etc/openwrt_release ]; then
      echo "未安装 Docker。请通过 OpenWrt 软件包管理器安装 Docker 和 Compose 插件并启动 dockerd。"
    else
      printf '\033[33m未安装 Docker。\033[0m\n请自行安装，或返回主菜单选 5 安装 Docker。\n'
    fi
    return 1
  fi
  if ! docker compose version >/dev/null 2>&1; then
    echo "已有 Docker，缺少 Compose 插件。请按原安装方式补装，确认 docker compose version 可用。"
    return 1
  fi
  if ! names=$(docker ps -a --format '{{.Names}}'); then
    if [ -f /etc/openwrt_release ]; then
      echo "无法连接 Docker，请检查 /etc/init.d/dockerd status 和 docker info。"
    else
      echo "无法连接 Docker，请检查 docker info。使用 systemd 时可运行 systemctl start docker 后重试。"
    fi
    return 1
  fi
}

install_docker() (
  if command -v docker >/dev/null; then
    echo "检测到已有 Docker，不重复安装。"
    docker_ready || exit 1
    echo "Docker 和 Compose 可用。"
    exit 0
  fi
  if [ -f /etc/openwrt_release ]; then docker_ready; exit 1; fi
  ID=
  if [ -r /etc/os-release ]; then . /etc/os-release; fi
  case "$ID" in
    ubuntu|debian) ;;
    *) echo "自动安装仅支持 Ubuntu / Debian，请按当前系统的说明自行安装。"; exit 1 ;;
  esac
  command -v curl >/dev/null || { echo "请先安装 curl 和 CA 证书。"; exit 1; }
  echo "将以 root 运行 Docker 官方脚本 https://get.docker.com，安装稳定版 Docker CE 和 Compose。"
  echo "适用于测试环境，会添加软件源、启动系统服务，可能调整防火墙规则。生产环境建议按 Docker 官方文档手动安装。"
  printf '继续安装 Docker？[y/N] '
  IFS= read -r consent || exit 1
  case "$consent" in y|Y) ;; *) echo "已取消安装。"; exit 0 ;; esac
  script=$(mktemp) || exit 1
  trap 'rm -f "$script"' EXIT
  curl -fsSL --proto '=https' --proto-redir '=https' https://get.docker.com -o "$script" ||
    { echo "下载 Docker 官方脚本失败，请检查网络。"; exit 1; }
  sh "$script" --channel stable </dev/null ||
    { echo "Docker 安装未完成，请检查上方错误。"; exit 1; }
  if [ -d /run/systemd/system ] && ! docker info >/dev/null 2>&1; then
    systemctl start docker || { echo "启动失败，请检查 systemctl status docker。"; exit 1; }
  fi
  docker_ready || exit 1
  echo "Docker 和 Compose 已就绪。请选择 2 安装 HLS-Prism。"
)

manage_project() {
  if [ "$1" = 4 ]; then
    dir=$docker_dir
    label=Docker
    install_choice=2
    if [ ! -d "$dir" ] && [ -f "$native/.env" ]; then dir=$native; fi
    if [ -e "$dir/prism.env" ]; then echo "检测到裸机配置，请先核对目录。"; return; fi
  else
    dir=$native
    label=裸机
    install_choice=1
    if [ -e "$native/.env" ]; then echo "旧 Docker 占用此路径，请选 4 管理。"; return; fi
  fi
  if [ ! -d "$dir" ]; then
    printf '\033[33m尚未安装 HLS-Prism（%s）。\033[0m\n请返回主菜单选 %s 安装。\n' "$label" "$install_choice"
  elif [ ! -f "$dir/scripts/menu.sh" ]; then
    echo "已有目录 $dir，但缺少 scripts/menu.sh。请先核对安装文件。"
  elif ! command -v bash >/dev/null; then
    echo "管理菜单需要 Bash，请先安装。"
  elif ! bash "$dir/scripts/menu.sh"; then
    echo "管理菜单运行失败，请检查上方提示。"
  fi
}

setup() {
  native=/root/hls-prism
  docker_dir=/root/hls-prism-docker
  [ "$(id -u)" = 0 ] || stop "请以 root 运行。"
  mode=${1:-}
  while [ -z "$mode" ]; do
    printf '\n━━━━ HLS-Prism ━━━━\n'
    for path in "$native" "$docker_dir"; do
      if [ -d "$path" ]; then printf '  已有目录 %s\n' "$path"; fi
    done
    printf '  1) 安装裸机\n  2) 安装 HLS-Prism（Docker Compose）\n  3) 管理裸机\n  4) 管理 Docker\n  5) 安装 Docker 引擎和 Compose 插件\n\n  \033[33m0) 退出\033[0m\n请选择 [1]: '
    IFS= read -r choice
    printf '\n'
    case "$choice" in
      1|'') mode=native; break ;;
      2) if docker_ready; then mode=docker; break; fi ;;
      3|4) manage_project "$choice" ;;
      5) install_docker || echo "未确认 Docker 就绪，请检查上方提示。" ;;
      0) exit 0 ;;
      *) echo "无效选项，请输入 0 到 5。" ;;
    esac
    printf '\n\033[33m按回车返回主菜单…\033[0m'
    IFS= read -r ignored || exit 0
    printf '\n'
  done
  case "$mode" in
    native)
      dir=$native
      default=8080
      peer=$docker_dir/.env
      for item in /usr/local/bin/hls-menu /usr/bin/hls-menu /usr/local/bin/hls-prism /etc/systemd/system/hls-prism.service /etc/init.d/hls-prism; do
        unused "$item"
      done ;;
    docker)
      if [ "$#" != 0 ]; then docker_ready || exit 1; fi
      dir=$docker_dir
      default=8081
      peer=$native/prism.env
      unused /usr/local/bin/hls-docker-menu
      unused /usr/bin/hls-docker-menu
      [ ! -e "$native/.env" ] || stop "检测到旧 Docker，请先管理或迁移原实例"
      export PRISM_CONTAINER=hls-prism-docker COMPOSE_PROJECT_NAME=hls-prism-docker ;;
    *) stop "请选择 native 或 docker" ;;
  esac
  if [ "$#" = 0 ]; then
    unused "$dir"
  else
    [ "$(pwd -P)" = "$dir" ] || stop "请进入 $dir"
    unused .env
    unused prism.env
    unused config/channels.conf
    unused config/tokens/main.txt
  fi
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
    if printf '%s\n' "$names" | grep -Eq '^hls-prism(-docker)?$'; then stop "已存在同名容器"; fi
  elif [ ! -d /run/systemd/system ] && [ ! -f /etc/openwrt_release ] && ! command -v procd >/dev/null; then
    stop "需要 systemd 或 OpenWrt procd"
  fi
  printf '播放器访问的 IPv4 或域名（不含协议和端口）: '
  IFS= read -r RELAY_HOST
  case "$RELAY_HOST" in ''|*[!a-zA-Z0-9.-]*|[.-]*|*..*|*[-.]) stop "地址格式错误" ;; esac
  printf '服务端口 [%s]: ' "$default"
  IFS= read -r RELAY_PORT
  RELAY_PORT=${RELAY_PORT:-$default}
  case "$RELAY_PORT" in *[!0-9]*|0*|??????*|19090) stop "端口无效或已保留" ;; esac
  [ "$RELAY_PORT" -le 65535 ] || stop "端口超出范围"
  if grep -qx "RELAY_PORT=$RELAY_PORT" "$peer" 2>/dev/null; then stop "另一实例已配置此端口"; fi
  if command -v ss >/dev/null && ss -tln | grep -Eq ":${RELAY_PORT}[[:space:]]"; then stop "端口已占用"; fi
  hex=$(printf '%04X' "$RELAY_PORT")
  if awk -v p=":$hex" '$4=="0A" && $2 ~ (p "$") {found=1} END{exit !found}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then stop "端口已占用"; fi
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
    printf '\nPRISM_CONTAINER=hls-prism-docker\nCOMPOSE_PROJECT_NAME=hls-prism-docker\n' >> .env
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
  echo "安装完成，输入 hls-docker-menu 管理。"
}

setup "$@" </dev/tty
