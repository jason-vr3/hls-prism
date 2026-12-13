#!/bin/bash
# hls-prism 统一管理菜单（支持 Docker / Ubuntu-Debian 裸机 / OpenWrt 原生）
# 用法：bash scripts/menu.sh  或  hls-prism-menu
# 可用 PRISM_BACKEND=docker|baremetal 强制指定后端。
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd || echo "$SCRIPT_DIR")"
CONTAINER="${PRISM_CONTAINER:-hls-prism}"

# --- 后端自动检测 ---
BACKEND="${PRISM_BACKEND:-}"
DOCKER_DIR=""
if [ -z "$BACKEND" ]; then
  if [ -f "$SCRIPT_DIR/docker-compose.yml" ]; then
    BACKEND=docker; DOCKER_DIR="$SCRIPT_DIR"
  elif [ -f "$ROOT_DIR/docker-compose.yml" ] && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
    BACKEND=docker; DOCKER_DIR="$ROOT_DIR"
  elif [ -f /opt/hls-prism/prism.env ]; then
    BACKEND=baremetal
  elif [ -f "$ROOT_DIR/docker-compose.yml" ]; then
    BACKEND=docker; DOCKER_DIR="$ROOT_DIR"
  else
    BACKEND=baremetal
  fi
fi

if [ "$BACKEND" = docker ]; then
  if [ -z "$DOCKER_DIR" ]; then
    if [ -f "$SCRIPT_DIR/docker-compose.yml" ]; then DOCKER_DIR="$SCRIPT_DIR"
    elif [ -f "$ROOT_DIR/docker-compose.yml" ]; then DOCKER_DIR="$ROOT_DIR"
    else DOCKER_DIR="$SCRIPT_DIR"; fi
  fi
  [ -f "$DOCKER_DIR/.env" ] && set -a && . "$DOCKER_DIR/.env" && set +a
  CONFIG_DIR="$DOCKER_DIR/config"
  ENV_FILE="$DOCKER_DIR/.env"
  RELAY_HOST="${RELAY_HOST:-127.0.0.1}"
  RELAY_PORT="${RELAY_PORT:-8080}"
  CACHE_MB="${CACHE_MB:-128}"
  ADMIN_ADDR="${ADMIN_ADDR:-127.0.0.1:19090}"
else
  INSTALL_DIR="${INSTALL_DIR:-/opt/hls-prism}"
  ENV_FILE="$INSTALL_DIR/prism.env"
  [ -f "$ENV_FILE" ] && . "$ENV_FILE"
  CONFIG_DIR="${CONFIG_DIR:-$INSTALL_DIR/config}"
  RELAY_HOST="${RELAY_HOST:-127.0.0.1}"
  RELAY_PORT="${RELAY_PORT:-8080}"
  CACHE_MB="${CACHE_MB:-128}"
  ADMIN_ADDR="${ADMIN_ADDR:-127.0.0.1:19090}"
fi

CHANNELS_CONF="$CONFIG_DIR/channels.conf"
TOKEN_DIR="$CONFIG_DIR/tokens"

HAS_TOP=0; top -bn1 </dev/null >/dev/null 2>&1 && HAS_TOP=1
HAS_FREE=0; free -m 2>/dev/null | grep -q "^Mem:" && HAS_FREE=1

# 颜色
C_RESET="\033[0m"
C_RED="\033[31m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_CYAN="\033[36m"
C_BOLD="\033[1m"

ok()   { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
fail() { echo -e "${C_RED}[FAIL]${C_RESET} $*"; }
info() { echo -e "${C_CYAN}$*${C_RESET}"; }
warn() { echo -e "${C_YELLOW}$*${C_RESET}"; }
pause() { echo ""; read -rp "按回车返回菜单..." _; }

# --- 后端原语 ---
prism_cli() {
  if [ "$BACKEND" = docker ]; then
    docker exec -e RELAY_HOST="$RELAY_HOST" -e RELAY_PORT="$RELAY_PORT" "$CONTAINER" hls-prism "$@"
  else
    CONFIG_DIR="$CONFIG_DIR" RELAY_HOST="$RELAY_HOST" RELAY_PORT="$RELAY_PORT" ADMIN_ADDR="$ADMIN_ADDR" hls-prism "$@"
  fi
}

svc_running() {
  if [ "$BACKEND" = docker ]; then
    [ -n "$(docker ps -q -f "name=^/${CONTAINER}$" 2>/dev/null)" ]
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl is-active hls-prism.service >/dev/null 2>&1
  else
    pgrep -x hls-prism >/dev/null 2>&1
  fi
}

svc_restart() {
  if [ "$BACKEND" = docker ]; then
    docker restart "$CONTAINER"
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl restart hls-prism.service
  elif [ -x /etc/init.d/hls-prism ]; then
    /etc/init.d/hls-prism restart
  else
    fail "未识别到服务管理器，请手动重启 hls-prism"
  fi
}

compose_up() {
  if docker compose version >/dev/null 2>&1; then
    (cd "$DOCKER_DIR" && RELAY_PORT="$RELAY_PORT" CACHE_MB="$CACHE_MB" docker compose up -d)
  elif command -v docker-compose >/dev/null 2>&1; then
    (cd "$DOCKER_DIR" && RELAY_PORT="$RELAY_PORT" CACHE_MB="$CACHE_MB" docker-compose up -d)
  else
    fail "找不到 docker compose"
    return 1
  fi
}

main_token() {
  tr -d ' \n\r' < "$TOKEN_DIR/main.txt" 2>/dev/null || true
}

host_port_str() {
  if [ "$RELAY_PORT" = "80" ]; then echo "$RELAY_HOST"; else echo "${RELAY_HOST}:${RELAY_PORT}"; fi
}

# 读取网卡字节数（兼容超长字节数冒号无空格情况，精确匹配网卡名不误伤 veth/VLAN）
read_iface_bytes() {
  local iface="$1"
  awk -v target="$iface" '
    index($0, ":") > 0 {
      split($0, a, ":")
      gsub(/^[ \t]+|[ \t]+$/, "", a[1])
      if (a[1] == target) {
        split(a[2], b, /[ \t]+/)
        # split on leading spaces makes b[1]="" when a[2] starts with space
        if (b[1] == "") { print b[2], b[10] } else { print b[1], b[9] }
        exit
      }
    }
  ' /proc/net/dev 2>/dev/null
}

# 展开 channels.conf 为输出流列表：outID|name|profile|group|url
list_endpoints() {
  [ -f "$CHANNELS_CONF" ] || return 0
  awk -F'|' '
    !/^[ \t]*#/ && NF >= 3 {
      for (i=1; i<=NF; i++) { gsub(/^[ \t]+|[ \t]+$/, "", $i) }
      id=$1; name=$2
      if (NF >= 5) { grp=$3; url=$4; prof=$5 }
      else if (NF == 4) { grp=$3; url=$4; prof="720p,1080p" }
      else { grp="Live"; url=$3; prof="720p,1080p" }
      if (id == "" || url == "") next
      n = split(prof, ps, ",")
      for (i=1; i<=n; i++) {
        p = tolower(ps[i]); gsub(/[ \t]/, "", p)
        if (p == "720p") print id "|" name "|720p|" grp "|" url
        else if (p == "480p") print id "-sd|" name "|480p|" grp "|" url
        else if (p == "1080p") print id "-fhd|" name "|1080p|" grp "|" url
        else if (p == "auto") print id "-auto|" name "|auto|" grp "|" url
      }
    }
  ' "$CHANNELS_CONF"
}

menu_header() {
  clear
  echo -e "${C_BOLD}${C_CYAN}┌──────────────────────────────────────────┐${C_RESET}"
  printf "${C_BOLD}${C_CYAN}│ %-40s │${C_RESET}\n" "$1"
  echo -e "${C_BOLD}${C_CYAN}└──────────────────────────────────────────┘${C_RESET}"
  echo ""
}

# ---------- 1. 状态与监控 ----------
show_status() {
  clear
  echo -e "${C_BOLD}====== 状态总览 ($BACKEND) ======${C_RESET}"
  echo ""
  printf "服务状态: "
  if svc_running; then ok "运行中"; else fail "未运行"; fi
  echo ""
  prism_cli stats 2>/dev/null || warn "无法读取实时统计（服务未运行？）"
  echo ""
  echo "--- 系统资源 ---"
  uptime
  if [ "$HAS_FREE" = 1 ]; then
    free -m | head -2
  else
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t) printf "内存: %d/%dMB (可用 %dMB)\n", (t-a)/1024, t/1024, a/1024}' /proc/meminfo 2>/dev/null || true
  fi
  df -h / | tail -1
  pause
}

show_bandwidth() {
  clear
  echo -e "${C_BOLD}====== 实时网卡带宽 ======${C_RESET}"
  echo "按 Ctrl+C 返回菜单，不会退出整个程序"
  echo ""
  local IFACE
  IFACE="$(ip route 2>/dev/null | awk '/default/{print $5; exit}')"
  [ -z "$IFACE" ] && IFACE="eth0"
  [ -f /proc/net/dev ] || { fail "找不到 /proc/net/dev"; pause; return; }
  echo "网卡: $IFACE"
  echo ""
  printf "%-10s %-14s %-14s %-12s\n" "时间" "接收" "发送" "合计"
  trap 'echo ""; echo "已停止，返回菜单..."; trap - INT; return 0' INT
  while true; do
    read -r rx1 tx1 < <(read_iface_bytes "$IFACE")
    sleep 1
    read -r rx2 tx2 < <(read_iface_bytes "$IFACE")
    [ -z "${rx1:-}" ] && rx1=0; [ -z "${tx1:-}" ] && tx1=0
    [ -z "${rx2:-}" ] && rx2=0; [ -z "${tx2:-}" ] && tx2=0
    rx_mbps=$(awk -v a="$rx2" -v b="$rx1" 'BEGIN{v=(a-b)*8/1000000; printf "%.2f", (v<0?0:v)}')
    tx_mbps=$(awk -v a="$tx2" -v b="$tx1" 'BEGIN{v=(a-b)*8/1000000; printf "%.2f", (v<0?0:v)}')
    tot_mbps=$(awk -v a="$rx_mbps" -v b="$tx_mbps" 'BEGIN{printf "%.2f", a+b}')
    printf "\r%-10s %-14s %-14s %-12s" "$(date +%H:%M:%S)" "${rx_mbps} Mbps" "${tx_mbps} Mbps" "${tot_mbps} Mbps"
  done
  trap - INT
  pause
}

show_logs() {
  clear
  echo -e "${C_BOLD}====== 最近服务日志 (30 行) ======${C_RESET}"
  if [ "$BACKEND" = docker ]; then
    docker logs --tail 30 "$CONTAINER" 2>&1 || fail "无日志"
  elif command -v journalctl >/dev/null 2>&1; then
    journalctl -u hls-prism.service -n 30 --no-pager 2>&1 || fail "无日志"
  else
    logread 2>/dev/null | grep -i hls-prism | tail -30 || warn "请查看系统日志"
  fi
  pause
}

# ---------- 2. 频道管理 ----------
show_channels() {
  clear
  echo -e "${C_BOLD}====== 当前频道列表 ($CHANNELS_CONF) ======${C_RESET}"
  echo ""
  if [ ! -f "$CHANNELS_CONF" ]; then
    warn "未找到 $CHANNELS_CONF"
    pause; return
  fi
  printf "%-14s %-16s %-8s %-12s\n" "输出ID" "名称" "清晰度" "分组"
  echo "--------------------------------------------------------"
  list_endpoints | while IFS='|' read -r outid name prof grp _url; do
    printf "%-14s %-16s %-8s %-12s\n" "$outid" "$name" "$prof" "$grp"
  done
  pause
}

test_upstream() {
  clear
  echo -e "${C_BOLD}====== 测试上游源站连通性 ======${C_RESET}"
  echo ""
  [ -f "$CHANNELS_CONF" ] || { fail "未找到 $CHANNELS_CONF"; pause; return; }
  awk -F'|' '!/^[ \t]*#/ && NF >= 3 {
    for (i=1; i<=NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
    url = (NF >= 4 ? $4 : $3)
    print $1 "|" $2 "|" url
  }' "$CHANNELS_CONF" | while IFS='|' read -r id name url; do
    code=$(curl -sL -o /dev/null -w "%{http_code}" --max-time 8 "$url" 2>/dev/null || echo "000")
    printf "%-18s (%s): HTTP %s " "$name" "$id" "$code"
    if [ "$code" = "200" ]; then ok "上游通"; else fail "上游异常"; fi
  done
  echo ""
  echo "本机出口 IP: $(curl -4 -s --max-time 5 https://ifconfig.me 2>/dev/null || echo 未知)"
  pause
}

test_downstream() {
  clear
  echo -e "${C_BOLD}====== 测试下游 480p / 720p / 1080p 播放链路 (端口 $RELAY_PORT) ======${C_RESET}"
  echo ""
  local T
  T=$(main_token)
  [ -z "$T" ] && { fail "找不到 main token"; pause; return; }
  list_endpoints | while IFS='|' read -r outid name prof _grp _url; do
    local body code res
    body=$(curl -sS --max-time 8 -w "\n%{http_code}" "http://127.0.0.1:$RELAY_PORT/$T/$outid/index.m3u8" 2>/dev/null || echo -e "\n000")
    code=$(echo "$body" | tail -n 1)
    res=$(echo "$body" | grep -oE 'RESOLUTION=[0-9]+x[0-9]+' | head -1)
    printf "%-18s (%-5s): HTTP %s " "$name" "$prof" "$code"
    if [ "$code" = "200" ]; then
      ok "正常 ${res:+($res)}"
    else
      fail "异常"
    fi
  done
  pause
}

edit_channels() {
  local ed="${EDITOR:-vi}"
  command -v nano >/dev/null 2>&1 && ed="nano"
  "$ed" "$CHANNELS_CONF"
  prism_cli reload 2>/dev/null && ok "已热重载频道配置（不断流）" || warn "将在 3 秒内自动热重载"
  pause
}

# ---------- 3. Token 管理 ----------
list_tokens_menu() {
  clear
  echo -e "${C_BOLD}====== 所有用户和链接 ======${C_RESET}"
  prism_cli token list
  pause
}

add_token_menu() {
  clear
  echo -e "${C_BOLD}====== 新增用户 ======${C_RESET}"
  echo "支持字母、数字、中文、下划线和短横线（不含空格和 /），例如: 手机、朋友A、tv"
  echo ""
  read -rp "请输入新用户名: " name
  [ -z "$name" ] && { warn "名字不能为空"; pause; return; }
  read -rp "自定义 Token（8-64位字母/数字/_/-）[直接回车则自动随机生成]: " custom_tok
  if [ -n "$custom_tok" ]; then
    prism_cli token add "$name" "$custom_tok"
  else
    prism_cli token add "$name"
  fi
  pause
}

remove_token_menu() {
  clear
  echo -e "${C_BOLD}====== 删除用户 (立刻热失效，不断其他人) ======${C_RESET}"
  echo "现有用户:"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  read -rp "请输入要删除的用户名: " name
  [ -z "$name" ] && return
  if [ "$name" = "main" ]; then
    read -rp "确定要删 main 吗？这会断掉你自己的主链接 (y/N): " yn
    [ "$yn" != "y" ] && [ "$yn" != "Y" ] && return
  fi
  prism_cli token rm "$name"
  pause
}

rotate_token_menu() {
  clear
  echo -e "${C_BOLD}====== 轮换 / 自定义用户 Token ======${C_RESET}"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  read -rp "请输入要轮换的用户名 [回车默认 main]: " name
  [ -z "$name" ] && name="main"
  echo ""
  read -rp "自定义 Token（8-64位字母/数字/_/-）[直接回车则自动随机生成]: " custom_tok
  if [ -n "$custom_tok" ]; then
    echo "将把用户 $name 的 Token 设为自定义值: $custom_tok"
  else
    echo "将为用户 $name 自动随机生成新 Token"
  fi
  read -rp "确定更新吗？旧链接将立刻失效 (y/N): " yn
  [ "$yn" != "y" ] && [ "$yn" != "Y" ] && return
  if [ -n "$custom_tok" ]; then
    prism_cli token rotate "$name" "$custom_tok"
  else
    prism_cli token rotate "$name"
  fi
  pause
}

gen_m3u_menu() {
  clear
  echo -e "${C_BOLD}====== 生成 M3U 频道清单 & 在线订阅 ======${C_RESET}"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  read -rp "请输入用户名 [回车默认 main]: " name
  [ -z "$name" ] && name="main"
  [ -f "$TOKEN_DIR/$name.txt" ] || { fail "没有这个用户"; pause; return; }
  local T hp
  T=$(tr -d ' \n\r' < "$TOKEN_DIR/$name.txt")
  hp=$(host_port_str)
  echo ""
  info "推荐（TiviMate / APTV 直接填在线订阅地址，改频道自动同步）："
  echo "  http://$hp/$T/playlist.m3u"
  echo ""
  info "本地静态清单内容："
  local data
  data=$(curl -fsS --max-time 12 "http://127.0.0.1:$RELAY_PORT/$T/playlist.m3u") || { fail "订阅获取失败"; pause; return; }
  printf '%s\n' "$data" | tee "$CONFIG_DIR/channels-$name.m3u"
  echo ""
  ok "已同步保存到 $CONFIG_DIR/channels-$name.m3u"
  pause
}

# ---------- 4. 服务管理 ----------
reload_menu() {
  clear
  if prism_cli reload; then ok "已热重载配置和 Token（零中断）"; else fail "热重载失败"; fi
  pause
}

restart_service_menu() {
  clear
  info "正在重启 hls-prism..."
  svc_restart
  sleep 2
  svc_running && ok "重启成功" || fail "服务未运行，请查看日志"
  pause
}

change_port_menu() {
  clear
  echo -e "${C_BOLD}====== 改对外端口 ======${C_RESET}"
  echo "当前端口: $RELAY_PORT"
  echo ""
  read -rp "新端口 [回车取消]: " np
  [ -z "$np" ] && return
  case "$np" in ''|*[!0-9]*) fail "端口只能是数字"; pause; return;; esac
  if [ "$np" -lt 1 ] || [ "$np" -gt 65535 ]; then fail "端口范围 1-65535"; pause; return; fi
  if [ "$np" = "$RELAY_PORT" ]; then warn "已经是 $np，不用改"; pause; return; fi
  if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -Eq ":${np}[[:space:]]"; then
    fail "端口 $np 已被占用，请换一个端口"
    pause; return
  fi

  cp "$ENV_FILE" "${ENV_FILE}.bak" 2>/dev/null || true
  if [ -f "$ENV_FILE" ] && grep -q '^RELAY_PORT=' "$ENV_FILE"; then
    sed -i "s/^RELAY_PORT=.*/RELAY_PORT=$np/" "$ENV_FILE"
  else
    printf '\nRELAY_PORT=%s\n' "$np" >> "$ENV_FILE"
  fi
  if [ "$BACKEND" = baremetal ]; then
    if grep -q '^LISTEN_ADDR=' "$ENV_FILE"; then
      sed -i "s/^LISTEN_ADDR=.*/LISTEN_ADDR=:$np/" "$ENV_FILE"
    else
      printf 'LISTEN_ADDR=:%s\n' "$np" >> "$ENV_FILE"
    fi
    RELAY_PORT="$np"
    svc_restart
  else
    RELAY_PORT="$np"
    compose_up || { fail "Docker 重建失败"; pause; return; }
  fi
  sleep 2
  if svc_running; then
    ok "端口已改为 $np，服务运行正常"
    local T hp
    T=$(main_token); hp=$(host_port_str)
    [ -n "$T" ] && echo "新 M3U 订阅: http://$hp/$T/playlist.m3u"
  else
    fail "服务启动异常，已备份原配置到 ${ENV_FILE}.bak"
  fi
  pause
}

change_cache_menu() {
  clear
  echo -e "${C_BOLD}====== 改内存微缓存上限 ======${C_RESET}"
  echo "当前上限: ${CACHE_MB} MB（全在内存，零硬盘写入）"
  echo "建议：路由器 32-64 MB，VPS 64-256 MB"
  echo ""
  read -rp "新上限 MB [回车取消]: " nc
  [ -z "$nc" ] && return
  case "$nc" in ''|*[!0-9]*) fail "只能是数字"; pause; return;; esac
  if [ "$nc" -lt 16 ] || [ "$nc" -gt 2048 ]; then fail "范围 16-2048 MB"; pause; return; fi
  cp "$ENV_FILE" "${ENV_FILE}.bak" 2>/dev/null || true
  if [ -f "$ENV_FILE" ] && grep -q '^CACHE_MB=' "$ENV_FILE"; then
    sed -i "s/^CACHE_MB=.*/CACHE_MB=$nc/" "$ENV_FILE"
  else
    printf '\nCACHE_MB=%s\n' "$nc" >> "$ENV_FILE"
  fi
  CACHE_MB="$nc"
  if [ "$BACKEND" = baremetal ]; then
    svc_restart
  else
    compose_up
  fi
  sleep 2
  svc_running && ok "内存缓存上限已调整为 ${nc} MB" || fail "重启失败"
  pause
}

profiles_menu() {
  local user file p choice tmp token port data
  menu_header "用户清晰度与订阅"
  for file in "$TOKEN_DIR"/*.txt; do
    [ -f "$file" ] || continue
    user=$(basename "$file" .txt)
    p="频道默认"
    if [ -f "$TOKEN_DIR/$user.profiles" ]; then p=$(cat "$TOKEN_DIR/$user.profiles"); fi
    printf "  %s  [%s]\n" "$user" "$p"
  done
  read -rp "用户名（留空返回）: " user || return
  [ -n "$user" ] || return
  if [[ "$user" == */* || "$user" == *..* || ! -f "$TOKEN_DIR/$user.txt" ]]; then
    fail "用户不存在"; pause; return
  fi
  file="$TOKEN_DIR/$user.profiles"
  echo "1) 1080p    2) 720p    3) 480p    0) 恢复频道默认"
  read -rp "多选用逗号分隔，如 2,3。回车仅查看链接: " choice || return
  case "$choice" in
    "") ;;
    0) rm -f "$file" || { fail "无法恢复默认"; pause; return; } ;;
    *)
      if ! [[ "$choice" =~ ^[123](,[123])*$ ]]; then
        fail "请输入 1、2、3 或其组合"; pause; return
      fi
      p=""
      [[ "$choice" == *1* ]] && p="1080p,"
      [[ "$choice" == *2* ]] && p="${p}720p,"
      [[ "$choice" == *3* ]] && p="${p}480p,"
      tmp=$(mktemp "$TOKEN_DIR/.profiles-XXXXXX") || return
      if ! printf '%s\n' "${p%,}" > "$tmp" || ! mv -f "$tmp" "$file"; then
        rm -f "$tmp"; fail "保存失败"; pause; return
      fi ;;
  esac
  if [ -n "$choice" ]; then
    prism_cli reload || { warn "已写入，服务未确认加载，请检查状态"; pause; return; }
    ok "已重载，请在播放器中刷新原订阅"
  fi
  token=$(tr -d ' \r\n' < "$TOKEN_DIR/$user.txt")
  port="$RELAY_PORT"
  echo "http://$(host_port_str)/$token/playlist.m3u"
  if data=$(curl -fsS --max-time 12 "http://127.0.0.1:$port/$token/playlist.m3u"); then
    printf '%s\n' "$data"
    if ! [[ "$data" == *"#EXTINF"* ]]; then warn "所选档位没有匹配频道"; fi
  else
    warn "暂时无法获取实际订阅内容"
  fi
  pause
}

submenu_status() {
  while true; do
    menu_header "状态与监控 ($BACKEND)"
    echo "  1) 状态总览（观众 / 用户流量 / 缓存命中率）"
    echo "  2) 实时网卡带宽"
    echo "  3) 查看最近服务日志"
    echo ""
    echo "  0) 返回主菜单"
    echo ""
    read -rp "请选择 [0-3]: " o || return
    case "$o" in
      1) show_status ;;
      2) show_bandwidth ;;
      3) show_logs ;;
      0) return ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

submenu_channel() {
  while true; do
    menu_header "频道管理"
    echo "  1) 查看频道与输出流列表"
    echo "  2) 测试上游源站连通性"
    echo "  3) 测试下游 480p / 720p / 1080p 链路"
    echo "  4) 编辑 channels.conf（自动热重载）"
    echo ""
    echo "  0) 返回主菜单"
    echo ""
    read -rp "请选择 [0-4]: " o || return
    case "$o" in
      1) show_channels ;;
      2) test_upstream ;;
      3) test_downstream ;;
      4) edit_channels ;;
      0) return ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

submenu_token() {
  while true; do
    menu_header "用户 / Token 管理"
    echo "  1) 列出所有用户和链接"
    echo "  2) 新增用户（不断流热生效）"
    echo "  3) 删除用户（立刻吊销）"
    echo "  4) 轮换 Token"
    echo "  5) 生成 M3U 清单 & 在线订阅地址"
    echo ""
    echo "  0) 返回主菜单"
    echo ""
    read -rp "请选择 [0-5]: " o || return
    case "$o" in
      1) list_tokens_menu ;;
      2) add_token_menu ;;
      3) remove_token_menu ;;
      4) rotate_token_menu ;;
      5) gen_m3u_menu ;;
      0) return ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

submenu_service() {
  while true; do
    menu_header "服务管理"
    echo "  1) 立即热重载配置和 Token（零中断）"
    echo "  2) 重启服务"
    echo "  3) 改对外端口（带占用检查）"
    echo "  4) 改内存微缓存上限"
    echo ""
    echo "  0) 返回主菜单"
    echo ""
    read -rp "请选择 [0-4]: " o || return
    case "$o" in
      1) reload_menu ;;
      2) restart_service_menu ;;
      3) change_port_menu ;;
      4) change_cache_menu ;;
      0) return ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

# ---------- 实时主菜单 ----------
main_menu() {
  local IFACE rx_prev=0 tx_prev=0 rx_cur=0 tx_cur=0 rx_mbps="0.00" tx_mbps="0.00"
  IFACE="$(ip route 2>/dev/null | awk '/default/{print $5; exit}')"
  [ -z "$IFACE" ] && IFACE="eth0"
  read -r rx_prev tx_prev < <(read_iface_bytes "$IFACE")
  [ -z "${rx_prev:-}" ] && rx_prev=0; [ -z "${tx_prev:-}" ] && tx_prev=0

  while true; do
    read -r rx_cur tx_cur < <(read_iface_bytes "$IFACE")
    [ -z "${rx_cur:-}" ] && rx_cur=$rx_prev; [ -z "${tx_cur:-}" ] && tx_cur=$tx_prev
    rx_mbps=$(awk -v a="$rx_cur" -v b="$rx_prev" 'BEGIN{v=(a-b)*8/2/1000000; printf "%.2f", (v<0?0:v)}')
    tx_mbps=$(awk -v a="$tx_cur" -v b="$tx_prev" 'BEGIN{v=(a-b)*8/2/1000000; printf "%.2f", (v<0?0:v)}')
    rx_prev=$rx_cur; tx_prev=$tx_cur

    local load1 mem_info cpu_line st_txt hp T
    load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "-")
    if [ "$HAS_FREE" = 1 ]; then
      mem_info=$(free -m 2>/dev/null | awk '/^Mem:/{printf "%d/%dMB", $3, $2}')
    else
      mem_info=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t) printf "%d/%dMB", (t-a)/1024, t/1024}' /proc/meminfo 2>/dev/null)
    fi
    [ -z "${mem_info:-}" ] && mem_info="-"
    if [ "$HAS_TOP" = 1 ]; then
      cpu_pct=$(top -bn1 2>/dev/null | grep -i "Cpu(s)" | awk '{print $2}' | cut -d% -f1)
      cpu_line="  CPU: ${cpu_pct:-"-"}% (load $load1)  ·  内存: $mem_info"
    else
      cpu_line="  负载: $load1  ·  内存: $mem_info"
    fi
    if svc_running; then st_txt="${C_GREEN}运行中${C_RESET}"; else st_txt="${C_RED}已停止${C_RESET}"; fi
    hp=$(host_port_str)
    T=$(main_token)

    menu_header "hls-prism 管理  ·  :$RELAY_PORT ($BACKEND)"
    echo -e "  状态: $st_txt  ·  地址: $hp  ·  缓存: ${CACHE_MB}MB"
    printf "%s\n" "$cpu_line"
    printf "  带宽: ↓ %s Mbps  ↑ %s Mbps  (2秒刷新)\n" "$rx_mbps" "$tx_mbps"
    echo ""
    echo "  1) 状态与监控"
    echo "  2) 频道管理"
    echo "  3) 用户 / Token 管理"
    echo "  4) 服务管理"
    echo "  5) 用户清晰度与订阅"
    echo ""
    echo "  0) 退出 (按 0，不用回车)"
    echo ""
    if [ -n "$T" ]; then
      echo -e "${C_BOLD}  主用户 main 在线订阅 (TiviMate / APTV)${C_RESET}"
      echo "  http://$hp/$T/playlist.m3u"
    fi
    echo ""
    echo "  (2秒自动刷新，按 1-5 选择，0 退出)"

    opt=""
    if read -t 2 -n 1 -s opt 2>/dev/null; then
      echo ""
      case "$opt" in
        1) submenu_status ;;
        2) submenu_channel ;;
        3) submenu_token ;;
        4) submenu_service ;;
        5) profiles_menu ;;
        0) echo "再见"; exit 0 ;;
        *) ;;
      esac
    else
      rc=$?
      if [ "$rc" -gt 128 ]; then continue; fi
      echo ""; echo "输入已关闭，退出"; exit 0
    fi
  done
}

main_menu
