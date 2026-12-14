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
cp docker-compose.bridge.yml "$dock/"
printf 'COMPOSE_FILE=docker-compose.yml:docker-compose.bridge.yml\nRELAY_PORT=30881\nCOMPOSE_PROJECT_NAME=hls-prism-docker\nPRISM_CONTAINER=hls-prism-docker\n' > "$dock/.env"
sed -i 's|ghcr.io/jason-vr3/hls-prism:latest|prism-dual-test|' "$dock/docker-compose.yml"
(cd "$dock" && docker compose up -d --no-build --pull never)
test -d /sys/class/net/br-hls-prism/bridge
sed -e "s|/etc/openwrt_release|$work/openwrt_release|g" -e 's/$(id -u)/0/g' scripts/setup.sh > "$work/wizard"
touch "$work/openwrt_release"
sh "$work/wizard" --network-check | tee "$work/network-log"
grep -Fq '当前网桥 br-hls-prism ' "$work/network-log"
grep -q '30881' "$work/network-log"
for dir in "$native" "$dock"; do bash "$dir/scripts/menu.sh" --install-command; done
[[ $work/bin/hls-menu -ef $native/scripts/menu.sh && $work/bin/hls-docker-menu -ef $dock/scripts/menu.sh ]]
docker exec hls-prism-docker hls-prism stats --json | grep -Eq '"mode": *"balanced"'
printf '45\n3\n\n0\n0' | hls-docker-menu > "$work/playback"
grep -qx PLAYBACK_MODE=stable "$dock/.env"
docker exec hls-prism-docker hls-prism stats --json | grep -Eq '"mode": *"stable"'
"$native/hls-prism" stats --json | grep -Eq '"mode": *"balanced"'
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
test ! -d /sys/class/net/br-hls-prism
echo "Dual deployment checks passed"

# Repeat with an old Docker checkout. Fail the first start to test rollback.
mkdir -p "$work/old/bin" "$work/old/hls-prism/scripts" "$work/old/hls-prism/config/tokens"
export PATH="$work/old/bin:$PATH"
legacy=$work/old/hls-prism
cp go.mod docker-compose.yml "$legacy/"
sed -i 's|ghcr.io/jason-vr3/hls-prism:latest|prism-dual-test|' "$legacy/docker-compose.yml"
for script in migrate-docker.sh menu.sh; do
  sed -e "s|/root/hls-prism|$legacy|g" -e "s|/usr/local/bin|$work/old/bin|g" -e "s|/usr/bin|$work/old/bin|g" \
    -e 's/\$EUID == 0/1 == 1/g' "scripts/$script" > "$legacy/scripts/$script"
done
echo RELAY_PORT=30882 > "$legacy/.env"
touch "$legacy/config/channels.conf"
echo keep > "$legacy/config/tokens/main.txt"
(cd "$legacy" && docker compose up -d --no-build --pull never)
sh "$work/wizard" --network-check > "$work/legacy-log"
grep -Eq '当前网桥 br-[a-f0-9]{12} ' "$work/legacy-log"
bash "$legacy/scripts/menu.sh" --install-command
docker() {
  if [[ $PWD == *-docker && $1 == compose && $2 == up ]]; then return 1; fi
  command docker "$@"
}
export -f docker
if printf 'MIGRATE\n' | bash "$legacy/scripts/migrate-docker.sh"; then exit 1; fi
unset -f docker
[[ -d $legacy && ! -e $legacy-docker && -L $work/old/bin/hls-menu ]]
docker exec hls-prism hls-prism stats --json >/dev/null
printf 'MIGRATE\n' | bash "$legacy/scripts/migrate-docker.sh"
[[ ! -d $legacy && ! -L $work/old/bin/hls-menu && -L $work/old/bin/hls-docker-menu ]]
grep -qx keep "$legacy-docker/config/tokens/main.txt"
docker exec hls-prism-docker hls-prism stats --json >/dev/null
(cd "$legacy-docker" && docker compose rm -sf hls-prism)
printf '3\nDELETE ALL\n' | "$work/old/bin/hls-docker-menu" --uninstall
[[ ! -d $legacy-docker && ! -L $work/old/bin/hls-docker-menu ]]
echo "Migration and residual cleanup checks passed"
