#!/usr/bin/env bash
# Disposable GitHub-hosted Linux runner only.
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || exit 1
work=$(mktemp -d)
native=$work/hls-prism
dock=$native-docker
export PATH="$work/bin:$PATH" TERM=xterm
mkdir "$work/bin" "$work/build"
for dir in "$native" "$dock"; do
  mkdir -p "$dir/scripts" "$dir/config/tokens"
  cp go.mod docker-compose.yml "$dir/"
  cp config/channels.example.m3u "$dir/config/"
  touch "$dir/config/channels.conf"
  sed -e "s|/root/hls-prism|$native|g" -e "s|/usr/local/bin|$work/bin|g" -e "s|/usr/bin|$work/bin|g" \
      -e 's/\$EUID == 0/1 == 1/g' scripts/menu.sh > "$dir/scripts/menu.sh"
done
CGO_ENABLED=0 go build -o "$native/hls-prism" ./cmd/hls-prism
cp "$native/hls-prism" "$work/build/"
printf 'FROM scratch\nCOPY hls-prism /hls-prism\nENV CONFIG_DIR=/app/config PATH=/\nENTRYPOINT ["/hls-prism","serve"]\n' > "$work/build/Dockerfile"
docker build -q -t prism-dual-test "$work/build"
printf 'RELAY_PORT=30880\nCONFIG_DIR=%s/config\n' "$native" > "$native/prism.env"
CONFIG_DIR="$native/config" LISTEN_ADDR=127.0.0.1:30880 "$native/hls-prism" serve > "$work/native.log" 2>&1 &
pid=$!
trap 'kill "$pid" || true; if [[ -d $dock ]]; then (cd "$dock" && docker compose down); fi' EXIT
printf 'RELAY_PORT=30881\nCOMPOSE_PROJECT_NAME=hls-prism-docker\nPRISM_CONTAINER=hls-prism-docker\n' > "$dock/.env"
sed -i 's|ghcr.io/jason-vr3/hls-prism:latest|prism-dual-test|' "$dock/docker-compose.yml"
(cd "$dock" && docker compose up -d --no-build --pull never)
for dir in "$native" "$dock"; do bash "$dir/scripts/menu.sh" --install-command; done
[[ $work/bin/hls-menu -ef $native/scripts/menu.sh && $work/bin/hls-docker-menu -ef $dock/scripts/menu.sh ]]
docker exec hls-prism-docker hls-prism stats --json >/dev/null
"$native/hls-prism" stats --json >/dev/null
test "$(docker port hls-prism-docker 8080/tcp | head -1 | cut -d: -f2)" = 30881
mkdir -p "$dock/.prism-backup.ABC123/config"
cp config/channels.example.m3u "$dock/.prism-backup.ABC123/config/"
touch "$dock/.prism-backup.ABC123/config/private.other"
if printf '2\nDELETE ALL\n' | hls-docker-menu --uninstall > "$work/fail"; then exit 1; fi
grep -Fq '.prism-backup.ABC123/config/private.other' "$work/fail"
rm "$dock/.prism-backup.ABC123/config/private.other"
docker exec hls-prism-docker hls-prism stats --json >/dev/null
printf '2\nDELETE ALL\n' | hls-docker-menu --uninstall
[[ ! -d $dock && ! -L $work/bin/hls-docker-menu && -L $work/bin/hls-menu ]]
"$native/hls-prism" stats --json >/dev/null
echo "Dual deployment checks passed"
