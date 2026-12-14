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
    -e "s|/usr/bin|$work/sysbin|g" -e "s|/run/systemd/system|$work/system|g" -e "s|/etc/|$work/etc/|g" \
    -e 's/$(id -u)/0/g' -e 's| </dev/tty||' scripts/setup.sh > "$work/setup.sh"
cat > "$work/bin/git" <<'EOF'
#!/bin/sh
set -eu
[ "$1" = clone ]
case "$3" in "$FIXTURE/project"|"$FIXTURE/project-docker") ;; *) exit 1 ;; esac
mkdir "$3/config" "$3/scripts"
cp .env.example "$3/"
cp config/channels.example.conf "$3/config/"
printf 'echo "$RELAY_HOST:$RELAY_PORT:$CACHE_MB" > "$FIXTURE/native"\n' > "$3/scripts/install.sh"
printf 'echo "$PRISM_BACKEND $1" > "$FIXTURE/shortcut"\n' > "$3/scripts/menu.sh"
EOF
cat > "$work/bin/docker" <<'EOF'
#!/bin/sh
case "$*" in
  'compose version'|'compose pull') exit 0 ;;
  'ps -a --format {{.Names}}') echo "${CONFLICT:-other}" ;;
  'compose up -d --no-build') [ -z "${FAIL_UP:-}" ] ;;
  'compose exec -T hls-prism hls-prism stats --json') echo '{"channels":0}' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/"*
if printf '1\nhost;bad\n\n' | sh "$work/setup.sh"; then exit 1; fi
if printf '1\nhost\n19090\n' | sh "$work/setup.sh"; then exit 1; fi
if printf '2\n' | CONFLICT=hls-prism sh "$work/setup.sh"; then exit 1; fi
test ! -e "$work/project"
printf '1\ntv.example.com\n\n' | sh "$work/setup.sh"
grep -Fxq 'tv.example.com:8080:128' "$work/native"
if sh "$work/setup.sh" </dev/null; then exit 1; fi
echo RELAY_PORT=8080 > "$work/project/prism.env"
touch "$work/bin/hls-menu"
if printf '2\nexample.org\n8080\n' | sh "$work/setup.sh"; then exit 1; fi
test ! -d "$work/project-docker"
mkdir "$work/etc"
touch "$work/etc/openwrt_release"
printf '2\n192.168.1.1\n65444\n' | sh "$work/setup.sh"
grep -Fxq 'RELAY_HOST=192.168.1.1' "$work/project-docker/.env"
grep -Fxq 'RELAY_PORT=65444' "$work/project-docker/.env"
grep -Fxq 'CACHE_MB=32' "$work/project-docker/.env"
grep -Fxq 'docker --install-command' "$work/shortcut"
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
