#!/usr/bin/env bash
# Execute the unprivileged checks with real OpenWrt ash and package managers.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed 's| </dev/tty||' scripts/setup.sh > "$work/wizard"
chmod 644 "$work/wizard"
check_release() {
  local version=$1 manager=$2 digest=$3
  curl --retry 3 --max-time 90 -fsSL "https://downloads.openwrt.org/releases/$version/targets/x86/64/openwrt-$version-x86-64-rootfs.tar.gz" -o "$work/rootfs"
  echo "$digest  $work/rootfs" | sha256sum -c -
  docker import "$work/rootfs" "prism-openwrt:$version"
  printf '6\n1\n\n2\nn\n\n3\nn\n\n5\n\n0\n5\n\n0\n' |
    docker run --rm -i --network none --read-only --cap-drop ALL -v "$work/wizard:/wizard:ro" \
      "prism-openwrt:$version" /bin/ash /wizard | tee "$work/log"
  grep -Eq "·[[:space:]]+$manager$" "$work/log"
  grep -q 'OpenWrt 请选 6' "$work/log"
  test "$(grep -c '已取消安装' "$work/log")" = 2
  grep -q 'Docker 数据目录' "$work/log"
  # Real UCI parser, isolated configuration and simulated Docker inventory.
  local -a env_args=(--rm --network none --read-only --cap-drop ALL
    -v "$work/wizard:/wizard:ro" -v "$work/docker:/usr/bin/docker:ro"
    -v "$work/firewall:/etc/config/firewall:ro" -v "$work/network:/etc/config/network:ro")
  docker run "${env_args[@]}" "prism-openwrt:$version" /bin/ash /wizard --network-check | tee "$work/bridge-log"
  grep -Fq '当前网桥 br-3bba7b1e2bff' "$work/bridge-log"
  grep -Fq '涵盖设备所在区域：docker' "$work/bridge-log"
  grep -Fq '已配置 docker → wan' "$work/bridge-log"
  grep -Fq 'Allow-HLS-prism-65444 启用 wan → docker 目标端口 65444 ACCEPT' "$work/bridge-log"
  if grep -Fq 'Unrelated' "$work/bridge-log"; then exit 1; fi
  grep -Fq '疑似失效：br-6567ac95c334' "$work/bridge-log"
  test "$(grep -c '疑似失效：' "$work/bridge-log")" = 1
  grep -Fq '通信规则' "$work/bridge-log"
  docker run "${env_args[@]}" -e OFFLINE=1 "prism-openwrt:$version" /bin/ash /wizard --cleanup-guide > "$work/cleanup-log"
  grep -Fq '不判定失效' "$work/cleanup-log"
  grep -Fq '卸载不修改防火墙' "$work/cleanup-log"
  if grep -Fq '疑似失效：' "$work/cleanup-log"; then exit 1; fi
}
cat > "$work/docker" <<'EOF'
#!/bin/sh
[ -z "${OFFLINE:-}" ] || exit 1
case "$*" in
  'network ls -q --no-trunc') echo 3bba7b1e2bff1234; echo 2222222222221234 ;;
  'network inspect '*3bba7b1e2bff1234) echo 'bridge old_default' ;;
  'network inspect '*2222222222221234) echo 'bridge custom br-hls-prism' ;;
  'inspect '*hls-prism-docker) echo '3bba7b1e2bff1234 172.22.0.2' ;;
  'port hls-prism-docker 8080/tcp') echo 0.0.0.0:65444 ;;
  *) exit 1 ;;
esac
EOF
cat > "$work/firewall" <<'EOF'
config zone 'docker'
  option name 'docker'
  list device 'br-3bba7b1e2bff'
  list device 'br-6567ac95c334'
  list device 'br-hls-prism'
  list device 'br-aaaaaaaaaaaa'
  list device 'br-lan'
config forwarding
  option src 'docker'
  option dest 'wan'
config rule
  option name 'Allow-HLS-prism-65444'
  option src 'wan'
  option dest 'docker'
  option dest_port '65444'
  option target 'ACCEPT'
config rule
  option name 'Unrelated'
EOF
printf "config device\n  option name 'br-aaaaaaaaaaaa'\n" > "$work/network"
chmod 755 "$work/docker"
chmod 644 "$work/firewall" "$work/network"
check_release 24.10.2 opkg 5f3725bbeeb4fdfc1a0453de3b15b3f25ed15b5a56878429ea860fad1bf7e6b2
check_release 25.12.6 apk 55e52bb34de582a1ebe56bd50f94ff54ac7c77f5bca9cae807656d1930456da4
