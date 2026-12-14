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
}
check_release 24.10.2 opkg 5f3725bbeeb4fdfc1a0453de3b15b3f25ed15b5a56878429ea860fad1bf7e6b2
check_release 25.12.6 apk 55e52bb34de582a1ebe56bd50f94ff54ac7c77f5bca9cae807656d1930456da4
