#!/bin/sh
# Read the wizard from the terminal, never the download pipe.
set -eu

stop() { printf '%s\n' "$*" >&2; exit 1; }
unused() {
  if [ -e "$1" ] || [ -L "$1" ]; then stop "已存在 $1，停止安装。"; fi
}

# Keep this file self-contained: the release installer runs before git or Bash exists.
is_router() { [ -r /etc/openwrt_release ] || [ -r /etc/openwrt_version ]; }

detect_compose() {
  if docker compose version >/dev/null 2>&1; then compose_kind=plugin
  elif docker-compose version >/dev/null 2>&1; then compose_kind=standalone
  else return 1
  fi
}
compose() {
  if [ "$compose_kind" = plugin ]; then docker compose "$@"; else docker-compose "$@"; fi
}

pause_menu() {
  printf '\n\033[33m按回车返回%s…\033[0m' "$1"
  IFS= read -r ignored || exit 1
  printf '\n'
}

router_manager() {
  if command -v apk >/dev/null && [ -f /etc/apk/world ]; then echo apk
  elif command -v opkg >/dev/null; then echo opkg
  elif command -v apk >/dev/null; then echo apk
  else echo unknown
  fi
}
image_supported() {
  case "$arch" in x86_64|amd64|aarch64|arm64|armv7*) return 0 ;; *) return 1 ;; esac
}
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
missing() { printf '  \033[31m✗\033[0m %s\n' "$*"; }

# Only fixed package names from this script are passed to the package manager.
need() {
  packages="${packages:+$packages }$1"
  missing "$2（$1）"
}
basic_tools() {
  packages=
  for tool in bash curl sha256sum readlink stty; do
    if command -v "$tool" >/dev/null; then ok "$tool"; continue; fi
    case "$tool" in
      bash|curl) need "$tool" "$tool" ;;
      *) need "coreutils-$tool" "$tool" ;;
    esac
  done
  if ! command -v git >/dev/null; then need git Git; fi
  if gitpath=$(git --exec-path 2>/dev/null) && [ -x "$gitpath/git-remote-https" ]; then
    ok 'Git HTTPS'
  else
    need git-http 'Git HTTPS'
  fi
  if [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/ssl/cert.pem ]; then
    ok 'CA 证书'
  else
    need ca-bundle 'CA 证书'
  fi
}
docker_tools() {
  packages=
  if command -v docker >/dev/null; then ok 'Docker CLI'; else need docker 'Docker CLI'; fi
  if [ -x /etc/init.d/dockerd ] || command -v dockerd >/dev/null || docker info >/dev/null 2>&1; then
    ok 'Docker 引擎'
  else
    need dockerd 'Docker 引擎'
  fi
  if detect_compose; then
    if [ "$compose_kind" = plugin ]; then ok 'docker compose'; else ok 'docker-compose'; fi
  else
    need docker-compose Compose
  fi
}

show_space() {
  printf '  %s  %s\n' "$1" "$2"
  free_kb=$(df -Pk "$2" 2>/dev/null | awk 'NR==2{print $4}')
  case "$free_kb" in
    ''|*[!0-9]*) warn "无法读取剩余空间"; return 1 ;;
    0) missing "没有可用空间"; return 1 ;;
  esac
  printf '  可用空间 %s MiB\n' "$((free_kb / 1024))"
  if [ "$free_kb" -lt 65536 ]; then warn "剩余空间低于 64 MiB，请检查容量"; fi
}
storage_report() {
  project_path=$docker_dir
  if [ ! -d "$docker_dir" ] && [ -f "$native/.env" ]; then project_path=$native; fi
  echo "  项目目录 $project_path"
  project_fs=$project_path
  if [ ! -d "$project_fs" ]; then project_fs=/root; fi
  show_space '项目所在目录' "$project_fs" || return 1
  if data_root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) && [ -n "$data_root" ]; then
    show_space 'Docker 数据目录' "$data_root" || return 1
  else
    warn '无法读取 Docker 数据目录，请检查服务。'
    return 1
  fi
}
router_report() (
  echo "  系统 $os_name  ·  $arch  ·  $(router_manager)"
  awk '/^MemAvailable:/{printf "  可用内存 %d MiB\n",$2/1024}' /proc/meminfo
  ready=yes
  basic_tools
  if [ -n "$packages" ]; then ready=no; fi
  docker_tools
  if [ -n "$packages" ]; then ready=no; fi
  if docker info >/dev/null 2>&1; then ok 'Docker 服务可用'; else warn 'Docker 服务不可用'; ready=no; fi
  if image_supported; then ok '支持当前镜像架构'; else missing "没有适用于 $arch 的项目镜像"; ready=no; fi
  storage_report || ready=no
  if [ "$ready" = yes ]; then ok '本机 Docker 基本条件已具备'; else warn '请先处理缺项'; fi
)

router_install() (
  manager=$(router_manager)
  case "$manager" in apk|opkg) ;; *) echo '未找到 opkg 或 apk，请通过固件的软件管理器安装。'; exit 1 ;; esac
  if [ "$1" = docker ]; then
    image_supported || { missing "本项目未发布 $arch 镜像"; exit 1; }
    docker_tools
  else
    basic_tools
  fi
  [ -n "$packages" ] || { ok '依赖已齐全，无需重复安装。'; exit 0; }
  show_space '系统目录' /root || exit 1
  printf '将更新 %s 索引并安装缺失项及其依赖：%s\n' "$manager" "$packages"
  if [ "$1" = docker ]; then warn '软件包可能启动服务、创建网络或调整防火墙。'; fi
  printf '继续？[y/N] '
  IFS= read -r answer || exit 1
  case "$answer" in y|Y) ;; *) echo '已取消安装。'; exit 0 ;; esac
  "$manager" update || { missing '更新索引失败，请检查网络和固件软件源。'; exit 1; }
  group=$1
  set -- $packages
  if [ "$manager" = apk ]; then
    apk add --simulate "$@" || { missing '软件包或依赖不可用，已停止。'; exit 1; }
    apk add "$@" || exit 1
  else
    opkg --noaction install "$@" || { missing '软件包或内核依赖不可用，已停止。'; exit 1; }
    opkg install "$@" || exit 1
  fi
  hash -r
  if [ "$group" = docker ]; then docker_tools; else basic_tools; fi
  [ -z "$packages" ] || { warn "仍缺少 $packages，请检查固件软件源。"; exit 1; }
  ok '依赖安装完成。'
  if [ "$group" = docker ] && ! docker info >/dev/null 2>&1; then warn '请选 4 启动 Docker。'; fi
)

router_start() (
  if docker info >/dev/null 2>&1; then ok 'Docker 已运行，无需重启。'; exit 0; fi
  [ -x /etc/init.d/dockerd ] || { missing '缺少 dockerd 服务，请先选 3。'; exit 1; }
  printf '启动 Docker 可能改变网络和防火墙，继续？[y/N] '
  IFS= read -r answer || exit 1
  case "$answer" in y|Y) ;; *) echo '已取消启动。'; exit 0 ;; esac
  /etc/init.d/dockerd start || exit 1
  count=0
  until docker info >/dev/null 2>&1; do
    count=$((count+1))
    [ "$count" -lt 15 ] || { missing 'Docker 尚未就绪，请检查 logread。'; exit 1; }
    sleep 1
  done
  ok 'Docker 已启动。'
)
# Use the live network ID for old installations and driver_opts for named bridges.
bridge_table() (
  ids=$(docker network ls -q --no-trunc) || exit 1
  for id in $ids; do
    row=$(docker network inspect -f '{{.Driver}} {{.Name}} {{with .Options}}{{with index . "com.docker.network.bridge.name"}}{{.}}{{end}}{{end}}' "$id") || exit 1
    IFS=' ' read -r driver net dev <<EOF
$row
EOF
    [ "$driver" = bridge ] || continue
    if [ -z "$dev" ]; then
      if [ "$net" = bridge ]; then dev=docker0; else dev=br-$(printf '%.12s' "$id"); fi
    fi
    printf '%s %s %s\n' "$id" "$net" "$dev"
  done
)

check_new_bridge() {
  [ ! -e /sys/class/net/br-hls-prism ] || stop "网桥 br-hls-prism 已存在，请核对原实例。不会接管现有设备。"
  bridges=$(bridge_table) || stop "无法检查 Docker 网桥，已停止安装。"
  if printf '%s\n' "$bridges" | awk '$2=="hls-prism-docker_default" || $3=="br-hls-prism" {found=1} END{exit !found}'; then
    stop "项目网络或固定网桥已被占用。请先核对原实例及残留网络。"
  fi
  if is_router && uci -q show network 2>/dev/null | grep -Fq "'br-hls-prism'"; then
    stop 'OpenWrt 系统网络已引用 br-hls-prism，请先核对设备归属。'
  fi
  if is_router && uci -q show firewall 2>/dev/null | grep -Eq "\\.device=.*'br-hls-prism'"; then
    warn '防火墙已有 br-hls-prism 记录。重用名称可能立即继承访问权限，请先核对涵盖设备和通信规则。'
    printf '确认沿用该设备名称？[y/N] '
    IFS= read -r answer || exit 1
    case "$answer" in y|Y) ;; *) stop '已取消安装。' ;; esac
  fi
}

# Summarize configuration only. Matching names do not establish rule ownership.
firewall_summary() {
  uci -q show firewall | awk '
    { split($1,k,"[.]"); s=k[2]; f=k[3]; sub(/=.*/,"",f); sub(/=.*/,"",s)
      sub(/^[^=]*=/,""); gsub(/\047/,""); gsub(/[[:cntrl:]]/,"")
      if (f=="") type[s]=$0
      if (f=="name") name[s]=$0
      if (f=="device") dev[s]=$0
      if (f=="src") src[s]=$0
      if (f=="dest") dst[s]=$0
      if (f=="dest_port") port[s]=$0
      if (f=="target") target[s]=$0
      if (f=="enabled") enabled[s]=$0 }
    END { for (s in type) {
      if (type[s]=="zone") {
        print "zone",name[s]
        n=split(dev[s],a," "); for(i=1;i<=n;i++) print "device",name[s],a[i]
      }
      if(type[s]=="forwarding" && src[s]=="docker" && dst[s]=="wan" && enabled[s] !~ /^(0|false|off|no)$/) print "forward"
      if(type[s]=="rule" && tolower(name[s]) ~ /hls[-_ ]*prism/) {
        state=(enabled[s] ~ /^(0|false|off|no)$/ ? "停用" : "启用")
        print "rule",name[s],state,src[s],"→",(dst[s] ? dst[s] : "本设备"),"目标端口",(port[s] ? port[s] : "未指定"),target[s]
      }
    }}'
}

stale_bridges() (
  [ -d /sys/class/net ] || { warn '无法读取系统网卡，跳过失效检测。'; exit 0; }
  refs=$(uci -q show network 2>/dev/null) || { warn '无法核对系统网络配置，跳过失效检测。'; exit 0; }
  candidates=$(printf '%s\n' "$fw" | awk '$1=="device" && ($3=="br-hls-prism" || (length($3)==15 && $3~/^br-[0-9a-f]+$/)){print $2,$3}')
  count=0
  while read -r zone dev; do
    [ -n "$dev" ] || continue
    [ ! -e "/sys/class/net/$dev" ] || continue
    if printf '%s\n' "$bridges" | awk -v d="$dev" '$3==d {ok=1} END{exit !ok}'; then continue; fi
    if printf '%s\n' "$refs" | grep -Fq "$dev"; then continue; fi
    warn "疑似失效：$dev（区域 $zone）。请核对用途，未删除。"
    count=$((count+1))
  done <<EOF
$candidates
EOF
  if [ "$count" = 0 ]; then echo '未发现疑似失效的 Docker 网桥记录。'; fi
)

luci_help() {
  echo 'LuCI：网络 → 防火墙 → docker 区域 → 编辑 → 高级设置 → 涵盖设备'
  echo '仅在确认区域权限合适后勾选实际网桥，保存并应用。不要勾选所有网桥。'
  echo '容器访问上游：检查 docker → wan 转发及 DNS。下游 502 无需新增 WAN 入站规则。'
  echo '播放器访问：网络 → 防火墙 → 通信规则（Traffic Rules）→ 检查已有规则或添加'
  echo '登录 LuCI 后也可在同一管理地址打开 /cgi-bin/luci/admin/network/firewall/rules'
  echo '仅在访问被拦截时添加。名称 HLS-Prism，协议 TCP，源区域选受信 LAN 或 VPN，限制源 IP。'
  echo '转发到容器时，目标区域 docker，目标 IP 填当前容器 IP，DNAT 后目标端口 8080，动作接受。'
  echo '若流量实际终止在路由器，目标选本设备，端口填宿主机发布端口。按实际路径二选一。'
  echo '保存并应用，回到通信规则页核对启用状态。不要开放管理端口 19090 或对整个 WAN 放行。'
}

router_network() (
  echo '━━━━ Docker 网桥与防火墙（只读）━━━━'
  if bridges=$(bridge_table 2>/dev/null); then live=yes
  else live=no; warn '无法完整读取 Docker 网络，不判定失效。'; fi
  fw=$(firewall_summary 2>/dev/null) || fw=
  if [ -z "$fw" ]; then warn '无法读取防火墙区域，跳过 UCI 检查。'
  else
    if printf '%s\n' "$fw" | grep -qx forward; then ok 'UCI 已配置 docker → wan 转发'
    else warn '未见显式 docker → wan 转发，其他规则仍可能放行。'; fi
    printf '%s\n' "$fw" | awk '/^rule / {sub(/^rule /,""); print "  可能相关的通信规则（仅按名称）：" $0}'
  fi
  if [ "$live" = yes ]; then
    found=no
    for instance in hls-prism-docker hls-prism; do
      rows=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{println .NetworkID .IPAddress}}{{end}}' "$instance" 2>/dev/null) || continue
      ports=$(docker port "$instance" 8080/tcp 2>/dev/null) || ports=
      printf '  %s  发布地址 %s → 容器 8080/tcp\n' "$instance" "${ports:-未知}"
      while read -r id ip; do
        [ -n "$id" ] || continue
        dev=$(printf '%s\n' "$bridges" | awk -v id="$id" '$1==id {print $3}')
        [ -n "$dev" ] || continue
        found=yes
        printf '  当前网桥 %s  容器 IP %s\n' "$dev" "${ip:-未知}"
        if [ -n "$fw" ]; then
          zones=$(printf '%s\n' "$fw" | awk -v d="$dev" '$1=="device" && $3==d {print $2}')
          if [ -n "$zones" ]; then echo "  涵盖设备所在区域：$zones"
          else warn "未见明确涵盖 $dev 的设备记录，请核对逻辑接口、通配符和实际转发。"; fi
        fi
      done <<EOF
$rows
EOF
    done
    if [ "$found" = no ]; then warn '未识别到运行中的项目网桥。全新安装默认 br-hls-prism。'; fi
    if [ -n "$fw" ]; then stale_bridges; fi
  fi
  if [ "${1:-}" = cleanup ]; then
    echo '卸载不修改防火墙。若不再使用，请手动复核上述设备及专用通信规则，仅移除自己确认不再使用的条目。'
    echo '网络 → 防火墙 → docker 区域 → 编辑 → 高级设置 → 涵盖设备'
    echo '网络 → 防火墙 → 通信规则 → 核对来源、目标和端口。保留共享规则和其他容器。'
  else
    luci_help
  fi
)

router_menu() {
  while :; do
    printf '\n━━━━ OpenWrt 环境管理 ━━━━\n  1) 检测系统及运行环境\n  2) 安装缺失的基础依赖\n  3) 安装 Docker 和 Compose\n  4) 启动 Docker 服务\n  5) 检查 Docker 存储目录\n  6) 网桥检测与防火墙指引（只读）\n\n  \033[33m0) 返回主菜单\033[0m\n请选择 [0-6]: '
    IFS= read -r action || exit 0
    printf '\n'
    case "$action" in
      1) router_report || warn '检测未完成。' ;;
      2) router_install basic || warn '基础依赖未就绪。' ;;
      3) router_install docker || warn 'Docker 依赖未就绪。' ;;
      4) router_start || warn '请检查 Docker 服务。' ;;
      5) storage_report || warn '存储信息不完整。' ;;
      6) router_network || warn '网络检查未完成。' ;;
      0|'') return 0 ;;
      *) warn '无效选项。' ;;
    esac
    pause_menu '环境菜单'
  done
}

docker_ready() {
  if ! command -v docker >/dev/null; then
    if is_router; then
      echo "未安装 Docker。请返回主菜单选 6，进入 OpenWrt 环境管理。"
    else
      printf '\033[33m未安装 Docker。\033[0m\n请自行安装，或返回主菜单选 5 安装 Docker。\n'
    fi
    return 1
  fi
  if ! detect_compose; then
    echo "已有 Docker，缺少 Compose。请补装 docker compose 或 docker-compose。"
    if is_router; then echo "请返回主菜单选 6 → 3。"; fi
    return 1
  fi
  if ! names=$(docker ps -a --format '{{.Names}}'); then
    if is_router; then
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
  if is_router; then docker_ready; exit 1; fi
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
  arch=$(uname -m 2>/dev/null || echo unknown)
  os_name=Linux
  if is_router; then
    os_name=$(sed -n "s/^DISTRIB_DESCRIPTION=//p" /etc/openwrt_release 2>/dev/null | tr -d "'\"" || true)
    os_name=${os_name:-OpenWrt}
  elif [ -r /etc/os-release ]; then
    os_name=$(. /etc/os-release; echo "${PRETTY_NAME:-Linux}")
  fi
  case ${1:-} in
    --network-check|--cleanup-guide)
      is_router || stop '此选项仅适用于 OpenWrt。'
      if [ "$1" = --cleanup-guide ]; then router_network cleanup; else router_network; fi
      return ;;
  esac
  mode=${1:-}
  while [ -z "$mode" ]; do
    printf '\n━━━━ HLS-Prism v2.6.0 ━━━━\n  %s · %s\n' "$os_name" "$arch"
    for path in "$native" "$docker_dir"; do
      if [ -d "$path" ]; then printf '  已有目录 %s\n' "$path"; fi
    done
    printf '  1) 安装裸机\n  2) 安装 HLS-Prism（Docker Compose）\n  3) 管理裸机\n  4) 管理 Docker\n  5) 安装 Docker（Ubuntu / Debian）\n  6) OpenWrt 环境检测与安装\n\n  \033[33m0) 退出\033[0m\n请选择 [1]: '
    IFS= read -r choice
    printf '\n'
    case "$choice" in
      1|'') mode=native ;;
      2) if docker_ready; then mode=docker; fi ;;
      3|4) manage_project "$choice" ;;
      5) if is_router; then warn 'OpenWrt 请选 6 管理 Docker。'
         else install_docker || warn '未确认 Docker 就绪，请检查上方提示。'; fi ;;
      6) if is_router; then router_menu; continue; else warn '此选项仅适用于 OpenWrt 系统。'; fi ;;
      0) exit 0 ;;
      *) echo "无效选项，请输入 0 到 6。" ;;
    esac
    if [ -n "$mode" ]; then
      # Preserve errexit inside deployment while allowing the wizard to recover.
      set +e
      (set -e; deploy)
      result=$?
      set -e
      [ "$result" != 0 ] || return 0
      mode=
      warn '安装未完成，请核对上方提示。'
    fi
    pause_menu '主菜单'
  done
  deploy "$@"
}

deploy() {
  if is_router; then
    basic_tools
    [ -z "$packages" ] || stop "请选 6 → 2 补齐依赖：$packages"
    if [ "$mode" = docker ]; then
      image_supported || stop "本项目不支持 $arch Docker 镜像"
      storage_report || stop "请选 6 → 5 核对存储"
    fi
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
  if [ "$#" = 0 ] && ! is_router && command -v apt-get >/dev/null; then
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
    check_new_bridge
    export COMPOSE_FILE=docker-compose.yml:docker-compose.bridge.yml
  elif [ ! -d /run/systemd/system ] && ! is_router && ! command -v procd >/dev/null; then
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
  if is_router; then CACHE_MB=32; fi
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
  [ -f docker-compose.bridge.yml ] || stop "缺少固定网桥配置，请使用 v2.5.4 或更新版本的项目。"
  compose pull
  (
    umask 077
    set -C
    sed -e "s/^RELAY_HOST=.*/RELAY_HOST=$RELAY_HOST/" \
        -e "s/^RELAY_PORT=.*/RELAY_PORT=$RELAY_PORT/" \
        -e "s/^CACHE_MB=.*/CACHE_MB=$CACHE_MB/" .env.example > .env
    printf '\nPRISM_CONTAINER=hls-prism-docker\nCOMPOSE_PROJECT_NAME=hls-prism-docker\nCOMPOSE_FILE=docker-compose.yml:docker-compose.bridge.yml\n' >> .env
    cat config/channels.example.conf > config/channels.conf
  )
  compose up -d --no-build
  attempt=0
  until compose exec -T hls-prism hls-prism stats --json 2>/dev/null | grep -q '"channels"'; do
    attempt=$((attempt+1))
    [ "$attempt" -lt 15 ] || stop "启动检查失败，请在项目目录查看 docker compose logs"
    sleep 1
  done
  PRISM_BACKEND=docker bash scripts/menu.sh --install-command
  echo "安装完成，输入 hls-docker-menu 管理。"
  if is_router; then router_network || warn "稍后可在 6 → 6 复查。"; fi
}

case ${1:-} in
  --network-check|--cleanup-guide) setup "$@" ;;
  *) setup "$@" </dev/tty ;;
esac
