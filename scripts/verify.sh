#!/usr/bin/env bash
# Non-deploying checks, Go 1.23+. Does not use production tokens or ports.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n scripts/menu.sh
sh -n scripts/install.sh
command -v go >/dev/null || { echo 'Go 1.23+ required'; exit 1; }
go version
go vet ./...
go test -count=1 ./...
if command -v gcc >/dev/null && [ "$(go env CGO_ENABLED)" = 1 ]; then
  go test -race -count=1 ./...
fi
work=$(mktemp -d)
trap 'rm -f "$work/hls-prism"; rmdir "$work"' EXIT
CGO_ENABLED=0 go build -trimpath -o "$work/hls-prism" ./cmd/hls-prism
"$work/hls-prism" version
