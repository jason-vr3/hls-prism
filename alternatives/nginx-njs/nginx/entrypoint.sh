#!/bin/sh
set -eu

mkdir -p /app/config/tokens /var/cache/nginx/hls
# Random per-boot HMAC secret for signing cross-domain AES-128 key proxy URLs
if [ ! -f /tmp/prism_hmac.key ]; then
  openssl rand -hex 24 > /tmp/prism_hmac.key
  chmod 644 /tmp/prism_hmac.key
fi

# Auto-generate main token on first boot
if [ ! -f /app/config/tokens/main.txt ]; then
  openssl rand -hex 12 > /app/config/tokens/main.txt
  chmod 600 /app/config/tokens/main.txt
  echo "generated main token at /app/config/tokens/main.txt"
fi

/usr/local/bin/reload-config.sh

TOK="$(tr -d ' \n\r' < /app/config/tokens/main.txt 2>/dev/null || true)"
if [ -n "$TOK" ]; then
  echo "main M3U subscription: http://${RELAY_HOST:-127.0.0.1}:${RELAY_PORT:-8081}/${TOK}/playlist.m3u"
fi

exec "$@"
