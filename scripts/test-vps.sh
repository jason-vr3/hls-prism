#!/usr/bin/env bash
# Offline checks by default. Pass a private channel file (or - for stdin) for live checks.
set -euo pipefail
umask 077
export LC_ALL=C
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d /tmp/prism-check.XXXXXXXX)
cleanup() {
  if [[ "$work" == /tmp/prism-check.???????? && -d "$work" ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
trap 'echo "Check failed on line $LINENO" >&2' ERR
echo "[1/4] Preparing isolated checks"
if (( $# > 0 )); then
  if [[ "$1" == "-" ]]; then
    cat > "$work/channels.conf"
  else
    cat -- "$1" > "$work/channels.conf"
  fi
  for name in ch76 ch77 ch78 r31 r32; do
    grep -q "^$name|" "$work/channels.conf" || { echo "Missing channel $name"; exit 1; }
  done
fi
cd "$work"
export GOCACHE="$work/cache" GOPATH="$work/gopath" TMPDIR="$work" GOTOOLCHAIN=local
export GOMAXPROCS=2 GOFLAGS="-p=2 -buildvcs=false" GOWORK=off GOENV=off GOPROXY=off
unset PRISM_TEST_CHANNELS
if ! command -v go >/dev/null || ! go version | grep -Eq 'go1\.(2[3-9]|[3-9][0-9])([. ]|$)'; then
  [[ $(uname -sm) == "Linux x86_64" ]] || { echo "Go 1.23+ required on this architecture"; exit 1; }
  echo "[2/4] Downloading temporary Go toolchain (~67 MB)"
  [[ $(df -Pk . | awk 'END {print $4}') -gt 1150000 ]] || { echo "Need 1.1 GiB free in /tmp"; exit 1; }
  curl --proto '=https' --proto-redir '=https' --max-time 240 --retry 1 -fsSL https://go.dev/dl/go1.27.4.linux-amd64.tar.gz -o go.tgz
  echo "7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840  go.tgz" | sha256sum -c -
  tar -xzf go.tgz
  export PATH="$work/go/bin:$PATH"
  unset GOROOT
else
  echo "[2/4] Using installed Go"
fi
echo "[3/4] Checking code and compiling (may take several minutes)"
export CGO_ENABLED=0
cd "$root"
bash scripts/verify.sh
if [[ ! -s "$work/channels.conf" ]]; then echo "[4/4] Offline checks passed. No live sources supplied."; exit 0; fi
echo "[4/4] Short loopback playback checks"
PRISM_TEST_CHANNELS="$work/channels.conf" go test -v -count=1 -timeout=4m -run '^TestLiveRelay$' ./internal/server
echo "DONE"
