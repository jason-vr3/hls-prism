#!/usr/bin/env bash
# Opt-in migration of the original single-service Compose checkout.
set -euo pipefail
umask 077
old=/root/hls-prism
new=/root/hls-prism-docker
fail() { echo "$*" >&2; exit 1; }
select_compose() {
  if docker compose version >/dev/null 2>&1; then
    compose_cmd=(docker compose)
  elif docker-compose version >/dev/null 2>&1; then
    compose_cmd=(docker-compose)
  else
    echo "未找到可用的 docker compose 或 docker-compose" >&2
    return 1
  fi
}
select_compose
unset COMPOSE_PROJECT_NAME PRISM_CONTAINER COMPOSE_FILE PRISM_PROJECT_DIR PRISM_BACKEND
[[ $EUID == 0 && ! -e $new && ! -L $new && ! -L $old ]] || fail "需要 root，目标目录必须不存在"
cd "$old"
[[ $PWD == "$(pwd -P)" && -f .env && ! -L .env && ! -e prism.env && ! -e hls-prism &&
   -d config && ! -L config && ! -L config/tokens && ! -e .prism-maintenance &&
   ! -e /etc/systemd/system/hls-prism.service && ! -e /etc/init.d/hls-prism ]] || fail "目录不符合独立 Docker 安装条件"
grep -Fq 'container_name: ${PRISM_CONTAINER:-hls-prism}' docker-compose.yml || fail "请先通过菜单 6 升级"
if grep -Eq '^(COMPOSE_|PRISM_CONTAINER=)' .env; then fail "自定义 Compose 配置，请手动核实"; fi
if awk -v d="$old" '$5==d || index($5,d "/")==1 {found=1} END{exit !found}' /proc/self/mountinfo; then fail "安装目录包含挂载点"; fi
for link in /usr/local/bin/hls-docker-menu /usr/bin/hls-docker-menu; do
  [[ ! -e $link && ! -L $link ]] || fail "$link 已存在"
done
[[ $("${compose_cmd[@]}" config --services) == hls-prism ]] || fail "不是单服务项目"
cid=$("${compose_cmd[@]}" ps -q hls-prism)
[[ -n $cid && $(docker inspect -f '{{.Name}}' "$cid") == /hls-prism &&
   $(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/config"}}{{.Source}}{{end}}{{end}}' "$cid") == "$old/config" ]] || fail "运行中的容器或配置挂载不匹配"
names=$(docker ps -a --format '{{.Names}}')
if grep -qx hls-prism-docker <<< "$names"; then fail "目标容器已存在"; fi
others=$(docker ps -aq --filter label=com.docker.compose.project=hls-prism-docker)
[[ -z $others ]] || fail "目标项目已存在"
ids=$(docker ps -aq --no-trunc)
for id in $ids; do
  [[ $id != "$(docker inspect -f '{{.Id}}' "$cid")" ]] || continue
  mounts=$(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$id")
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    [[ $path != / && $path != "$old" && $path != "$old/"* && $old != "$path/"* ]] || fail "其他容器共享此目录"
  done <<< "$mounts"
done
image=$(docker inspect -f '{{.Image}}' "$cid")
[[ $(docker image inspect -f '{{.Id}}' "$(docker inspect -f '{{.Config.Image}}' "$cid")") == "$image" ]] || fail "本地镜像已变化，请先完成升级"
echo "将短暂停播，整体移动 $old 到 $new，保留频道、用户、端口和备份。"
read -rp '输入 MIGRATE 确认: ' answer
[[ $answer == MIGRATE ]] || exit 0
mkdir .prism-maintenance
cp -p .env .prism-maintenance/original
started=0
rollback() {
  trap - EXIT INT TERM
  echo "迁移未完成，尝试恢复原实例" >&2
  if [[ $(pwd -P) == "$new" ]]; then
    if (( started )); then "${compose_cmd[@]}" down || fail "请在 $new 检查容器，原配置在 .prism-maintenance/original"; fi
    for link in /usr/local/bin/hls-docker-menu /usr/bin/hls-docker-menu; do
      if [[ -L $link && $link -ef scripts/menu.sh ]]; then rm "$link"; fi
    done
    mv -T "$new" "$old"
  fi
  cd "$old"
  mv .prism-maintenance/original .env
  rmdir .prism-maintenance
  "${compose_cmd[@]}" up -d --no-build
  exit 1
}
trap rollback EXIT
trap 'exit 1' INT TERM
"${compose_cmd[@]}" down
mv -T "$old" "$new"
cd "$new"
printf '\nPRISM_CONTAINER=hls-prism-docker\nCOMPOSE_PROJECT_NAME=hls-prism-docker\n' >> .env
started=1
"${compose_cmd[@]}" up -d --no-build
for n in {1..15}; do
  if docker exec hls-prism-docker hls-prism stats --json >/dev/null 2>&1; then break; fi
  sleep 1
done
docker exec hls-prism-docker hls-prism stats --json >/dev/null
bash scripts/menu.sh --install-command
trap - EXIT INT TERM
rm .prism-maintenance/original
rmdir .prism-maintenance
for link in /usr/local/bin/hls-menu /usr/bin/hls-menu; do
  if [[ -L $link && $(readlink "$link") == "$old/scripts/menu.sh" ]]; then rm "$link"; fi
done
echo "迁移完成。请执行 cd /root，然后运行 hls-docker-menu。"
