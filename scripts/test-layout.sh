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
cp config/channels.example.conf "$project/config/"
# Keep every service path inside this fixture, including command shortcuts.
sed -e "s|/root/hls-prism|$project|g" -e "s|/opt/hls-prism|$work/legacy|g" -e "s|/usr/local/bin|$work/bin|g" -e "s|/etc/systemd/system|$work/units|g" \
    -e "s|/run/systemd/system|$work/units|g" -e "s|/etc/init.d|$work/init|g" \
    -e 's/$(id -u)/0/g' scripts/install.sh > "$project/scripts/install.sh"
sed -e "s|/root/hls-prism|$project|g" -e "s|/opt/hls-prism|$work/legacy|g" -e "s|/usr/local/bin|$work/bin|g" -e "s|/etc/systemd/system|$work/units|g" \
    -e "s|/run/systemd/system|$work/units|g" -e "s|/etc/init.d|$work/init|g" \
    -e 's/\$EUID == 0/1 == 1/g' -e "s|https://github.com/jason-vr3/hls-prism.git|$work/upstream|g" \
    scripts/menu.sh > "$project/scripts/menu.sh"
cat > "$work/bin/curl" <<'EOF'
#!/bin/bash
if [[ $* == *ifconfig.me* ]]; then echo 127.0.0.1; exit; fi
cp "$FIXTURE/release/$(basename "${!#}")" "${!#}"
EOF
export FIXTURE=$work
printf '#!/bin/sh\nexit 0\n' > "$work/bin/systemctl"
cat > "$project/hls-prism" <<'EOF'
#!/bin/sh
case $1 in
  version) echo "hls-prism v2.2.2" ;;
  stats) echo '{"channels":1}' ;;
esac
EOF
chmod +x "$work/bin/"* "$project/hls-prism" "$project/scripts/menu.sh"
cp "$project/scripts/menu.sh" "$work/release/"
cp "$project/hls-prism" "$work/release/hls-prism-linux-amd64"
echo v2.2.2 > "$work/release/version.txt"
(cd "$work/release" && sha256sum menu.sh hls-prism-* version.txt > checksums.txt)
git init -q -b main "$project"
git -C "$project" add scripts go.mod
git -C "$project" -c user.name=test -c user.email=test@example.org commit -qm baseline
git clone -q "$project" "$work/upstream"
echo updated > "$work/upstream/updated"
git -C "$work/upstream" add updated
git -C "$work/upstream" -c user.name=test -c user.email=test@example.org commit -qm release
git -C "$work/upstream" tag v2.2.2
for invalid in 'hls-prism-menu # menu' 0 65536 19090; do
  if RELAY_PORT="$invalid" sh "$project/scripts/install.sh" </dev/null; then exit 1; fi
  test ! -e "$project/prism.env"
done
printf 'hls-prism-menu # menu\n' | sh "$project/scripts/install.sh"
grep -qx 'RELAY_PORT=8080' "$project/prism.env"
grep -qx 'LISTEN_ADDR=:8080' "$project/prism.env"
[[ $work/bin/hls-prism -ef $project/hls-prism && $work/bin/hls-prism-menu -ef $project/scripts/menu.sh ]]
[[ ! -e $project/menu.sh ]]
echo keep > "$project/config/tokens/main.txt"
printf '6YES\n' | "$work/bin/hls-prism-menu" > "$work/log"
test -f "$project/updated"
grep -qx keep "$project/config/tokens/main.txt"
# Legacy systemd users retain their config directory and standalone binary.
mkdir "$work/legacy"
mv "$project/prism.env" "$work/legacy/"
mv "$project/config" "$work/legacy/"
sed -i "s|$project/config|$work/legacy/config|" "$work/legacy/prism.env"
sed -i "s|$project/prism.env|$work/legacy/prism.env|;s|$project/hls-prism serve|$work/bin/hls-prism serve|" "$work/units/hls-prism.service"
cp "$project/scripts/menu.sh" "$work/legacy/menu.sh"
ln -sf "$work/legacy/menu.sh" "$work/bin/hls-prism-menu"
rm "$work/bin/hls-prism"
mv "$project/hls-prism" "$work/bin/hls-prism"
printf '6YES\n' | bash "$project/scripts/menu.sh" > "$work/log"
grep -Fq "$work/legacy/config" "$work/log"
grep -qx keep "$work/legacy/config/tokens/main.txt"
test ! -e "$project/hls-prism"
printf '0' | PRISM_BACKEND=docker bash "$project/scripts/menu.sh" > "$work/log" 2>&1 && exit 1
touch "$project/docker-compose.yml" "$project/.env"
mkdir -p "$project/config/tokens"
printf '0' | bash "$project/scripts/menu.sh" > "$work/log"
grep -Fq "$project/config" "$work/log"
echo "Installation layout checks passed"
