#!/bin/sh
# OpenWrt may provide bash outside /bin. Resolve it in the login PATH.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
# hls-prism 统一管理菜单（支持 Docker / Ubuntu-Debian 裸机 / OpenWrt 原生）
# 用法：bash scripts/menu.sh  或  hls-menu
# 可用 PRISM_BACKEND=docker|baremetal 强制指定后端。
set -u

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd || echo "$SCRIPT_DIR")"
CONTAINER="${PRISM_CONTAINER:-hls-prism}"

# Reject shared paths, linked directories and nested filesystems before stopping anything.
verify_tree() {
  local dir=$1
  [[ -d $dir && ! -L $dir && $dir == /* && $dir != / && $dir != /root &&
     $(cd "$dir" && pwd -P) == "$dir" && $dir != *[[:cntrl:]]* ]] || return 1
  [[ -r /proc/self/mountinfo ]] || return 1
  awk -v dir="$dir" '{
    gsub(/\\040/, " ", $5)
    if ($5 == dir || index($5,dir "/")==1) exit 1
  }' /proc/self/mountinfo
}

is_checkout() {
  [[ -f $1/scripts/menu.sh && ! -L $1/scripts && ! -L $1/scripts/menu.sh &&
     -f $1/go.mod && ! -L $1/go.mod ]] &&
    grep -qx 'module github.com/jason-vr3/hls-prism' "$1/go.mod"
}

# Include ignored files in the check. A shared checkout must not be erased.
check_project_files() (
  set -eo pipefail
  cd "$1" || exit 1
  if [[ -d .git ]]; then
    changes=$(git status --porcelain -uno | sed '/^ D config\/channels\.example\.m3u$/d') || exit 1
    [[ $(git rev-parse --show-toplevel) == "$1" && -z $changes ]] ||
      { echo "项目有本地修改，请先保存并核对" >&2; exit 1; }
    git ls-files --others -z
  else
    find . ! -type d -print0
  fi | while IFS= read -r -d '' path; do
    path=${path#./}
    original=$path
    [[ ! -L $path ]] || { echo "发现链接，请核对 $1/$path"; exit 1; }
    if [[ $path =~ ^\.prism-(snapshot|backup)\.[[:alnum:]]{6}/(.+)$ ]]; then
      path=${BASH_REMATCH[2]}
    fi
    case $path in
      go.mod|scripts/menu.sh|scripts/install.sh|scripts/migrate-docker.sh|docker-compose.yml|docker-compose.bridge.yml|menu.sh|hls-prism|prism.env|prism.env.bak|.env|.env.bak|previous-commit|.prism-complete|config/channels.conf|config/channels.conf.bak|config/channels.example.conf|config/channels.example.m3u|config/tokens/.gitkeep) continue ;;
    esac
    [[ $path =~ ^config/(tokens/[^/]+\.(txt|profiles)|channels(-[^/]+)?\.m3u)$ ]] && continue
    printf '发现未识别文件，请移出后重试：%s/%s\n' "$1" "$original"
    exit 1
  done
)

project_images() {
  docker image ls --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}' |
    awk '$1 ~ /^ghcr\.io\/jason-vr3\/hls-prism:/ || $1=="hls-prism:rollback"'
}

# Never remove by ID if a tag or another repository also references it.
exclusive_untagged() {
  local refs line
  refs=$(docker image inspect -f '{{if .RepoTags}}1{{else}}0{{end}}{{println}}{{range .RepoDigests}}{{println .}}{{end}}' "$1") || return 1
  [[ ${refs%%$'\n'*} == 0 ]] || return 1
  while IFS= read -r line; do
    [[ $line == 0 || $line == ghcr.io/jason-vr3/hls-prism@sha256:* ]] || return 1
  done <<< "$refs"
}

clean_images() (
  set -eo pipefail
  local ref id source users answer refs target
  refs=$(project_images) || exit 1
  while read -r ref id; do
    [[ -n $ref && -n $id ]] || continue
    target=$ref
    if [[ $ref == 'ghcr.io/jason-vr3/hls-prism:<none>' ]]; then
      [[ $id =~ ^sha256:[a-f0-9]{64}$ ]] && exclusive_untagged "$id" ||
        { echo "引用不明确，保留 $id"; continue; }
      target=$id
    elif [[ ! $ref =~ ^ghcr\.io/jason-vr3/hls-prism:(latest|v[0-9]+\.[0-9]+\.[0-9]+)$ && $ref != hls-prism:rollback ]]; then
      echo "保留自定义标签 $ref"; continue
    fi
    source=$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.source"}}' "$id") || { echo "无法核实，保留 $target"; continue; }
    [[ $source == https://github.com/jason-vr3/hls-prism ]] || { echo "来源未确认，保留 $target"; continue; }
    users=$(docker ps -aq --filter "ancestor=$id") || exit 1
    [[ -z $users ]] || { echo "仍有容器使用，保留 $target"; continue; }
    read -rp "删除闲置镜像 $ref ($id)？输入 DELETE 确认: " answer <&3 || exit 0
    if [[ $answer == DELETE ]]; then
      [[ $(docker image inspect -f '{{.Id}}' "$target") == "$id" ]] || exit 1
      if [[ $target == "$id" ]]; then exclusive_untagged "$id" || exit 1; fi
      users=$(docker ps -aq --filter "ancestor=$id") || exit 1
      [[ -z $users ]] || exit 1
      docker image rm "$target" || exit 1
    fi
  done 3<&0 <<< "$refs"
)

report_docker() (
  set -o pipefail
  local kind rows
  for kind in 容器 网络 卷 镜像; do
    if rows=$(case $kind in
      容器) docker ps -a --format '{{.Names}}' | awk -v n="${CONTAINER:-hls-prism}" '$0==n' ;;
      网络) docker network ls --format '{{.Name}}' | awk '/^hls-prism(-docker)?(_|$)/' ;;
      卷) docker volume ls --format '{{.Name}}' | awk '/^hls-prism(-docker)?(_|$)/' ;;
      镜像) project_images ;;
    esac); then
      printf '%s：%s\n' "$kind" "${rows:-未发现匹配项}"
    else
      echo "$kind：无法核实"
    fi
  done
)

report_removal() {
  local path
  local -a paths=(/usr/local/bin/hls-menu /usr/bin/hls-menu /usr/local/bin/hls-prism-menu)
  if [[ $BACKEND == baremetal ]]; then
    paths+=(/usr/local/bin/hls-prism /etc/systemd/system/hls-prism.service /etc/init.d/hls-prism)
  elif [[ ${DOCKER_DIR:-} == /root/hls-prism-docker ]]; then
    paths=(/usr/local/bin/hls-docker-menu /usr/bin/hls-docker-menu)
  fi
  echo "卸载复查（仅检查标准路径和项目名称）"
  for path in "$@" "${paths[@]}"; do
    if [[ -e $path || -L $path ]]; then echo "仍存在 $path"; else echo "已不存在 $path"; fi
  done
  if [[ $BACKEND == docker ]]; then report_docker; fi
}

if [[ ${1:-} == --clean-images ]]; then
  clean_images
  result=$?
  report_docker
  exit "$result"
fi

router_tools() {
  [[ $BACKEND == docker && ( -r /etc/openwrt_release || -r /etc/openwrt_version ) &&
     -f $DOCKER_DIR/scripts/setup.sh ]] && grep -q -- '--cleanup-guide' "$DOCKER_DIR/scripts/setup.sh"
}

offer_cleanup_guide() {
  local reply
  if router_tools; then
    echo "本项目未自动写入防火墙配置，不会删除任何规则。"
    if [[ -t 0 ]]; then
      read -rp "查看手动清理清单（只读）？[y/N] " reply || return 0
      case "$reply" in
        y|Y) sh "$DOCKER_DIR/scripts/setup.sh" --cleanup-guide || echo "未能完整读取网络信息" ;;
      esac
    fi
  fi
  return 0
}

plan_purge() {
  local dir other mounts source
  trees=("$base")
  if [[ $BACKEND == baremetal && $base == /opt/hls-prism ]]; then
    [[ -d $base/config && ( -f $base/prism.env || -f $base/config/channels.example.conf ) ]] ||
      { echo "无法确认旧安装目录"; return 1; }
    if is_checkout /root/hls-prism; then
      [[ ! -e /root/hls-prism/.env && ! -e /root/hls-prism/prism.env ]] ||
        { echo "源码目录另有实例配置，请先核实"; return 1; }
      trees+=(/root/hls-prism)
    fi
  else
    is_checkout "$base" || { echo "缺少项目标识，停止清理"; return 1; }
  fi
  if [[ $BACKEND == docker ]]; then
    [[ -f $base/docker-compose.yml && ! -e $base/prism.env ]] || { echo "Docker 目录存在裸机配置或缺少 Compose 文件"; return 1; }
    [[ $(prism_compose config --services) == hls-prism ]] ||
      { echo "Compose 项目包含其他服务，停止清理"; return 1; }
  elif [[ -e $base/.env ]]; then
    echo "发现 Docker 环境文件，停止裸机清理"; return 1
  fi
  for dir in "${trees[@]}"; do
    verify_tree "$dir" || { echo "路径或挂载检查失败：$dir"; return 1; }
    if [[ -L $dir/config || -L $dir/config/tokens || -L $dir/.git ]]; then
      echo "发现外部配置链接，请核实：$dir"; return 1
    fi
    check_project_files "$dir" || return 1
  done
  if [[ -S /var/run/docker.sock || $BACKEND == docker ]]; then
    local containers
    containers=$(docker ps -aq --no-trunc) || return 1
    for other in $containers; do
      [[ $other == "${container_id:-}" ]] && continue
      mounts=$(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$other") || return 1
      while IFS= read -r source; do
        [[ -n $source ]] || continue
        for dir in "${trees[@]}"; do
          if [[ $source == / || $source == "$dir" || $source == "$dir/"* || $dir == "$source/"* ]]; then
            echo "其他容器正在使用 $dir，停止清理"; return 1
          fi
        done
      done <<< "$mounts"
    done
  fi
  echo "将永久删除下列目录及全部内容，包括 .git、源码、用户、配置、备份和自行放入的文件："
  for dir in "${trees[@]}"; do
    printf '  %s\n' "$dir"
    ls -A "$dir"
  done
}

remove_trees() {
  local dir link target
  cd / || return 1
  for dir in "${trees[@]}"; do
    verify_tree "$dir" || return 1
    for link in /usr/local/bin/hls-menu /usr/bin/hls-menu /usr/local/bin/hls-docker-menu /usr/bin/hls-docker-menu /usr/local/bin/hls-prism-menu /usr/local/bin/hls-prism; do
      [[ -L $link ]] || continue
      target=$(readlink "$link") || return 1
      case $target in
        "$dir/scripts/menu.sh"|"$dir/menu.sh"|"$dir/hls-prism") rm -f "$link" || return 1 ;;
      esac
    done
    rm -rf -- "$dir" || return 1
    [[ ! -e $dir && ! -L $dir ]] || return 1
    echo "已删除 $dir"
  done
  if [[ $BACKEND == docker && -t 0 ]]; then
    clean_images || echo "镜像清理未完成，请另行核对"
  fi
  report_removal "${trees[@]}"
  return 0
}

select_compose() {
  if docker compose version >/dev/null 2>&1; then
    compose_cmd=(docker compose)
  elif docker-compose version >/dev/null 2>&1; then
    compose_cmd=(docker-compose)
  else
    echo "未找到可用的 docker compose 或 docker-compose" >&2
    return 1
  fi
}

# Old menus can leave a checkout after they remove the service and shortcut.
purge_leftovers() (
  set -eo pipefail
  [[ $EUID == 0 ]] || { echo "请以 root 执行"; exit 1; }
  BACKEND=${PRISM_BACKEND:-${BACKEND:-baremetal}}
  if [[ $BACKEND == docker ]]; then
    base=$(cd "${PRISM_PROJECT_DIR:-${DOCKER_DIR:-$PWD}}" && pwd -P)
    DOCKER_DIR=$base
    [[ -f $base/docker-compose.yml && ! -e $base/prism.env ]] || { echo "请核实 Docker 目录"; exit 1; }
    select_compose || exit 1
    prism_compose() { (cd "$base" && "${compose_cmd[@]}" "$@"); }
    remaining=$(prism_compose ps -a -q hls-prism)
    [[ -z $remaining ]] || { echo "容器尚在，请使用 --uninstall"; exit 1; }
  elif [[ $BACKEND == baremetal ]]; then
    [[ ! -e /etc/systemd/system/hls-prism.service && ! -e /etc/init.d/hls-prism ]] || { echo "服务仍在，请先选 7 → 2 卸载"; exit 1; }
    if [[ -e /usr/local/bin/hls-prism && $(readlink /usr/local/bin/hls-prism || true) != /root/hls-prism/hls-prism ]]; then echo "发现独立程序，请先核实"; exit 1; fi
    base=/root/hls-prism
    if [[ -d /opt/hls-prism/config ]]; then
      [[ ! -d $base ]] || { echo "检测到多个目录，请先核实"; exit 1; }
      base=/opt/hls-prism
    fi
    for proc in /proc/[0-9]*/exe; do
      case $(readlink "$proc" 2>/dev/null || true) in "$base/hls-prism"|"$base/hls-prism (deleted)") echo "裸机进程仍在运行"; exit 1 ;; esac
    done
  else
    exit 1
  fi
  if [[ ! -e $base ]]; then echo "没有检测到残留目录"; exit 0; fi
  if [[ $BACKEND == baremetal && -e $base/.env ]]; then echo "检测到 Docker 配置，请指定正确部署方式"; exit 1; fi
  [[ ! -e $base/.prism-maintenance ]] || { echo "存在维护任务，请先核实"; exit 1; }
  plan_purge
  offer_cleanup_guide
  read -rp "输入 DELETE ALL 永久清除上述目录: " answer
  [[ $answer == 'DELETE ALL' ]] || exit 0
  if [[ $BACKEND == docker ]]; then
    remaining=$(prism_compose ps -a -q hls-prism)
    [[ -z $remaining ]] || exit 1
    prism_compose down
  fi
  remove_trees
)
if [[ ${1:-} == --purge-leftovers ]]; then
  purge_leftovers; exit $?
fi

# Compose follows its project; native upgrades follow the registered service.
project=$(cd "${PRISM_PROJECT_DIR:-$ROOT_DIR}" && pwd -P) || exit 1
BACKEND=${PRISM_BACKEND:-}
menu_command=hls-menu
if [[ $project == /root/hls-prism-docker ]]; then
  [[ ! -e $project/prism.env && $BACKEND != baremetal ]] || { echo "Docker 目录与裸机配置冲突"; exit 1; }
  BACKEND=docker
  menu_command=hls-docker-menu
  CONTAINER=hls-prism-docker
fi
if [[ -z $BACKEND ]]; then
  if [[ -f $project/docker-compose.yml && ! -f $project/prism.env ]] &&
     { [[ -f $project/.env ]] || [[ $(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$CONTAINER" 2>/dev/null) == "$project" ]]; }; then
    BACKEND=docker
  else
    BACKEND=baremetal
  fi
fi

case "$BACKEND" in
  docker)
    DOCKER_DIR=$project
    [[ -f $DOCKER_DIR/docker-compose.yml ]] || { echo "请进入原 Compose 项目目录"; exit 1; }
    ENV_FILE=$DOCKER_DIR/.env
    if [[ -f $ENV_FILE ]]; then set -a; . "$ENV_FILE"; set +a; fi
    if [[ $project == /root/hls-prism-docker ]]; then
      export PRISM_CONTAINER=hls-prism-docker COMPOSE_PROJECT_NAME=hls-prism-docker
    fi
    CONFIG_DIR=$DOCKER_DIR/config
    ;;
  baremetal)
    INSTALL_DIR=/root/hls-prism
    PRISM_BIN=$INSTALL_DIR/hls-prism
    unit=/etc/systemd/system/hls-prism.service
    init=/etc/init.d/hls-prism
    if grep -Fqx 'EnvironmentFile=/opt/hls-prism/prism.env' "$unit" 2>/dev/null ||
       { [[ ! -f $unit ]] && grep -Fq '/opt/hls-prism/prism.env' "$init" 2>/dev/null; }; then
      INSTALL_DIR=/opt/hls-prism
      PRISM_BIN=/usr/local/bin/hls-prism
    fi
    ENV_FILE=$INSTALL_DIR/prism.env
    if [[ ! -f $ENV_FILE ]]; then
      echo "缺少服务配置 $ENV_FILE，仅允许检查残留"
      [[ $project == "$INSTALL_DIR" && ${1:-} != --install-command ]] || exit 1
      purge_leftovers; exit $?
    fi
    . "$ENV_FILE"
    CONFIG_DIR=${CONFIG_DIR:-$INSTALL_DIR/config}
    ;;
  *) echo "未知部署方式 $BACKEND"; exit 1 ;;
esac
RELAY_HOST=${RELAY_HOST:-127.0.0.1}
RELAY_PORT=${RELAY_PORT:-8080}
CACHE_MB=${CACHE_MB:-128}
ADMIN_ADDR=${ADMIN_ADDR:-127.0.0.1:19090}

CHANNELS_CONF="$CONFIG_DIR/channels.conf"
TOKEN_DIR="$CONFIG_DIR/tokens"

memory_usage() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; have=1}
       /^(MemFree|Buffers|Cached|SReclaimable):/{fallback+=$2}
       /^Shmem:/{fallback-=$2}
       END{if(!have) a=fallback
           if(t>0 && a>=0 && a<=t) printf "%d/%d MB", (t-a)/1024, t/1024
           else print "--"}' /proc/meminfo
}

# Guest ticks are already included in user and nice.
cpu_ticks() {
  awk '$1=="cpu"{printf "%.0f %.0f\n", $2+$3+$4+$5+$6+$7+$8+$9, $5+$6; exit}' /proc/stat
}
cpu_total=0 cpu_idle=0
sample_cpu() {
  local total idle elapsed busy
  cpu_pct=--
  if (( cpu_total == 0 )); then
    read -r cpu_total cpu_idle < <(cpu_ticks) || return 0
    sleep 0.15 2>/dev/null || true
  fi
  read -r total idle < <(cpu_ticks) || return 0
  elapsed=$((total-cpu_total))
  busy=$((elapsed-idle+cpu_idle))
  if (( elapsed > 0 && busy >= 0 && busy <= elapsed )); then
    cpu_pct=$(awk -v b="$busy" -v t="$elapsed" 'BEGIN{printf "%.1f",100*b/t}')
  fi
  cpu_total=$total cpu_idle=$idle
}

menu_stats() {
  local rc
  prism_cli stats --menu && return 0
  rc=$?
  # Go flag parsers exit 2 for unknown options. Do not retry timeouts.
  [[ $rc == 2 ]] || return 1
  prism_cli stats | awk '
    /^运行时长:/ {for(i=1;i<NF;i++){if($i=="源频道:") c=$(i+1); if($i=="用户:") u=$(i+1)}}
    /^内存缓存:/ {used=$2; limit=$4}
    /^--- 各用户/ {users=1; seen=1; next}
    /^--- / {users=0}
    users && $2=="在线:" && $3~/^[0-9]+$/ {online+=$3}
    END{if(!seen || c=="" || u=="" || used=="" || limit=="") exit 1
        print c,u,online+0,used,limit}'
}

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
zero_option() { printf '\n  %b0) %s%b\n' "$C_YELLOW" "$1" "$C_RESET"; }
# Only interrupt the active read. Keep 0 valid in free text such as usernames.
ask() {
  local reply tty_state=""
  local -a edit=()
  # Readline accepts both Ctrl-H and DEL. Keep pasted playlists line-oriented.
  if [[ -t 0 && -n $2 ]]; then
    edit=(-e)
    tty_state=$(stty -g 2>/dev/null || true)
  fi
  trap 'trap - INT; if [[ -n $tty_state ]]; then stty "$tty_state"; fi; echo >&2; return 130' INT
  if ! IFS= read -r "${edit[@]}" -p "$2" reply; then
    trap - INT
    return 130
  fi
  trap - INT
  [[ $reply != :q ]] || return 130
  case ${3:-text} in
    required) [[ -n $reply && $reply != 0 ]] || return 130 ;;
    nonempty) [[ -n $reply ]] || return 130 ;;
  esac
  printf -v "$1" '%s' "$reply"
}

pause() { echo ""; ask _ "按回车返回菜单..." || return 0; }

# Ctrl+C is delivered to both the waiting shell and its interactive child.
# Keep the parent's signal handler out of the child's cleanup/rollback traps.
dialog() {
  trap ':' INT
  "$@"
  local result=$?
  trap - INT
  return "$result"
}

run_form() {
  dialog "$@"
  local result=$?
  if [[ $result != 130 ]]; then pause; fi
}

# --- 后端原语 ---
prism_cli() {
  if [ "$BACKEND" = docker ]; then
    docker exec -e RELAY_HOST="$RELAY_HOST" -e RELAY_PORT="$RELAY_PORT" "$CONTAINER" hls-prism "$@"
  else
    CONFIG_DIR="$CONFIG_DIR" RELAY_HOST="$RELAY_HOST" RELAY_PORT="$RELAY_PORT" ADMIN_ADDR="$ADMIN_ADDR" "$PRISM_BIN" "$@"
  fi
}

single_source() {
  local address=$1 name group
  [[ $address == http://* || $address == https://* ]] || { fail "请填写 HTTP(S) 直播地址"; exit 1; }
  ask name "频道名称 [回车返回]: " nonempty || exit 130
  ask group "分组 [回车默认 Live，:q 返回]: " || exit 130
  [[ $name != *'|'* && $group != *'|'* && $group != *'"'* ]] || { fail "请检查名称和分组"; exit 1; }
  printf '#EXTM3U\n#EXTINF:-1 group-title="%s",%s\n%s\n' "${group:-Live}" "$name" "$address" > "$work/input"
}

export_channels() (
  set -eo pipefail
  umask 077
  local target="$CONFIG_DIR/channels.m3u" answer tmp
  menu_header "导出上游 channels.m3u"
  echo "将导出上游原始地址，每个频道一条。发布前请检查地址中是否含密钥。"
  if [[ -e $target || -L $target ]]; then
    [[ -f $target && ! -L $target ]] || { fail "目标不是普通文件"; exit 1; }
    ask answer "输入 EXPORT 覆盖 $target，回车取消: " || exit 130
    [[ $answer == EXPORT ]] || exit 130
  fi
  tmp=$(mktemp "$CONFIG_DIR/.export.XXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  prism_cli export > "$tmp"
  grep -q '^#EXTINF:' "$tmp" || { fail "没有可导出的频道"; exit 1; }
  mv -f "$tmp" "$target"
  ok "已导出 $target"
)

import_channels() (
  set -eo pipefail
  umask 077
  local kind=$1 address name group line file mode answer work
  work=$(mktemp -d "$CONFIG_DIR/.import.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT
  menu_header "频道管理 / 导入频道"
  case $kind in
    2)
      ask address "单个 M3U8 地址 [回车或 0 返回]: " required || exit 130
      single_source "$address"
      ;;
    3)
      echo "粘贴 名称,URL 或 M3U，单独输入 END 完成，:q 返回"
      while true; do
        ask line "" || exit 130
        [[ $line != 0 ]] || exit 130
        [[ -n $line || -s $work/input ]] || exit 130
        [[ $line == END ]] && break
        printf '%s\n' "$line"
      done > "$work/input"
      [[ -s $work/input ]] || exit 130
      ;;
    4)
      ask file "宿主机清单路径 [回车或 0 返回]: " required || exit 130
      [[ -f $file ]] || { fail "文件不存在"; exit 1; }
      head -c 4194305 "$file" > "$work/input"
      ;;
    5)
      echo "  输入 channels.m3u 或单个 M3U8 直链，兼容 TXT。仅本次导入。"
      echo "  地址明文显示，请注意隐私。"
      ask address "清单网址 [回车、0 或 Ctrl+C 返回]: " required || exit 130
      [[ $address == http://* || $address == https://* ]] || { fail "请填写 HTTP(S) 直链"; exit 1; }
      curl -fsSL --proto '=http,https' --proto-redir '=http,https' --max-time 25 --max-filesize 4194304 "$address" -o "$work/input"
      if grep -q '^[[:space:]]*#EXT-X-' "$work/input"; then
        echo "检测到单个 HLS 播放清单，将使用原网址添加频道。"
        single_source "$address"
      fi
      ;;
  esac
  menu_header "频道管理 / 导入方式"
  printf '  %s\n' '1) 追加去重' '2) 合并更新' '3) 覆盖全部'
  zero_option 取消
  ask mode "请选择 [默认 1]: " || exit 130
  case $mode in
    1|"") mode=append ;;
    2) mode=merge ;;
    3) mode=replace ;;
    *) exit 130 ;;
  esac
  if [[ ! -f $CHANNELS_CONF ]]; then touch "$CHANNELS_CONF"; fi
  cp "$CHANNELS_CONF" "$work/before"
  if [[ $BACKEND == docker ]]; then
    docker exec -i "$CONTAINER" hls-prism import "$mode" < "$work/input" > "$work/next"
  else
    prism_cli import "$mode" < "$work/input" > "$work/next"
  fi
  [[ -s $work/next ]] || exit 1
  if [[ $mode == replace ]]; then
    ask answer "原有频道将全部替换，输入 REPLACE 确认，回车取消: " || exit 130
    [[ $answer == REPLACE ]] || exit 130
  else
    ask answer "确认写入？[y/N] " || exit 130
    [[ $answer == [yY] ]] || exit 130
  fi
  mkdir "$CONFIG_DIR/.channel-lock" || { fail "其他管理员正在写入"; exit 1; }
  trap 'rmdir "$CONFIG_DIR/.channel-lock"; rm -rf -- "$work"' EXIT
  [[ $(sha256sum < "$work/before") == "$(sha256sum < "$CHANNELS_CONF")" ]] || { fail "清单已变化，请重新导入"; exit 1; }
  cp "$work/before" "$CHANNELS_CONF.bak"
  mv "$work/next" "$CHANNELS_CONF"
  if ! prism_cli reload; then
    mv "$work/before" "$CHANNELS_CONF"
    prism_cli reload || true
    fail "加载失败，已恢复原清单"
    exit 1
  fi
  ok "已导入，请刷新订阅"
)

svc_running() {
  if [ "$BACKEND" = docker ]; then
    [ -n "$(docker ps -q -f "name=^/${CONTAINER}$" 2>/dev/null)" ]
  elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl is-active hls-prism.service >/dev/null 2>&1
  else
    local proc
    for proc in /proc/[0-9]*/exe; do
      [[ $proc -ef $PRISM_BIN ]] && return 0
    done
    return 1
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

compose_up() (
  select_compose || exit 1
  cd "$DOCKER_DIR" || exit 1
  RELAY_PORT="$RELAY_PORT" CACHE_MB="$CACHE_MB" "${compose_cmd[@]}" up -d
)

main_token() {
  [ -r "$TOKEN_DIR/main.txt" ] || return 0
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
  status_panel
  echo -e "${C_BOLD}${C_CYAN}  $1${C_RESET}"
}

# ---------- 1. 状态与监控 ----------
show_status() {
  status_panel
  echo -e "${C_BOLD}====== 状态总览 ($BACKEND) ======${C_RESET}"
  echo ""
  printf "服务状态: "
  if svc_running; then ok "运行中"; else fail "未运行"; fi
  echo ""
  prism_cli stats 2>/dev/null || warn "无法读取实时统计（服务未运行？）"
  echo ""
  echo "--- 系统资源 ---"
  uptime
  echo "内存: $(memory_usage)"
  df -h / | tail -1
  pause
}

show_bandwidth() {
  status_panel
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
  status_panel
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
  status_panel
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
  status_panel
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
  status_panel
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
  status_panel
  echo -e "${C_BOLD}====== 所有用户和链接 ======${C_RESET}"
  prism_cli token list
  pause
}

add_token_menu() {
  status_panel
  echo -e "${C_BOLD}====== 新增用户 ======${C_RESET}"
  echo "支持字母、数字、中文、下划线和短横线（不含空格和 /），例如: 手机、朋友A、tv"
  echo ""
  ask name "新用户名 [回车返回]: " nonempty || return
  ask custom_tok "自定义 Token（8-64位字母/数字/_/-）[回车随机，:q 返回]: " || return
  if [ -n "$custom_tok" ]; then
    prism_cli token add "$name" "$custom_tok"
  else
    prism_cli token add "$name"
  fi
  pause
}

remove_token_menu() {
  status_panel
  echo -e "${C_BOLD}====== 删除用户 (立刻热失效，不断其他人) ======${C_RESET}"
  echo "现有用户:"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  ask name "删除用户名 [回车返回]: " nonempty || return
  [ -z "$name" ] && return
  if [ "$name" = "main" ]; then
    ask yn "确定要删 main 吗？这会断掉你自己的主链接 (y/N): " || return
    [ "$yn" != "y" ] && [ "$yn" != "Y" ] && return
  fi
  prism_cli token rm "$name"
  pause
}

rotate_token_menu() {
  status_panel
  echo -e "${C_BOLD}====== 轮换 / 自定义用户 Token ======${C_RESET}"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  ask name "轮换用户名 [回车默认 main，:q 返回]: " || return
  [ -z "$name" ] && name="main"
  echo ""
  ask custom_tok "自定义 Token（8-64位字母/数字/_/-）[回车随机，:q 返回]: " || return
  if [ -n "$custom_tok" ]; then
    echo "将把用户 $name 的 Token 设为自定义值: $custom_tok"
  else
    echo "将为用户 $name 自动随机生成新 Token"
  fi
  ask yn "确定更新吗？旧链接将立刻失效 (y/N): " || return
  [ "$yn" != "y" ] && [ "$yn" != "Y" ] && return
  if [ -n "$custom_tok" ]; then
    prism_cli token rotate "$name" "$custom_tok"
  else
    prism_cli token rotate "$name"
  fi
  pause
}

gen_m3u_menu() {
  status_panel
  echo -e "${C_BOLD}====== 生成 M3U 频道清单 & 在线订阅 ======${C_RESET}"
  ls "$TOKEN_DIR"/*.txt 2>/dev/null | xargs -r -n1 basename -s .txt 2>/dev/null || ls "$TOKEN_DIR" 2>/dev/null | sed 's/\.txt$//'
  echo ""
  ask name "用户名 [回车默认 main，:q 返回]: " || return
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
  status_panel
  if prism_cli reload; then ok "已热重载配置和 Token（零中断）"; else fail "热重载失败"; fi
  pause
}

restart_service_menu() {
  status_panel
  info "正在重启 hls-prism..."
  svc_restart
  sleep 2
  svc_running && ok "重启成功" || fail "服务未运行，请查看日志"
  pause
}

change_port_menu() {
  status_panel
  echo -e "${C_BOLD}====== 改对外端口 ======${C_RESET}"
  echo "当前端口: $RELAY_PORT"
  echo ""
  ask np "新端口 [回车或 0 返回]: " required || return
  [ -z "$np" ] && return
  case "$np" in ''|*[!0-9]*|0*|??????*|19090) fail "请输入有效端口，避开管理端口 19090"; pause; return;; esac
  if [ "$np" -lt 1 ] || [ "$np" -gt 65535 ]; then fail "端口范围 1-65535"; pause; return; fi
  if [ "$np" = "$RELAY_PORT" ]; then warn "已经是 $np，不用改"; pause; return; fi
  local peer=/root/hls-prism-docker/.env
  [[ $BACKEND != docker ]] || peer=/root/hls-prism/prism.env
  if grep -qx "RELAY_PORT=$np" "$peer" 2>/dev/null; then
    fail "端口 $np 已配置给另一实例"; pause; return
  fi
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
  status_panel
  echo -e "${C_BOLD}====== 改内存微缓存上限 ======${C_RESET}"
  echo "当前上限: ${CACHE_MB} MB（全在内存，零硬盘写入）"
  echo "建议：路由器 32-64 MB，VPS 64-256 MB"
  echo ""
  ask nc "新上限 MB [回车或 0 返回]: " required || return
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
  ask user "用户名 [回车返回]: " nonempty || return
  [ -n "$user" ] || return
  if [[ "$user" == */* || "$user" == *..* || ! -f "$TOKEN_DIR/$user.txt" ]]; then
    fail "用户不存在"; pause; return
  fi
  file="$TOKEN_DIR/$user.profiles"
  menu_header "清晰度与订阅 / $user"
  printf '  %s\n' '1) 1080p' '2) 720p' '3) 480p' '4) 720p+480p（混合）' '5) 恢复频道默认'
  zero_option 返回
  ask choice "请选择 [0-5]，1-3 可用逗号多选，回车查看订阅: " || return
  [[ $choice != 4 ]] || choice=2,3
  case "$choice" in
    "") ;;
    0) return ;;
    5) rm -f "$file" || { fail "无法恢复默认"; pause; return; } ;;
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
    echo "  1) 状态总览（播放质量 / 观众 / 流量 / 缓存）"
    echo "  2) 实时网卡带宽"
    echo "  3) 查看最近服务日志"
    zero_option 返回主菜单
    ask o "请选择 [0-3]: " || return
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
    printf '  %s\n' '1) 查看频道' '2) 单频道添加（M3U8）' '3) 批量粘贴' '4) 本地文件' \
      '5) 远程订阅（M3U / M3U8）' '6) 编辑或删除' '7) 测试上游' '8) 测试播放' '9) 导出上游 channels.m3u'
    zero_option 返回主菜单
    ask o "请选择 [0-9]: " || return
    case "$o" in
      1) show_channels ;;
      2|3|4|5) run_form import_channels "$o" ;;
      6) edit_channels ;;
      7) test_upstream ;;
      8) test_downstream ;;
      9) run_form export_channels ;;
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
    zero_option 返回主菜单
    ask o "请选择 [0-5]: " || return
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

apply_playback() {
  if [[ $BACKEND == docker ]]; then
    compose_up || return 1
  else
    svc_restart || return 1
  fi
  check_service
}

playback_menu() {
  local choice mode old=${PLAYBACK_MODE:-balanced} saved
  menu_header "播放模式（当前 $old）"
  printf '  %s\n' '1) 低延迟  3 秒' '2) 均衡    8 秒（默认）' '3) 稳定   16 秒' '4) 超稳   24 秒'
  zero_option 返回
  echo '目标时长受上游清单和内存限制。切换将重启服务，播放会短暂中断。'
  ask choice "请选择 [0-4]: " required || return
  case $choice in
    1) mode=low ;; 2) mode=balanced ;; 3) mode=stable ;; 4) mode=ultra ;;
    *) warn "无效选项"; pause; return ;;
  esac
  [[ $mode != "$old" ]] || return
  saved=${ENV_FILE}.bak
  if [[ ! -f $ENV_FILE || -L $ENV_FILE || -L $saved ]] || ! cp -p "$ENV_FILE" "$saved"; then
    fail "无法备份配置"; pause; return
  fi
  export PLAYBACK_MODE=$mode
  if sed -i '/^PLAYBACK_MODE=/d' "$ENV_FILE" &&
     printf '\nPLAYBACK_MODE=%s\n' "$mode" >> "$ENV_FILE" && apply_playback; then
    ok "播放模式已切换为 $mode"
  else
    export PLAYBACK_MODE=$old
    warn "切换失败，正在恢复原配置"
    cp -p "$saved" "$ENV_FILE" && apply_playback && ok "已恢复" || fail "恢复失败，请检查 $saved"
  fi
  pause
}

submenu_service() {
  while true; do
    menu_header "服务管理"
    echo "  1) 立即热重载配置和 Token（零中断）"
    echo "  2) 重启服务"
    echo "  3) 改对外端口（带占用检查）"
    echo "  4) 改内存微缓存上限"
    local last=5
    if router_tools; then
      echo "  5) OpenWrt 网桥检测与防火墙指引"
      last=6
    fi
    echo "  $last) 播放模式（当前 ${PLAYBACK_MODE:-balanced}）"
    zero_option 返回主菜单
    ask o "请选择 [0-$last]: " || return
    case "$o" in
      1) reload_menu ;;
      2) restart_service_menu ;;
      3) change_port_menu ;;
      4) change_cache_menu ;;
      "$last") playback_menu ;;
      5) sh "$DOCKER_DIR/scripts/setup.sh" --network-check; pause ;;
      0) return ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}


backup_menu() (
  set -eo pipefail
  umask 077
  local base choice index snapshot selected staging answer
  base=$(dirname "$CONFIG_DIR")
  [[ -d $TOKEN_DIR && ! -L $TOKEN_DIR && ! -L $CONFIG_DIR && -f $CHANNELS_CONF ]] ||
    { fail "请确认频道文件和用户目录"; exit 1; }
  menu_header "备份与恢复"
  printf '  %s\n' '1) 备份频道和用户' '2) 恢复频道和用户'
  zero_option 返回主菜单
  ask choice "请选择 [0-2]: " required || exit 130
  case $choice in
    1) ;;
    2)
      menu_header "备份与恢复 / 选择备份"
      local snapshots=()
      for item in "$base"/.prism-snapshot.?????? "$base"/.prism-backup.??????; do
        [[ -f $item/config/channels.conf && -d $item/config/tokens && ! -L $item ]] || continue
        snapshots+=("$item")
        printf '%d  %s\n' "${#snapshots[@]}" "$item"
      done
      (( ${#snapshots[@]} )) || { warn "未找到备份"; return 0; }
      ask index "备份序号 [回车或 0 返回]: " required || exit 130
      [[ $index =~ ^[1-9][0-9]{0,4}$ ]] && (( index <= ${#snapshots[@]} )) || return 1
      selected=${snapshots[index-1]}/config
      ask answer "将恢复频道和所有用户，当前配置会先备份。输入 RESTORE，回车取消: " || exit 130
      [[ $answer == RESTORE ]] || exit 130 ;;
    *) exit 130 ;;
  esac
  mkdir "$base/.prism-maintenance" || return 1
  trap 'rmdir "$base/.prism-maintenance"' EXIT
  snapshot=$(mktemp -d "$base/.prism-snapshot.XXXXXX")
  mkdir "$snapshot/config"
  cp -a "$CHANNELS_CONF" "$TOKEN_DIR" "$snapshot/config/"
  echo "已备份至 $snapshot"
  [[ $choice == 2 ]] || return 0
  staging=$(mktemp -d "$CONFIG_DIR/.restore.XXXXXX")
  trap 'rm -rf -- "$staging"; rmdir "$base/.prism-maintenance"' EXIT
  cp -a "$selected/channels.conf" "$selected/tokens" "$staging/"
  [[ ! -L $staging/channels.conf && ! -L $staging/tokens && -s $staging/tokens/main.txt ]] || return 1
  mv "$TOKEN_DIR" "$staging/previous"
  if mv "$staging/tokens" "$TOKEN_DIR" && mv "$staging/channels.conf" "$CHANNELS_CONF" && prism_cli reload; then
    ok "恢复完成，请刷新订阅"
  else
    if [[ -d $TOKEN_DIR ]]; then mv "$TOKEN_DIR" "$staging/rejected"; fi
    mv "$staging/previous" "$TOKEN_DIR"
    cp -p "$snapshot/config/channels.conf" "$CHANNELS_CONF"
    prism_cli reload || true
    fail "恢复失败，已回退"
    exit 1
  fi
)

shortcut=/usr/local/bin/$menu_command
if [[ :$PATH: != *:/usr/local/bin:* && :$PATH: == *:/usr/bin:* ]]; then
  shortcut=/usr/bin/$menu_command
fi
old_shortcut=/usr/local/bin/hls-prism-menu

shortcut_ready() {
  local resolved
  resolved=$(command -v "$menu_command") || return 1
  [[ -x $resolved && $resolved -ef $1 ]] && command -v bash >/dev/null
}

install_shortcut() {
  local target=$1
  [[ -f $target && $EUID == 0 ]] || return 1
  if [[ -e $shortcut || -L $shortcut ]]; then
    [[ $shortcut -ef $target ]] || { fail "$shortcut 已被其他安装使用"; return 1; }
  else
    mkdir -p "${shortcut%/*}" || return 1
    ln -s "$target" "$shortcut" || return 1
  fi
  chmod 755 "$target" || return 1
  hash -r
  shortcut_ready "$target" || { warn "快捷命令不可用，请运行 bash $target"; return 1; }
  if [[ -L $old_shortcut && $old_shortcut -ef $target ]]; then
    rm -f "$old_shortcut"
  fi
  ok "管理命令：$menu_command"
}

uninstall_menu() {
  local choice
  menu_header "卸载软件"
  echo "  1) 卸载服务，保留项目、配置和用户"
  echo "  2) 彻底卸载，删除整个项目目录及用户数据"
  echo "  3) 检查并清理已移除服务的残留"
  zero_option 返回
  ask choice "请选择: " || return
  case $choice in
    3)
      purge_leftovers
      local result=$?
      [[ -d $project ]] || exit "$result"
      pause
      return "$result" ;;
    1) maintenance_menu remove ;;
    2) maintenance_menu purge ;;
  esac
}

# Maintenance runs in a subshell so a failed operation cannot fall through.
prism_compose() {
  (cd "$DOCKER_DIR" && "${compose_cmd[@]}" "$@")
}

check_service() {
  local attempt
  for attempt in {1..10}; do
    sleep 1
    if svc_running && prism_cli stats --json 2>/dev/null | grep -q '"channels"'; then
      return 0
    fi
  done
  return 1
}

maintain_prism() (
  set -eo pipefail
  umask 077
  action=$1
  binary=/usr/local/bin/hls-prism
  unit=/etc/systemd/system/hls-prism.service
  init=/etc/init.d/hls-prism
  if [[ $BACKEND == docker ]]; then
    select_compose || exit 1
    base=$DOCKER_DIR
    menu=$base/scripts/menu.sh
    cid=$(prism_compose ps -a -q hls-prism)
    [[ -n $cid ]] || { fail "容器不存在，请选 7 → 3 检查残留"; exit 1; }
    [[ $(docker inspect -f '{{.Id}}' "$cid") == "$(docker inspect -f '{{.Id}}' "$CONTAINER")" ]] ||
      { fail "请从原 Compose 项目目录操作对应容器"; exit 1; }
    container_id=$(docker inspect -f '{{.Id}}' "$cid")
    mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/config"}}{{.Source}}{{end}}{{end}}' "$cid")
    [[ $mount == "$(cd "$CONFIG_DIR" && pwd -P)" ]] || { fail "配置挂载路径不匹配"; exit 1; }
  else
    base=$INSTALL_DIR
    menu=$base/menu.sh
    if [[ -f $base/scripts/menu.sh && ( ! -f $menu || $shortcut -ef $base/scripts/menu.sh || $old_shortcut -ef $base/scripts/menu.sh ) ]]; then
      menu=$base/scripts/menu.sh
    fi
    binary=${PRISM_BIN:-$binary}
    [[ $EUID == 0 && -x $binary && -f $ENV_FILE && -f $menu ]] ||
      { fail "裸机安装不完整，请以 root 选择 7 → 3 检查残留"; exit 1; }
    if [[ -f $unit && -d /run/systemd/system ]]; then
      grep -Fqx "ExecStart=$binary serve" "$unit" || exit 1
      grep -Fqx "EnvironmentFile=$ENV_FILE" "$unit" || exit 1
      manager=systemd
    elif [[ -x $init ]] && grep -Fq "$binary" "$init" && grep -Fq "$ENV_FILE" "$init"; then
      manager=procd
    else
      fail "未找到匹配的服务文件，请选 7 → 3 检查残留"; exit 1
    fi
  fi
  echo "当前实例 $BACKEND  $base"
  repo=""
  if [[ -e $base/.git && -f $base/scripts/menu.sh ]]; then
    repo=$base
  elif [[ -n ${project:-} && -e $project/.git && -f $project/scripts/menu.sh && -f $project/go.mod ]] &&
       grep -qx 'module github.com/jason-vr3/hls-prism' "$project/go.mod"; then
    repo=$project
  fi
  if [[ $action == upgrade && -L $menu ]]; then
    [[ -n $repo && $menu -ef $repo/scripts/menu.sh ]] ||
      { fail "菜单链接目标与项目不一致，请核实"; exit 1; }
    menu=$repo/scripts/menu.sh
  fi
  if [[ $action == purge ]]; then
    plan_purge
    offer_cleanup_guide
    warn "同时移除服务和快捷命令。目录外备份不会删除，交互卸载后可逐个确认清理闲置的官方镜像。"
    ask answer "输入 DELETE ALL 永久清除上述数据: " || exit 130
    [[ $answer == 'DELETE ALL' ]] || exit 2
  elif [[ $action == remove ]]; then
    warn "将停止播放并删除服务程序或 Compose 容器。保留配置、备份及 Docker 镜像。"
    ask answer "输入 DELETE 确认卸载，其他输入取消: " || exit 130
    [[ $answer == DELETE ]] || exit 2
  else
    if [[ -n $repo ]]; then
      echo "同步官方 Git 项目 $repo（仅快进）"
      git -C "$repo" status --short --branch --untracked-files=no
      [[ $(git -C "$repo" branch --show-current) == main ]] ||
        { fail "仅支持自动同步 main 分支"; exit 1; }
      [[ -z $(git -C "$repo" status --porcelain --untracked-files=no | sed '/^ D config\/channels\.example\.m3u$/d') ]] ||
        { fail "检测到本地修改，请先保存并处理差异"; exit 1; }
    fi
    prism_cli version
    ask answer "升级到 GitHub 最新正式版，播放会短暂中断。输入 YES 继续: " || exit 130
    [[ $answer == YES ]] || exit 2
  fi

  lock=$base/.prism-maintenance
  mkdir "$lock" || { fail "已有维护任务，请检查 $lock"; exit 1; }
  trap 'rmdir "$lock"' EXIT
  if [[ $action == remove || $action == purge ]]; then
    if [[ $BACKEND == docker ]]; then
      if [[ $action == purge ]]; then
        prism_compose down
      else
        prism_compose rm -sf hls-prism
      fi
    else
      if [[ $manager == systemd ]]; then
        systemctl disable --now hls-prism.service
        rm -f "$unit"
        systemctl daemon-reload
      else
        "$init" stop
        "$init" disable
        rm -f "$init"
      fi
      if [[ $(readlink /usr/local/bin/hls-prism || true) == "$binary" ]]; then
        rm -f /usr/local/bin/hls-prism
      fi
      rm -f "$binary"
      if [[ $menu == "$base/menu.sh" ]]; then rm -f "$menu"; fi
    fi
    for link in /usr/local/bin/hls-menu /usr/bin/hls-menu /usr/local/bin/hls-docker-menu /usr/bin/hls-docker-menu "$old_shortcut"; do
      if [[ -L $link && $(readlink "$link") == "$menu" ]]; then rm -f "$link"; fi
    done
    if [[ $action == purge ]]; then
      trap - EXIT
      remove_trees || { fail "目录未全部删除，请检查权限或挂载"; exit 1; }
      ok "项目目录已移除，请核对复查结果，重装前执行 cd /root"
    else
      report_removal "$base"
      ok "卸载完成，配置已保留"
    fi
    exit 0
  fi

  work=$(mktemp -d "$base/.prism-upgrade.XXXXXX")
  trap 'rm -rf -- "$work"; rmdir "$lock"' EXIT
  download() {
    curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 12 --max-time 240 "$url/$1" -o "$work/$1"
  }
  verified() {
    download "$1"
    local expected actual
    expected=$(awk -v name="$1" '$2==name || $2=="*"name {print $1}' "$work/checksums.txt")
    actual=$(sha256sum "$work/$1")
    [[ ${actual%% *} == "$expected" ]] || { fail "$1 SHA256 校验失败"; exit 1; }
  }
  url=https://github.com/jason-vr3/hls-prism/releases/latest/download
  download checksums.txt
  verified menu.sh
  verified version.txt
  release=$(cat "$work/version.txt")
  [[ $release =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
  bash -n "$work/menu.sh"
  if [[ -n $repo ]]; then
    git -C "$repo" fetch --no-tags https://github.com/jason-vr3/hls-prism.git "refs/tags/$release"
    target=$(git -C "$repo" rev-parse 'FETCH_HEAD^{commit}')
    git -C "$repo" merge-base --is-ancestor HEAD "$target" ||
      { fail "本地历史无法快进，已停止升级"; exit 1; }
    [[ $(git -C "$repo" rev-parse "$target:scripts/menu.sh") == "$(git -C "$repo" hash-object "$work/menu.sh")" ]] ||
      { fail "发布菜单与 Git 标签不一致"; exit 1; }
  fi
  if [[ $BACKEND == docker ]]; then
    image=ghcr.io/jason-vr3/hls-prism:latest
    [[ $(docker inspect -f '{{.Config.Image}}' "$cid") == "$image" ]] ||
      { fail "自定义镜像请按原部署方式更新"; exit 1; }
    old=$(docker inspect -f '{{.Image}}' "$cid")
    tagged=ghcr.io/jason-vr3/hls-prism:$release
    docker pull "$tagged"
  else
    case $(uname -m) in
      x86_64|amd64) arch=amd64 ;;
      aarch64|arm64) arch=arm64 ;;
      armv7*|armhf) arch=armv7 ;;
      mipsel|mipsle) arch=mipsle ;;
      *) fail "不支持此架构"; exit 1 ;;
    esac
    asset=hls-prism-linux-$arch
    verified "$asset"
    chmod 755 "$work/$asset"
    "$work/$asset" version
  fi

  backup=$(mktemp -d "$base/.prism-backup.XXXXXX")
  echo "备份目录 $backup"
  cp -a "$CONFIG_DIR" "$backup/config"
  if [[ -f $ENV_FILE ]]; then cp -p "$ENV_FILE" "$backup/"; fi
  cp -p "$menu" "$backup/menu.sh"
  if [[ -n $repo ]]; then git -C "$repo" rev-parse HEAD > "$backup/previous-commit"; fi
  replace_file() {
    local tmp
    tmp=$(mktemp "$2.new.XXXXXX") || return 1
    if cp "$1" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$2"; then return 0; fi
    rm -f "$tmp"
    return 1
  }
  if [[ $BACKEND == docker ]]; then
    cp -p "$base/docker-compose.yml" "$backup/"
    docker tag "$old" hls-prism:rollback
    docker tag "$tagged" "$image"
    restart=(prism_compose up -d --no-build --no-deps --force-recreate hls-prism)
    if [[ ${compose_cmd[0]} == docker ]] && prism_compose up --help | grep -q -- '--pull'; then
      restart=(prism_compose up -d --no-build --pull never --no-deps --force-recreate hls-prism)
    fi
  else
    cp -p "$binary" "$backup/hls-prism"
    restart=(svc_restart)
  fi
  rollback() {
    warn "升级未完成，正在恢复旧版本"
    if [[ -z $repo || $menu != "$repo/scripts/menu.sh" ]]; then
      replace_file "$backup/menu.sh" "$menu" || warn "菜单恢复失败"
    fi
    if [[ $BACKEND == docker ]]; then
      docker tag "$old" "$image" || return 1
    else
      replace_file "$backup/hls-prism" "$binary" || return 1
    fi
    "${restart[@]}" && check_service
  }
  trap 'trap - INT TERM; rollback || fail "自动恢复失败，请检查 $backup"; exit 1' INT TERM
  if [[ $BACKEND != docker ]]; then replace_file "$work/$asset" "$binary"; fi
  finish_upgrade() {
    if [[ -z $repo || $menu != "$repo/scripts/menu.sh" ]]; then
      replace_file "$work/menu.sh" "$menu" || return 1
    fi
    if [[ -n $repo ]]; then
      git -C "$repo" merge --ff-only --no-overwrite-ignore "$target" || return 1
    fi
  }
  if "${restart[@]}" && check_service && [[ $(prism_cli version) == "hls-prism $release" ]] && finish_upgrade; then
    trap - INT TERM
    install_shortcut "$menu" || warn "快捷命令未注册，请使用 bash $menu"
    ok "升级完成，请重新打开菜单"
    touch "$backup/.prism-complete"
    # Rotate only successful backups created by this menu.
    count=0
    while IFS= read -r previous; do
      [[ $previous == "$base"/.prism-backup.?????? && ! -L $previous && -f $previous/.prism-complete ]] || continue
      count=$((count+1))
      if (( count > 3 )); then rm -rf -- "$previous"; fi
    done < <(ls -dt "$base"/.prism-backup.?????? 2>/dev/null)
    prism_cli version
  else
    trap - INT TERM
    rollback || fail "自动恢复失败，请检查 $backup"
    exit 1
  fi
)

maintenance_menu() {
  [[ $1 != upgrade ]] || menu_header "升级软件"
  dialog maintain_prism "$1"
  local result=$?
  case $result in
    0) exit 0 ;;
    2|130) return "$result" ;;
    *) fail "维护失败，请检查上方提示" ;;
  esac
  pause
  return "$result"
}

# ---------- 实时主菜单 ----------
# Keep interface samples across screens, even during direct --uninstall.
IFACE=$(ip route 2>/dev/null | awk '/default/{print $5; exit}')
IFACE=${IFACE:-eth0}
prev="" rx_prev=0 tx_prev=0
status_panel() {
  local now rx_cur tx_cur rx_mbps tx_mbps mode summary channels users viewers used limit
  mode="Baremetal / systemd"
  [[ -d /run/systemd/system ]] || mode="Baremetal / init.d"
  [[ $BACKEND == docker ]] && mode="Docker / Compose"
  read -r now _ < /proc/uptime
  rx_mbps=-- tx_mbps=--
  if read -r rx_cur tx_cur < <(read_iface_bytes "$IFACE"); then
    if [[ -n $prev ]]; then
      read -r rx_mbps tx_mbps < <(awk -v t="$now" -v p="$prev" -v r="$rx_cur" -v a="$rx_prev" -v x="$tx_cur" -v b="$tx_prev" '
        BEGIN { if(t<=p || r<a || x<b) print "-- --"
                else printf "%.2f %.2f\n", (r-a)*8e-6/(t-p), (x-b)*8e-6/(t-p) }')
    fi
    prev=$now rx_prev=$rx_cur tx_prev=$tx_cur
  fi
  local load1 mem_info cpu_line st_txt cpu_pct
  load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "-")
  mem_info=$(memory_usage 2>/dev/null || echo "--")
  sample_cpu
  cpu_line="  CPU: $cpu_pct% (load $load1)  ·  内存: $mem_info"
  channels=-- users=-- viewers=-- used=-- limit=$CACHE_MB
  if svc_running; then
    if summary=$(menu_stats 2>/dev/null) &&
       [[ $summary =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9.]+\ [0-9]+$ ]]; then
      read -r channels users viewers used limit <<< "$summary"
      st_txt="${C_GREEN}● 正常运行${C_RESET}"
    else
      st_txt="● 运行中（统计不可用）"
    fi
  else
    st_txt="${C_RED}● 已停止${C_RESET}"
  fi

  clear 2>/dev/null || true
  echo -e "${C_BOLD}━━━━ HLS-Prism v2.6.1 · ${menu_command} ━━━━${C_RESET}"
  echo -e " 运行状态：$st_txt    服务端口：$RELAY_PORT"
  echo " 安装方式：$mode"
  echo " 频道数量：$channels    用户数量：$users    在线人数：$viewers（近 5 分钟）"
  echo " 内存缓存：$used / $limit MB"
  echo " 实时下载：$rx_mbps Mbps    实时上传：$tx_mbps Mbps（$IFACE）"
  echo "$cpu_line"
  echo " 配置目录：$CONFIG_DIR"
  echo " ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

main_menu() {
  local hp T
  while true; do
    status_panel
    hp=$(host_port_str)
    T=$(main_token)
    printf '  %s\n' '1) 状态监控' '2) 频道管理' '3) 用户管理' '4) 服务设置' \
      '5) 清晰度与订阅' '6) 升级软件' '7) 卸载软件' '8) 备份与恢复'
    zero_option 退出
    echo "  ──────────────────────────────"
    if [[ -n $T ]]; then printf ' 主用户订阅地址：main\nhttp://%s/%s/playlist.m3u\n' "$hp" "$T"; else echo " 主用户订阅地址：main 未配置"; fi
    printf '按数字选择 · 每 2 秒刷新，请选择 [0-8]:'

    opt=""
    if read -t 2 -n 1 -s opt 2>/dev/null; then
      echo ""
      case "$opt" in
        1) submenu_status ;;
        2) submenu_channel ;;
        3) submenu_token ;;
        4) submenu_service ;;
        5) profiles_menu ;;
        6) maintenance_menu upgrade ;;
        7) uninstall_menu ;;
        8) run_form backup_menu ;;
        0) exit 0 ;;
        *) ;;
      esac
    else
      rc=$?
      if [ "$rc" -gt 128 ]; then continue; fi
      echo ""; echo "输入已关闭，退出"; exit 0
    fi
  done
}

if [[ $BACKEND == baremetal && -f $INSTALL_DIR/menu.sh && ! -f $INSTALL_DIR/scripts/menu.sh ]]; then
  command_target=$INSTALL_DIR/menu.sh
else
  command_target=$project/scripts/menu.sh
fi
case ${1:-} in
  --uninstall) uninstall_menu; exit ;;
  --install-command) install_shortcut "$command_target"; exit ;;
esac
if [[ $EUID == 0 ]] && { ! shortcut_ready "$command_target" || [[ -L $old_shortcut ]]; }; then
  if [[ $SCRIPT_DIR == "$project/scripts" || ( $BACKEND == baremetal && $SCRIPT_DIR == "$INSTALL_DIR" ) ]]; then
    install_shortcut "$command_target" || true
  fi
fi
menu_hint() {
  [[ -f $command_target && -f $ENV_FILE ]] || return 0
  if shortcut_ready "$command_target"; then
    echo "再次进入管理菜单：$menu_command"
  else
    printf '再次进入管理菜单：bash %q\n' "$command_target"
  fi
}
trap menu_hint EXIT
main_menu
