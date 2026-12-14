#!/usr/bin/env bash
# Exercise the real install/menu entry points against a disposable service tree.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TERM=xterm
project=$work/project
mkdir -p "$project/scripts" "$project/config" "$work/units" "$work/bin" "$work/release"
export PATH="$work/bin:$PATH"
cp go.mod "$project/"
cp config/channels.example.{conf,m3u} "$project/config/"
# Keep every service path inside this fixture, including command shortcuts.
sed -e "s|/root/hls-prism|$project|g" -e "s|/opt/hls-prism|$work/legacy|g" -e "s|/usr/local/bin|$work/bin|g" -e "s|/usr/bin|$work/sysbin|g" -e "s|/etc/systemd/system|$work/units|g" \
    -e "s|/run/systemd/system|$work/units|g" -e "s|/etc/init.d|$work/init|g" \
    -e 's/$(id -u)/0/g' scripts/install.sh > "$project/scripts/install.sh"
sed -e "s|/root/hls-prism|$project|g" -e "s|/opt/hls-prism|$work/legacy|g" -e "s|/usr/local/bin|$work/bin|g" -e "s|/usr/bin|$work/sysbin|g" -e "s|/etc/systemd/system|$work/units|g" \
    -e "s|/run/systemd/system|$work/units|g" -e "s|/etc/init.d|$work/init|g" \
    -e 's/\$EUID == 0/1 == 1/g' -e "s|https://github.com/jason-vr3/hls-prism.git|$work/upstream|g" \
    scripts/menu.sh > "$project/scripts/menu.sh"
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
if [[ $* == *ifconfig.me* ]]; then echo 127.0.0.1; exit; fi
if [[ $* == *'/keep/playlist.m3u'* ]]; then echo '#EXTM3U'; exit; fi
cp "$FIXTURE/release/$(basename "${!#}")" "${!#}"
EOF
export FIXTURE=$work
(
  printf 'MemTotal: 7720160 kB\nMemAvailable: 6691924 kB\n' > "$work/mem"
  printf 'cpu  125 0 0 175 0 0 0 0 90 0\n' > "$work/stat"
  source <(sed -n '/^memory_usage()/,/^menu_stats()/p' scripts/menu.sh |
    sed -e '$d' -e "s|/proc/meminfo|$work/mem|g" -e "s|/proc/stat|$work/stat|g")
  [[ $(memory_usage) == '1004/7539 MB' ]]
  cpu_total=200 cpu_idle=100
  sample_cpu
  [[ $cpu_pct == 25.0 ]]
  sample_cpu
  [[ $cpu_pct == -- ]]
)
printf '#!/bin/sh\nexit 0\n' > "$work/bin/systemctl"
cat > "$project/hls-prism" <<'EOF'
#!/bin/sh
case $1 in
  import|export) exec "$FIXTURE/importer" "$@" ;;
  version) echo "hls-prism v2.5.3" ;;
  stats)
    if [ -n "$LEGACY_STATS" ]; then
      [ "$2" != --menu ] || exit 2
      echo '运行时长: 1h | 源频道: 7 | 输出流: 9 | Token 用户: 2 | Loading: off'
      echo '内存缓存: 1.25 / 32 MB (2 项)'
      echo '--- 各用户流量与在线状态 (近 5 分钟) ---'
      echo '  main 在线: 2 并发: 0'
      echo '  sub 在线: 1 并发: 1'
      echo '--- 各频道在线状态 (近 5 分钟) ---'
      echo '  ch1 在线: 3 流量: 1'
      exit
    fi
    if [ "$2" = --menu ]; then [ -z "$NO_STATS" ] || exit 1; echo "5 3 2 32.6 128"; exit; fi; echo '{"channels":1}' ;;
esac
EOF
chmod +x "$work/bin/"* "$project/hls-prism" "$project/scripts/menu.sh"
cp "$project/scripts/menu.sh" "$work/release/"
cp "$project/hls-prism" "$work/release/hls-prism-linux-amd64"
echo v2.5.3 > "$work/release/version.txt"
(cd "$work/release" && sha256sum menu.sh hls-prism-* version.txt > checksums.txt)
git init -q -b main "$project"
git -C "$project" add scripts go.mod config/channels.example.m3u
git -C "$project" -c user.name=test -c user.email=test@example.org commit -qm baseline
git clone -q "$project" "$work/upstream"
echo updated > "$work/upstream/updated"
git -C "$work/upstream" add updated
git -C "$work/upstream" -c user.name=test -c user.email=test@example.org commit -qm release
git -C "$work/upstream" tag v2.5.3
for invalid in 'hls-menu # menu' 0 65536 19090; do
  if RELAY_PORT="$invalid" sh "$project/scripts/install.sh" </dev/null; then exit 1; fi
  test ! -e "$project/prism.env"
done
printf 'hls-menu # menu\n' | sh "$project/scripts/install.sh"
grep -qx 'RELAY_PORT=8080' "$project/prism.env"
grep -qx 'LISTEN_ADDR=:8080' "$project/prism.env"
[[ $work/bin/hls-prism -ef $project/hls-prism && $work/bin/hls-menu -ef $project/scripts/menu.sh ]]
[[ ! -e $project/menu.sh ]]
echo keep > "$project/config/tokens/main.txt"
printf '0' | "$work/bin/hls-menu" > "$work/log"
grep -q '频道数量：5.*用户数量：3.*在线人数：2' "$work/log"
grep -q '内存缓存：32.6 / 128 MB' "$work/log"
grep -q '主用户订阅地址：main' "$work/log"
grep -q '/keep/playlist.m3u' "$work/log"
cp "$project/config/channels.conf" "$work/initial"
python3 - "$work/bin/hls-menu" <<'PY'
import os, pty, select, sys, time, termios, fcntl, struct
pid, fd = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
    os.execv(sys.argv[1], [sys.argv[1]])
def step(prompt, response):
    end = time.monotonic() + 12
    output = b""
    while prompt.encode() not in output:
        if not select.select([fd], [], [], max(0, end-time.monotonic()))[0]:
            raise RuntimeError((prompt, output[-500:], termios.tcgetattr(fd)[:4]))
        output += os.read(fd, 8192)
    os.write(fd, response.encode())
step("按数字选择", "2")
for cancel in ("\x03", "\n", "0\n", ":q\n"):
    step("请选择 [0-9]", "5\n")
    step("清单网址", cancel)
step("请选择 [0-9]", "5\n")
step("清单网址", "https://example.org/list")
step("https://example.org/list", "\x03")
step("请选择 [0-9]", "3\n")
step("单独输入 END", "Demo,https://example.org/demo\n:q\n")
step("请选择 [0-9]", "\x03")
step("按数字选择", "3")
step("请选择 [0-5]", "2\n")
step("新用户名", "\x03")
step("请选择 [0-5]", "0\n")
step("请选择 [0-8]:", "5")
step("用户名 [回车返回]", "maix\x08n\n")
step("请选择 [0-5]", "9\x7f4\n")
step("按回车返回菜单", "\n")
step("请选择 [0-8]:", "0")
assert os.waitpid(pid, 0)[1] == 0
PY
grep -Fxq '720p,480p' "$project/config/tokens/main.profiles"
printf '5main\n5\n\n0' | "$work/bin/hls-menu" > "$work/log"
test ! -e "$project/config/tokens/main.profiles"
cmp "$project/config/channels.conf" "$work/initial"
! compgen -G "$project/config/.import.*" >/dev/null || exit 1
printf '10\n20\n30\n40\n70\n80\n0' | "$work/bin/hls-menu" > "$work/log"
for label in '运行状态' '服务端口' '安装方式' '频道数量' '用户数量' '在线人数' '内存缓存' '实时下载' '实时上传' '配置目录'; do
  [[ $(grep -c "$label：" "$work/log") -eq 13 ]]
done
for label in '1) 查看频道' '2) 单频道添加（M3U8）' '8) 测试播放' '1) 备份频道和用户' '2) 恢复频道和用户'; do
  grep -Fxq "  $label" "$work/log"
done
printf '5main\n9\n\n0' | "$work/bin/hls-menu" > "$work/log"
[[ $(grep -c '配置目录：' "$work/log") -eq 4 ]]
for label in '1) 1080p' '2) 720p' '3) 480p' '4) 720p+480p（混合）' '5) 恢复频道默认'; do
  grep -Fxq "  $label" "$work/log"
done
printf '0' | NO_STATS=1 "$work/bin/hls-menu" > "$work/log"
grep -q '统计不可用' "$work/log"
printf '0' | LEGACY_STATS=1 "$work/bin/hls-menu" > "$work/log"
grep -q '频道数量：7.*用户数量：2.*在线人数：3' "$work/log"
grep -q '内存缓存：1.25 / 32 MB' "$work/log"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/systemctl"
printf '0' | "$work/bin/hls-menu" > "$work/log"
grep -q '已停止' "$work/log"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/systemctl"
printf '6YES\n' | "$work/bin/hls-menu" > "$work/log"
test -f "$project/updated"
grep -qx keep "$project/config/tokens/main.txt"
go build -o "$work/importer" ./cmd/hls-prism
printf '22\nhttps://example.org/one\nOne\nLive\n1\ny\n\n0\n0' | "$work/bin/hls-menu" > "$work/log"
grep -Fq '|One|Live|' "$project/config/channels.conf"
grep -Fxq '  2) 合并更新' "$work/log"
grep -Fxq '  3) 覆盖全部' "$work/log"
printf '23\nTwo,https://example.org/two\nEND\n1\ny\n\n0\n0' | "$work/bin/hls-menu" > "$work/log"
grep -Fq '|Two|Live|' "$project/config/channels.conf"
printf '#EXTM3U\n#EXTINF:-1 group-title="Demo",Three\nhttps://example.org/three\n' > "$work/list.m3u"
printf '24\n%s\n1\ny\n\n0\n0' "$work/list.m3u" | "$work/bin/hls-menu" > "$work/log"
grep -Fq '|Three|Demo|' "$project/config/channels.conf"
printf 'Four,https://example.org/four\n' > "$work/release/input"
printf '25\nhttps://example.org/list\n1\ny\n\n0\n0' | "$work/bin/hls-menu" > "$work/log"
grep -Fq '|Four|Live|' "$project/config/channels.conf"
grep -q '再次进入管理菜单：hls-menu' "$work/log"
printf '81\n\n0' | "$work/bin/hls-menu" > "$work/log"
printf '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2500000\nhttps://example.org/sub.m3u8\n' > "$work/release/input"
printf '25\nhttps://example.org/master.m3u8?sig=x,y\nSingle\nLive\n1\ny\n\n9\n\n0\n0' | "$work/bin/hls-menu" > "$work/log"
grep -Fxq 'https://example.org/master.m3u8?sig=x,y' "$project/config/channels.m3u"
if grep -q 'sub.m3u8' "$project/config/channels.m3u"; then exit 1; fi
echo changed > "$project/config/tokens/main.txt"
printf '82\n1\nRESTORE\n\n0' | "$work/bin/hls-menu" > "$work/log"
grep -qx keep "$project/config/tokens/main.txt"
# Legacy systemd users retain their config directory and standalone binary.
mkdir "$work/legacy"
mv "$project/prism.env" "$work/legacy/"
mv "$project/config" "$work/legacy/"
sed -i "s|$project/config|$work/legacy/config|" "$work/legacy/prism.env"
sed -i "s|$project/prism.env|$work/legacy/prism.env|;s|$project/hls-prism serve|$work/bin/hls-prism serve|" "$work/units/hls-prism.service"
cp "$project/scripts/menu.sh" "$work/legacy/menu.sh"
rm "$work/bin/hls-menu"
ln -s "$work/legacy/menu.sh" "$work/bin/hls-prism-menu"
rm "$work/bin/hls-prism"
mv "$project/hls-prism" "$work/bin/hls-prism"
printf '6YES\n' | bash "$project/scripts/menu.sh" > "$work/log"
grep -Fq "$work/legacy/config" "$work/log"
grep -qx keep "$work/legacy/config/tokens/main.txt"
test ! -e "$project/hls-prism"
test ! -L "$work/bin/hls-prism-menu"
test -L "$work/bin/hls-menu"
printf '2\nNO\n' | "$work/bin/hls-menu" --uninstall || true
test -f "$work/legacy/config/tokens/main.txt"
cp "$project/scripts/menu.sh" "$work/cleanup.sh"
touch "$work/unrelated"
test -f "$(find "$work/legacy" "$project" -path '*/.prism-backup.*/config/channels.example.m3u' -print -quit)"
touch "$project/personal.bak"
if printf '2\nDELETE ALL\n' | "$work/bin/hls-menu" --uninstall; then exit 1; fi
test -f "$project/personal.bak" && test -f "$work/legacy/prism.env" || exit 1
rm "$project/personal.bak"
printf '2\nDELETE ALL\n' | "$work/bin/hls-menu" --uninstall
test ! -e "$work/legacy"
test ! -e "$project"
test -f "$work/unrelated"
test ! -e "$work/legacy/config/tokens/main.txt"
test ! -e "$work/legacy/prism.env"
test ! -L "$work/bin/hls-menu"
# Recover a v2.3.0 checkout after the old uninstall removed its unit.
mkdir -p "$project/scripts" "$project/config"
cp go.mod "$project/"
cp "$work/cleanup.sh" "$project/scripts/menu.sh"
ln -s "$work" "$project/config/tokens"
if printf 'DELETE ALL\n' | bash "$work/cleanup.sh" --purge-leftovers; then exit 1; fi
test -f "$work/unrelated"
rm "$project/config/tokens"
printf 'DELETE ALL\n' | bash "$work/cleanup.sh" --purge-leftovers
test ! -e "$project"
mkdir -p "$project/scripts"
cp go.mod "$project/"
cp "$work/cleanup.sh" "$project/scripts/menu.sh"
printf '0' | PRISM_BACKEND=docker bash "$project/scripts/menu.sh" > "$work/log" 2>&1 && exit 1
touch "$project/docker-compose.yml" "$project/.env"
mkdir -p "$project/config/tokens" "$project/.prism-backup.abc123/config"
cp config/channels.example.m3u "$project/.prism-backup.abc123/config/"
cp config/channels.example.m3u "$project/config/"
printf '0' | bash "$project/scripts/menu.sh" > "$work/log"
grep -Fq "$project/config" "$work/log"
for item in {1..8}; do grep -q "^  $item)" "$work/log"; done
grep -Fxq $'  \033[33m0) 退出\033[0m' "$work/log"
# Simulate a router login PATH excluding /usr/local/bin. Repair an existing
# link and invoke the new command from outside the Compose project.
(
  cd "$work"
  export PATH="$work/sysbin:/usr/bin:/bin"
  bash "$project/scripts/menu.sh" --install-command
  [[ $(command -v hls-menu) == "$work/sysbin/hls-menu" ]]
  printf '20\n0' | hls-menu > "$work/router.log"
  grep -Fxq $'  \033[33m0) 返回主菜单\033[0m' "$work/router.log"
  grep -q '再次进入管理菜单：hls-menu' "$work/router.log"
)
export OLD_ID=sha256:$(printf 'a%.0s' {1..64})
export SHARED_ID=sha256:$(printf 'b%.0s' {1..64})
cat > "$work/bin/docker" <<'EOF'
#!/bin/bash
case "$*" in
  'compose version') exit 0 ;;
  'compose config --services') echo hls-prism ;;
  'compose ps -a -q hls-prism') echo id ;;
  'inspect -f {{.Id}} '*) echo id ;;
  'inspect -f {{range .Mounts}}'*) echo "$FIXTURE/project/config" ;;
  'ps -aq --no-trunc') echo id ;;
  'compose down') touch "$FIXTURE/down" ;;
  'image ls '*) printf '%s\n' 'other:latest other' 'hls-prism:rollback rollback' 'ghcr.io/jason-vr3/hls-prism:latest busy' 'ghcr.io/jason-vr3/hls-prism:v2.2.1 idle' \
    "ghcr.io/jason-vr3/hls-prism:<none> $OLD_ID" "ghcr.io/jason-vr3/hls-prism:<none> $SHARED_ID" ;;
  'image inspect -f {{if '*"$SHARED_ID") printf '0\nother@sha256:123\n' ;;
  'image inspect -f {{if '*"$OLD_ID") echo 0 ;;
  'image inspect -f {{.Id}} sha256:'*) echo "${!#}" ;;
  'image inspect -f {{index '*rollback) echo unknown ;;
  'image inspect -f {{index '*) echo https://github.com/jason-vr3/hls-prism ;;
  'image inspect -f {{.Id}} '*latest) echo busy ;;
  'image inspect -f {{.Id}} '*) echo idle ;;
  'ps -aq --filter ancestor=busy') echo other ;;
  'ps -aq --filter ancestor=idle') exit 0 ;;
  'ps -aq --filter ancestor=sha256:'*) exit 0 ;;
  'ps -a --format '*|'network ls '*|'volume ls '*) exit 0 ;;
  'image rm '*) echo "$3" >> "$FIXTURE/deleted" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/docker"
printf 'DELETE\nDELETE\nDELETE\nDELETE\n' | bash "$work/cleanup.sh" --clean-images
[[ $(cat "$work/deleted") == "$(printf 'ghcr.io/jason-vr3/hls-prism:v2.2.1\n%s' "$OLD_ID")" ]]
ln -s "$project/scripts/menu.sh" "$work/bin/hls-prism-menu"
printf '2\nDELETE ALL\n' | PRISM_BACKEND=docker bash "$project/scripts/menu.sh" --uninstall > "$work/log"
grep -Fq "已不存在 $project" "$work/log"
grep -q '容器：未发现匹配项' "$work/log"
grep -q '镜像：hls-prism:rollback' "$work/log"
test ! -L "$work/sysbin/hls-menu"
test ! -L "$work/bin/hls-menu"
test ! -L "$work/bin/hls-prism-menu"
test -e "$work/down"
test ! -e "$project"
test -f "$work/unrelated"
echo "Installation layout checks passed"
