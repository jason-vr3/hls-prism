#!/bin/sh
# Read the wizard from the terminal, never the download pipe.
set -eu

stop() { printf '%s\n' "$*" >&2; exit 1; }
unused() {
  if [ -e "$1" ] || [ -L "$1" ]; then stop "已存在 $1，停止安装。"; fi
}

available() {
  LC_ALL=C apt-cache policy "$1" | awk '/Candidate:/ && $2 != "(none)" {ok=1} END {exit !ok}'
}

prepare_docker() {
  engine=0
  if ! command -v docker >/dev/null; then
    echo "未找到 Docker 命令。"
    engine=1
  elif ! docker compose version >/dev/null 2>&1; then
    echo "缺少 docker compose 插件。"
  else
    return
  fi
  if [ -f /etc/openwrt_release ]; then
    stop "请通过 OpenWrt 软件包管理器安装 Docker 和 Compose 插件，启动 dockerd 后重试。也可选 1 安装裸机。"
  fi
  for tool in apt-get apt-cache dpkg-query; do
    command -v "$tool" >/dev/null || stop "请安装 Docker 和 Compose 插件后重试，或选 1 安装裸机。"
  done
  if [ "$engine" = 1 ]; then
    printf '使用现有 apt 源安装并启动 Docker 和 Compose？Docker 会创建网络，可能调整防火墙规则。[y/N] '
  else
    printf '使用现有 apt 源补装 Compose 插件？[y/N] '
  fi
  IFS= read -r consent
  case "$consent" in y|Y) ;; *) stop "已取消，未安装 Docker 依赖。" ;; esac
  apt-get update || stop "apt 更新失败，请检查软件源和网络。"
  set --
  if [ "$engine" = 1 ]; then
    available docker.io || stop "当前软件源没有 docker.io，请先安装 Docker 和 Compose 插件。"
    set -- docker.io
  fi
  if [ "$engine" = 0 ] && dpkg-query -W -f='${Status}' docker-ce-cli 2>/dev/null | grep -q 'install ok installed'; then
    available docker-compose-plugin || stop "请从 Docker 原软件源补装 docker-compose-plugin。"
    set -- docker-compose-plugin
  elif [ "$engine" = 0 ] && ! dpkg-query -W -f='${Status}' docker.io 2>/dev/null | grep -q 'install ok installed'; then
    stop "无法确认 Docker 安装来源，请按原安装方式补装 Compose 插件。"
  elif available docker-compose-v2; then
    set -- "$@" docker-compose-v2
  elif LC_ALL=C apt-cache policy docker-compose | grep -Eq 'Candidate: +([0-9]+:)?[2-9][0-9]*\.'; then
    set -- "$@" docker-compose
  else
    stop "当前软件源没有可用的 Compose v2，请安装 Docker 和 Compose 插件后重试。"
  fi
  apt-get install -y --no-remove "$@" || stop "安装 Docker 依赖失败，请检查 apt 提示。"
  if [ "$engine" = 1 ] && [ -d /run/systemd/system ]; then
    systemctl start docker || stop "启动 Docker 失败，请检查 systemctl status docker。"
  fi
  command -v docker >/dev/null || stop "安装后仍找不到 docker，请检查 PATH。"
  docker compose version >/dev/null 2>&1 || stop "安装后 docker compose 仍不可用，请检查插件版本。"
}

setup() {
  native=/root/hls-prism
  docker_dir=/root/hls-prism-docker
  [ "$(id -u)" = 0 ] || stop "请以 root 运行。"
  mode=${1:-}
  if [ -z "$mode" ]; then
    echo 'HLS-Prism'
    for path in "$native" "$docker_dir"; do
      if [ -d "$path" ]; then printf '  已有目录 %s\n' "$path"; fi
    done
    printf '  1) 安装裸机\n  2) 安装 Docker Compose\n  3) 管理裸机\n  4) 管理 Docker\n\n  \033[33m0) 退出\033[0m\n请选择 [1]: '
    IFS= read -r choice
    case "$choice" in
      1|'') mode=native ;;
      2) mode=docker ;;
      3|4)
        dir=$native
        if [ "$choice" = 4 ]; then
          dir=$docker_dir
          if [ ! -d "$dir" ] && [ -f "$native/.env" ]; then dir=$native; fi
          [ ! -e "$dir/prism.env" ] || stop "检测到裸机配置，停止操作"
        else
          [ ! -e "$native/.env" ] || stop "旧 Docker 占用此路径，请选择 4"
        fi
        [ -f "$dir/scripts/menu.sh" ] || stop "未找到 $dir/scripts/menu.sh"
        exec bash "$dir/scripts/menu.sh" ;;
      0) exit 0 ;;
      *) stop "无效选项" ;;
    esac
  fi
  case "$mode" in
    native)
      dir=$native
      default=8080
      peer=$docker_dir/.env
      for item in /usr/local/bin/hls-menu /usr/bin/hls-menu /usr/local/bin/hls-prism /etc/systemd/system/hls-prism.service /etc/init.d/hls-prism; do
        unused "$item"
      done ;;
    docker)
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
    prepare_docker
    if ! names=$(docker ps -a --format '{{.Names}}'); then
      if [ -f /etc/openwrt_release ]; then
        stop "无法连接 Docker，请检查 /etc/init.d/dockerd status 和 docker info。"
      fi
      stop "无法连接 Docker，请检查 docker info。使用 systemd 时可运行 systemctl start docker 后重试。"
    fi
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
