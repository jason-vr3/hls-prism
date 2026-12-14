#!/usr/bin/env bash
# Exercise the release entry point without installing anything on the runner.
set -euo pipefail
cd "$(dirname "$0")/.."
sh -n scripts/setup.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/system"
export PATH="$work/bin:$PATH" FIXTURE="$work"
sed -e "s|/root/hls-prism|$work/project|g" -e "s|/usr/local/bin|$work/bin|g" \
    -e "s|project_fs=/root|project_fs=$work|g" -e "s|/usr/bin|$work/sysbin|g" -e "s|/run/systemd/system|$work/system|g" -e "s|/etc/|$work/etc/|g" \
    -e 's/$(id -u)/0/g' -e 's| </dev/tty||' scripts/setup.sh > "$work/setup.sh"
cat > "$work/bin/git" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = --exec-path ]; then echo "$FIXTURE/bin"; exit 0; fi
[ "$1" = clone ]
case "$3" in "$FIXTURE/project"|"$FIXTURE/project-docker") ;; *) exit 1 ;; esac
mkdir "$3/config" "$3/scripts"
cp .env.example docker-compose.bridge.yml "$3/"
cp config/channels.example.conf "$3/config/"
printf 'echo "$RELAY_HOST:$RELAY_PORT:$CACHE_MB" > "$FIXTURE/native"\n' > "$3/scripts/install.sh"
printf 'echo "$PRISM_BACKEND $1" > "$FIXTURE/shortcut"\n' > "$3/scripts/menu.sh"
EOF
cat > "$work/bin/docker" <<'EOF'
#!/bin/sh
case "$*" in
  'info --format {{.DockerRootDir}}') echo "$FIXTURE" ;;
  'compose version') [ -z "${NO_PLUGIN:-}" ] || [ -e "$FIXTURE/plugin" ] ;;
  'network ls -q --no-trunc') if [ -n "${BRIDGE_TAKEN:-}" ]; then echo occupied; fi ;;
  'network inspect '*) echo "bridge unrelated br-hls-prism" ;;
  'compose pull') [ "$COMPOSE_FILE" = docker-compose.yml:docker-compose.bridge.yml ] ;;
  'ps -a --format {{.Names}}') [ -z "${DAEMON_OFF:-}" ] || exit 1; echo "${CONFLICT:-other}" ;;
  'compose up -d --no-build') [ -z "${FAIL_UP:-}" ] ;;
  'compose exec -T hls-prism hls-prism stats --json') echo '{"channels":0}' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/"*
# Simulate get.docker.com without host Docker, network or package installation.
(
  mkdir -p "$work/isolated" "$work/etc"
  echo ID=ubuntu > "$work/etc/os-release"
  for tool in sh bash sha256sum grep awk cp cat mktemp rm uname sed tr; do
    ln -s "$(command -v "$tool")" "$work/isolated/$tool"
  done
  mv "$work/bin/docker" "$work/client"
  cat > "$work/isolated/curl" <<'EOF'
#!/bin/sh
set -eu
[ "$6" = https://get.docker.com ]
[ "$7" = -o ]
echo download >> "$FIXTURE/downloads"
[ -z "${DOWNLOAD_FAIL:-}" ] || exit 1
cat > "$8" <<'SCRIPT'
[ "$*" = "--channel stable" ] || exit 1
cp "$FIXTURE/client" "$FIXTURE/bin/docker"
SCRIPT
EOF
  printf '#!/bin/sh\necho "$*" >> "$FIXTURE/service"\n' > "$work/isolated/systemctl"
  chmod +x "$work/isolated/curl" "$work/isolated/systemctl"
  export PATH="$work/isolated:$work/bin"
  trap 'if [[ -f "$work/log" ]]; then cat "$work/log"; fi' ERR
  printf '2\n\n4\n\n3\n\n9\n\n0\n' | sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '尚未安装 HLS-Prism（Docker）' "$work/log"
  grep -q '尚未安装 HLS-Prism（裸机）' "$work/log"
  grep -q '无效选项' "$work/log"
  test "$(grep -c '按回车返回主菜单' "$work/log")" = 4
  test "$(grep -c '请选择 ' "$work/log")" = 5
  test ! -e "$work/project"
  printf '2\n\n5\nn\n\n0\n' | sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '返回主菜单选 5' "$work/log"
  grep -q '已取消' "$work/log"
  test ! -e "$work/downloads"
  : > "$work/etc/openwrt_release"
  printf '2\n\n5\n\n0\n' | sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q 'OpenWrt' "$work/log"
  test ! -e "$work/downloads"
  rm "$work/etc/openwrt_release"
  printf '5\ny\n\n0\n' | DOWNLOAD_FAIL=1 sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '下载 Docker 官方脚本失败' "$work/log"
  printf '2\n\n5\ny\n\n5\n\n0\n' | sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '已就绪' "$work/log"
  grep -q '不重复安装' "$work/log"
  grep -Fxq 'start docker' "$work/service"
  printf '2\n\n0\n' | NO_PLUGIN=1 sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '缺少 Compose' "$work/log"
  printf '2\n\n0\n' | DAEMON_OFF=1 sh "$work/setup.sh" > "$work/log" 2>&1
  grep -q '无法连接 Docker' "$work/log"
  test ! -d "$work/project-docker"
)
if printf '1\nhost;bad\n\n' | sh "$work/setup.sh"; then exit 1; fi
if printf '1\nhost\n19090\n' | sh "$work/setup.sh"; then exit 1; fi
if printf '2\n' | CONFLICT=hls-prism sh "$work/setup.sh"; then exit 1; fi
test ! -e "$work/project"
if printf '2\n' | BRIDGE_TAKEN=1 sh "$work/setup.sh" > "$work/blocked" 2>&1; then exit 1; fi
grep -q '固定网桥已被占用' "$work/blocked"
test ! -d "$work/project-docker"
printf '1\ntv.example.com\n\n' | sh "$work/setup.sh"
grep -Fxq 'tv.example.com:8080:128' "$work/native"
if sh "$work/setup.sh" </dev/null; then exit 1; fi
echo RELAY_PORT=8080 > "$work/project/prism.env"
touch "$work/bin/hls-menu"
if printf '2\nexample.org\n8080\n' | sh "$work/setup.sh"; then exit 1; fi
test ! -d "$work/project-docker"
mkdir -p "$work/etc"
touch "$work/etc/openwrt_release"
# Exercise approval, package failure and service startup with no host package tools.
(
  mkdir -p "$work/tools" "$work/etc/init.d" "$work/etc/apk"
  for tool in sh grep awk cat sed tr uname df; do
    ln -s "$(command -v "$tool")" "$work/tools/$tool"
  done
  cat > "$work/tools/pkg" <<'EOF'
#!/bin/sh
echo "$*" >> "$FIXTURE/pkg-log"
case "$*" in
  update) exit 0 ;;
  '--noaction install '*|'add --simulate '*) [ -z "${FAIL_PLAN:-}" ] ;;
  'install '*|'add '*) exit 0 ;;
  *) exit 42 ;;
esac
EOF
  chmod +x "$work/tools/pkg"
  export PATH="$work/tools"
  trap 'cat "$work/ow.log"' ERR
  for pm in opkg apk; do
    /bin/ln -s pkg "$work/tools/$pm"
    printf '6\n1\n\n2\nn\n\n3\nn\n\n0\n0\n' | sh "$work/setup.sh" > "$work/ow.log"
    grep -Eq "·[[:space:]]+$pm$" "$work/ow.log"
    test ! -e "$work/pkg-log"
    printf '6\n3\ny\n\n0\n0\n' | FAIL_PLAN=1 sh "$work/setup.sh" > "$work/ow.log"
    test "$(grep -c . "$work/pkg-log")" = 2
    printf '6\n2\ny\n\n3\ny\n\n0\n0\n' | sh "$work/setup.sh" > "$work/ow.log"
    grep -Eq '^(install|add) bash curl .*git-http ca-bundle$' "$work/pkg-log"
    grep -Eq '^(install|add) docker dockerd docker-compose$' "$work/pkg-log"
    /bin/rm "$work/tools/$pm" "$work/pkg-log"
  done
  printf '#!/bin/sh\necho "$*" >> "$FIXTURE/starts"\n' > "$work/etc/init.d/dockerd"
  printf '#!/bin/sh\ntest -f "$FIXTURE/starts"\n' > "$work/tools/docker"
  /bin/chmod +x "$work/tools/docker" "$work/etc/init.d/dockerd"
  printf '6\n4\nn\n\n0\n0\n' | sh "$work/setup.sh" > "$work/ow.log"
  test ! -e "$work/starts"
  printf '6\n4\ny\n\n4\n\n0\n0\n' | sh "$work/setup.sh" > "$work/ow.log"
  test "$(cat "$work/starts")" = start
  grep -q '无需重启' "$work/ow.log"
)
mkdir -p "$work/etc/ssl"
echo fixture > "$work/etc/ssl/cert.pem"
ln -s "$work/bin/git" "$work/bin/git-remote-https"
printf '#!/bin/sh\nunset NO_PLUGIN\nexec docker compose "$@"\n' > "$work/bin/docker-compose"
chmod +x "$work/bin/docker-compose"
printf '2\n192.168.1.1\n65444\n' | NO_PLUGIN=1 sh "$work/setup.sh"
grep -Fxq 'RELAY_HOST=192.168.1.1' "$work/project-docker/.env"
grep -Fxq 'RELAY_PORT=65444' "$work/project-docker/.env"
grep -Fxq 'CACHE_MB=32' "$work/project-docker/.env"
grep -Fxq 'docker --install-command' "$work/shortcut"
grep -Fxq 'COMPOSE_FILE=docker-compose.yml:docker-compose.bridge.yml' "$work/project-docker/.env"
grep -Fxq 'PRISM_CONTAINER=hls-prism-docker' "$work/project-docker/.env"
test -f "$work/project/prism.env"
rm "$work/bin/hls-menu" "$work/project/prism.env"
cd "$work/project"
printf 'tv.example.com\n64444\n' | sh "$work/setup.sh" native
grep -Fxq 'tv.example.com:64444:32' "$work/native"
cd "$work/project-docker"
rm "$work/shortcut" .env config/channels.conf
if printf '192.168.1.1\n\n' | FAIL_UP=1 sh "$work/setup.sh" docker; then exit 1; fi
test ! -e "$work/shortcut"
grep -Fxq 'RELAY_PORT=8081' .env
if sh "$work/setup.sh" docker </dev/null; then exit 1; fi
echo 'Installation wizard checks passed'
