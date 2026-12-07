#!/bin/sh
# Regenerates tokens.map, channels_upstream.conf, and channels.json from /app/config
# Safe atomic write + nginx -t check + graceful nginx -s reload if running.
set -eu

CONF_DIR="/app/config"
OUT_DIR="/etc/nginx/conf.d"
mkdir -p "$CONF_DIR/tokens" "$OUT_DIR"

# 1. Generate tokens.map
TMP_TOK="$OUT_DIR/tokens.map.tmp"
{
  echo 'map $req_token $token_user {'
  echo '    default "";'
  for f in "$CONF_DIR"/tokens/*.txt; do
    [ -f "$f" ] || continue
    user="$(basename "$f" .txt)"
    tok="$(tr -d ' \t\n\r' < "$f")"
    case "$tok" in
      ''|*[!A-Za-z0-9_-]*) continue ;;
    esac
    echo "    \"$tok\" \"$user\";"
  done
  echo '}'
} > "$TMP_TOK"
mv "$TMP_TOK" "$OUT_DIR/tokens.map"

# 2. Parse channels.conf -> channels_upstream.conf & channels.json
TMP_UP="$OUT_DIR/channels_upstream.conf.tmp"
TMP_JS="$OUT_DIR/channels.json.tmp"
CH_FILE="$CONF_DIR/channels.conf"
[ -f "$CH_FILE" ] || CH_FILE="$CONF_DIR/channels.example.conf"

awk -F'|' -v up="$TMP_UP" -v js="$TMP_JS" '
BEGIN {
  print "" > up
  print "{\"endpoints\":{" > js
  first_ep = 1
  ord_count = 0
}
!/^[ \t]*#/ && NF >= 3 {
  for (i=1; i<=NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
  id=$1; name=$2
  if (NF >= 5) { grp=$3; url=$4; prof=$5 }
  else if (NF == 4) { grp=$3; url=$4; prof="720p,1080p" }
  else { grp="Live"; url=$3; prof="720p,1080p" }
  if (id !~ /^[a-z0-9][a-z0-9-]*$/ || url !~ /^https?:\/\//) next

  # Extract host, base_url (up to last /), and master filename
  n = split(url, parts, "/")
  host = parts[3]
  master_file = parts[n]
  base_url = substr(url, 1, length(url) - length(master_file))

  # Write internal nginx location for this channel (shared across all tokens & qualities)
  printf "location /_upstream/%s/ {\n", id >> up
  printf "    internal;\n" >> up
  printf "    proxy_pass %s;\n", base_url >> up
  printf "    proxy_ssl_server_name on;\n" >> up
  printf "    proxy_set_header Host %s;\n", host >> up
  printf "    proxy_http_version 1.1;\n" >> up
  printf "    proxy_set_header Connection \"\";\n" >> up
  printf "    proxy_connect_timeout 5s;\n" >> up
  printf "    proxy_read_timeout 10s;\n" >> up
  printf "    proxy_cache hls_cache;\n" >> up
  printf "    proxy_cache_key \"%s/$uri$is_args$args\";\n", id >> up
  printf "    proxy_cache_lock on;\n" >> up
  printf "    proxy_cache_lock_timeout 5s;\n" >> up
  printf "    proxy_cache_valid 200 2s;\n" >> up
  printf "    proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;\n" >> up
  printf "    add_header X-Prism-Cache $upstream_cache_status always;\n" >> up
  printf "}\n" >> up

  np = split(prof, ps, ",")
  for (i=1; i<=np; i++) {
    p = tolower(ps[i]); gsub(/[ \t]/, "", p)
    if (p == "720p") out_id = id
    else if (p == "1080p") out_id = id "-fhd"
    else if (p == "auto") out_id = id "-auto"
    else continue

    gsub(/"/, "\\\"", name)
    gsub(/"/, "\\\"", grp)
    if (!first_ep) printf ",\n" >> js
    first_ep = 0
    printf "\"%s\":{\"out_id\":\"%s\",\"src_id\":\"%s\",\"name\":\"%s\",\"group\":\"%s\",\"profile\":\"%s\",\"base_url\":\"%s\",\"master_file\":\"%s\"}", \
      out_id, out_id, id, name, grp, p, base_url, master_file >> js
    ord[++ord_count] = out_id
  }
}
END {
  printf "},\"order\":[" >> js
  for (i=1; i<=ord_count; i++) {
    if (i > 1) printf "," >> js
    printf "\"%s\"", ord[i] >> js
  }
  printf "]}\n" >> js
}
' "$CH_FILE"

mv "$TMP_UP" "$OUT_DIR/channels_upstream.conf"
mv "$TMP_JS" "$OUT_DIR/channels.json"

nginx -t
PID="$(cat /var/run/nginx.pid 2>/dev/null || true)"
if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
  nginx -s reload
fi
