set -uo pipefail
ssh_opts=(-i ~/.ssh/opscrew -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=20)
held=none
if [[ "$MODE" == rollback && "${IMAGE:-}" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$ && "${RUNNING:-}" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$ ]]; then
server_sh() {
  case "$1" in
    standby) ssh -i "$RUNNER_TEMP/opscrew-servers/key" -o UserKnownHostsFile="$RUNNER_TEMP/opscrew-servers/known_hosts" -F "$RUNNER_TEMP/opscrew-servers/config" -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=20 "deploy@${SERVER_HOST_STANDBY}" sh -s -- "${@:2}" ;;
    *) return 1 ;;
  esac
}
cat > "$RUNNER_TEMP/opscrew-hold.sh" <<'REMOTE'
APPS_DIR="${OPSCREW_APPS_DIR:-/srv/apps}"
EDGE_DIR="${OPSCREW_EDGE_DIR:-/srv/edge}"
set -eu
cd "$APPS_DIR"/nextjs-postgres-demo
edge() { docker compose -p opscrew-edge -f "$EDGE_DIR"/compose.yaml "$@"; }
case "${1:-}" in hold | stop | resume | requests) if [ -f .snapshots/.held ]; then held="held $(cat .snapshots/.held)"; case "$held" in "held rotation "*) printf '::error::OpsCrew changed nothing on the server: a credential rotation holds the app (the rotation of the plan %s), so its services may have new values the app does not use yet: finish the rotation with opscrew rotate, or put the old values back with opscrew rotate --undo, then try again.\n' "${held#held rotation }" ;; *) printf '::error::OpsCrew changed nothing on the server: a restore holds the app (.snapshots/.held in its folder), so its data may be partly restored: finish the restore with opscrew restore <copy>, or run sh snapshot.sh resume in the app'\''s folder as the deploy user, then try again.\n' ;; esac >&2; exit 1; fi ;; esac
case "${1:-}" in
  hold | stop)
    exec 7> .start.lock
    flock -w 900 7 || { echo '::error::The start script is still running on the app'\''s server after 15 minutes, so OpsCrew changed nothing. Check the app on the server (opscrew/RUNBOOK.md has the SSH command), then run the deploy or opscrew rollback again.' >&2; exit 1; }
    if [ "$1" = hold ]; then
      case "${2:-}" in "" | *[!0-9.]*)
        echo '::error::The app'\''s hold script needs the workflow run that holds the app, so nothing was changed.' >&2
        exit 1 ;;
      esac
      (umask 077; printf '%s\n' "$2" > .others.held)
    fi
    docker compose exec -T app-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true
    docker compose stop app
    ;;
  resume)
    docker compose start app
    docker compose exec -T app-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true
    rm -f .others.held ;;
  requests) docker compose exec -T app-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true ;;
  held) if [ -n "${2:-}" ] && [ "$(cat .others.held 2> /dev/null)" = "$2" ]; then echo held; else echo none; fi ;;
  forget) rm -f .others.held ;;
  *)
    echo '::error::The app'\''s hold script knows only hold, stop, resume, requests, held and forget.' >&2
    exit 1 ;;
esac
REMOTE
cat > "$RUNNER_TEMP/opscrew-rollback-standby.sh" <<'REMOTE'
APPS_DIR="${OPSCREW_APPS_DIR:-/srv/apps}"
EDGE_DIR="${OPSCREW_EDGE_DIR:-/srv/edge}"
set -eu
cd "$APPS_DIR"/nextjs-postgres-demo
image_ref() {
  case "$1" in
    "") return 0 ;;
    *[!A-Za-z0-9./:@_-]* | *@*@*) return 1 ;;
    *@sha256:*) ;;
    *) return 1 ;;
  esac
  _ref_hex="${1##*@sha256:}"
  case "$_ref_hex" in *[!0-9a-f]*) return 1 ;; esac
  [ "${#_ref_hex}" -eq 64 ]
}
OPSCREW_SNAPSHOT_FUNCTIONS=1 . ./snapshot.sh
exec 7> .start.lock
flock -w 900 7 || { echo '::error::A snapshot on the server standby kept the app'\''s start lock there for 15 minutes, so the rollback changed nothing there. Run opscrew rollback again.' >&2; exit 1; }
mark() {
  (umask 077; printf 'target=%s\nsaved=%s\nchanged=%s\nchoice=%s\n' "$target" "$running" "$1" "$2" > .database.changed)
}
ours() {
  [ -f .database.changed ] && [ "$(sed -n 's/^target=//p' .database.changed)" = "$target" ] && [ "$(sed -n 's/^saved=//p' .database.changed)" = "$running" ]
}
changed() {
  ours && [ "$(sed -n 's/^changed=//p' .database.changed)" = 1 ]
}
case "${1:-}" in
  check)
    if [ "$#" -ne 2 ] || [ -z "$2" ] || ! image_ref "$2"; then
      echo '::error::The rollback'\''s script on the server standby needs the image it goes back to, so nothing was changed there.' >&2
      exit 1
    fi
    target="${2##*@sha256:}"
    if [ ! -f .rollback-database ]; then echo keep; exit 0; fi
    approved=""; choice=""; expiry=""; kept=""
    read -r approved choice expiry kept < .rollback-database || true
    rm -f .rollback-database
    if [ "$approved" != "$target" ]; then
      echo '::warning::The approval to change the data on the server standby on a rollback (.rollback-database there) is for another version, so OpsCrew removed it: this rollback keeps the data there as it is.' >&2
      echo keep
      exit 0
    fi
    case "$choice" in snapshot) ;; *)
      echo '::error::The one-time approval on the server standby (.rollback-database) names a choice it can'\''t carry out, so nothing was changed. Run opscrew rollback again.' >&2
      exit 1 ;;
    esac
    case "$expiry" in "" | *[!0-9]* | ???????????*) expiry=0 ;; esac
    if [ "$expiry" -le "$(date +%s)" ]; then
      echo '::error::The one-time approval to change the data on the server standby on this rollback expired before the run started, so nothing was changed. Run opscrew rollback again.' >&2
      exit 1
    fi
    if [ "$choice" = snapshot ] && ! snapshot_complete "$target"; then
      echo '::error::The snapshot this rollback was approved to restore is no longer complete on the server standby (in .snapshots), so the rollback changed nothing. Run opscrew rollback again to choose again.' >&2
      exit 1
    fi
    echo "$choice" ;;
  change)
    if [ "$#" -ne 4 ] || [ -z "$3" ] || [ -z "$4" ] || ! image_ref "$3" || ! image_ref "$4" || [ "${3##*@sha256:}" = "${4##*@sha256:}" ]; then
      echo '::error::The rollback'\''s script on the server standby needs a choice, the image it goes back to and the one that runs, so nothing was changed there.' >&2
      exit 1
    fi
    target="${3##*@sha256:}"
    running="${4##*@sha256:}"
    case "$2" in
      snapshot) snapshot_complete "$target" || exit 1; parts="$(snapshot_parts "$target")" ;;
      migrations) parts='db' ;;
      *) exit 1 ;;
    esac
    mark 0 "$2"
    if ! snapshot_take "$running" release "$running" $parts; then
      rm -f .database.changed
      printf '::error::OpsCrew could not save the data on the server standby before changing it (a copy failed, or the disk is too full), so the rollback changed nothing there. The output of the copies and restores stays on the server standby in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo >&2
      exit 1
    fi
    mark 1 "$2"
    if [ "$2" = migrations ]; then
      echo 'OpsCrew saved the data on the server standby before the down migrations change it.' >&2
      exit 0
    fi
    if snapshot_restore "$target" $parts; then
      echo "OpsCrew restored the data on the server standby from the snapshot taken $(cat .snapshots/"$target"/taken)." >&2
      exit 0
    fi
    if snapshot_restore "$running" $parts; then
      rm -f .database.changed
      printf '::error::Restoring the snapshot on the server standby failed, so OpsCrew put its data back as it was before the rollback. The output of the copies and restores stays on the server standby in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo >&2
      exit 1
    fi
    printf '::error::Restoring the snapshot on the server standby failed, and putting its data back as it was before the rollback failed too, so it may be partly changed. Its copy from before the rollback stays there in %s/.snapshots/%s. The output of the copies and restores stays on the server standby in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo "$running" "$APPS_DIR"/nextjs-postgres-demo >&2
    exit 2 ;;
  marked)
    if [ "$#" -ne 3 ] || [ -z "$2" ] || [ -z "$3" ] || ! image_ref "$2" || ! image_ref "$3"; then
      echo '::error::The rollback'\''s script on the server standby needs the image it goes back to and the one that ran before, so nothing was changed there.' >&2
      exit 1
    fi
    target="${2##*@sha256:}"
    running="${3##*@sha256:}"
    if changed; then echo "marked $(sed -n 's/^choice=//p' .database.changed)"; else echo none; fi ;;
  back)
    if [ "$#" -ne 3 ] || [ -z "$2" ] || [ -z "$3" ] || ! image_ref "$2" || ! image_ref "$3"; then
      echo '::error::The rollback'\''s script on the server standby needs the image it went back to and the one that ran before, so nothing was changed there.' >&2
      exit 1
    fi
    target="${2##*@sha256:}"
    running="${3##*@sha256:}"
    if ! changed; then
      if ours; then rm -f .database.changed; fi
      exit 0
    fi
    if snapshot_complete "$running" && snapshot_restore "$running" $(snapshot_parts "$running"); then
      rm -f .database.changed
      echo 'OpsCrew put the data on the server standby back as it was before the rollback.' >&2
      exit 0
    fi
    printf '::error::Putting the data on the server standby back as it was before the rollback failed, so it may be partly changed. Its copy from before the rollback stays there in %s/.snapshots/%s. The output of the copies and restores stays on the server standby in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo "$running" "$APPS_DIR"/nextjs-postgres-demo >&2
    exit 1 ;;
  *)
    echo '::error::The rollback'\''s script on the server standby knows only check, change, marked and back, so nothing was changed there.' >&2
    exit 1 ;;
esac
REMOTE
  held="$(ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- held "$GITHUB_RUN_ID.$GITHUB_RUN_ATTEMPT" < "$RUNNER_TEMP/opscrew-hold.sh")" || held=unknown
fi
if [[ "$held" != none ]]; then
  stuck=0
  marked=()
  unknown=()
  kinds=""
  for server in standby; do
    answer="$(server_sh "$server" marked "$IMAGE" "$RUNNING" < "$RUNNER_TEMP/opscrew-rollback-$server.sh")" || answer=""
    case "$answer" in
      "marked snapshot" | "marked migrations") marked+=("$server"); kinds="$kinds $server:${answer#marked }" ;;
      none) ;;
      *)
        echo "::error::OpsCrew could not tell whether this rollback changed the data on the server $server: it did not answer."
        unknown+=("$server") ;;
    esac
  done
  failed=()
  if (( ${#marked[@]} + ${#unknown[@]} > 0 )); then
    if ! ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- stop < "$RUNNER_TEMP/opscrew-hold.sh"; then
      stuck=1
      failed=("${marked[@]}")
    else
      for server in "${marked[@]}"; do
        server_sh "$server" back "$IMAGE" "$RUNNING" < "$RUNNER_TEMP/opscrew-rollback-$server.sh" || failed+=("$server")
      done
    fi
  fi
  if (( stuck || ${#failed[@]} + ${#unknown[@]} > 0 )); then
    ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- requests < "$RUNNER_TEMP/opscrew-hold.sh" || true
    left="${failed[*]} ${unknown[*]}"
    left="${left# }"; left="${left% }"
    env="$(ssh "${ssh_opts[@]}" "deploy@${HOST}" 'f=/srv/apps/nextjs-postgres-demo/.env; if [ -f "$f" ]; then sed -n "s/^APP_IMAGE=//p" "$f"; fi')" || env=""
    hex="${RUNNING##*@sha256:}"
    commands=""
    for server in $left; do
      case " $kinds " in *" $server:migrations "*) kind=migrations ;; *) kind=snapshot ;; esac
      case "$server:$kind" in
        standby:snapshot) commands="$commands \`opscrew restore $hex --only db\`" ;;
      esac
    done
    if [[ "$env" == "$IMAGE" ]]; then
      echo "::error::The rollback failed, and OpsCrew could not put the data back as it was before the rollback on the app's other servers $left (the messages above say why, and where each copy stays), so the app stays stopped and no version runs on data it doesn't match. The app's server's .env names the version the rollback went to, its own data may hold that version's snapshot, and its .database.changed marker stays. Once those servers are fixed, run \`opscrew rollback --to sha256:$hex --database snapshot\`: it restores the copies this run saved before changing anything, on every server, and starts that version. Start the app by hand (\`docker compose start\` in its folder; opscrew/RUNBOOK.md has the SSH command) only once the data on every server matches the version its .env names. Connect to the server and run \`docker compose ps\` in /srv/apps/nextjs-postgres-demo."
    elif [[ "$env" == "$RUNNING" ]]; then
      echo "::error::The rollback failed, and OpsCrew could not put the data back as it was before the rollback on the app's other servers $left (the messages above say why, and where each copy stays), so the app stays stopped and no version runs on data it doesn't match. The app's server still runs the version that ran, on its own data as before. Once those servers are fixed, run$commands: each puts the copy this run saved before changing anything back on its server. Start the app by hand (\`docker compose start\` in its folder; opscrew/RUNBOOK.md has the SSH command) only once the data on every server matches the version its .env names. Connect to the server and run \`docker compose ps\` in /srv/apps/nextjs-postgres-demo."
    else
      echo "::error::The rollback failed, and OpsCrew could not put the data back as it was before the rollback on the app's other servers $left (the messages above say why, and where each copy stays), so the app stays stopped and no version runs on data it doesn't match. OpsCrew could not reach the app's server either, to read which version its .env names. Once the servers are fixed: if it names the version the rollback went to, run \`opscrew rollback --to sha256:$hex --database snapshot\`; if it names the version that ran, run$commands: each puts the copy this run saved before changing anything back on its server. Start the app by hand (\`docker compose start\` in its folder; opscrew/RUNBOOK.md has the SSH command) only once the data on every server matches the version its .env names. Connect to the server and run \`docker compose ps\` in /srv/apps/nextjs-postgres-demo."
    fi
    exit 1
  fi
fi
cat > "$RUNNER_TEMP/rollback.sh" <<'REMOTE'
APPS_DIR="${OPSCREW_APPS_DIR:-/srv/apps}"
EDGE_DIR="${OPSCREW_EDGE_DIR:-/srv/edge}"
set -eu
cd "$APPS_DIR"/nextjs-postgres-demo
exec 7> .start.lock
flock -w 900 7 || { echo '::error::The start script of this run is still running on the server after 15 minutes, so the rollback step changed nothing. Check the app on the server (opscrew/RUNBOOK.md has the SSH command), then run the deploy or opscrew rollback again.' >&2; exit 1; }
if [ -f .snapshots/.held ]; then echo held $(cat .snapshots/.held); exit 0; fi
RUN_IMAGE="$1"
keep_failed() {
  (
    umask 077
    grep -qxF kept .start.outcome 2> /dev/null || rm -rf "$APPS_DIR"/nextjs-postgres-demo/.failed-deploy
    mkdir -p "$APPS_DIR"/nextjs-postgres-demo/.failed-deploy
    docker logs --timestamps --tail 500 "$2" > "$APPS_DIR"/nextjs-postgres-demo/.failed-deploy/"$1".log 2>&1
    if grep -qi 'exec.*operation not permitted' "$APPS_DIR"/nextjs-postgres-demo/.failed-deploy/"$1".log; then printf '::error::The %s container could not start its program ("operation not permitted" in its log). Its image'\''s binary most likely carries a file capability, as FrankenPHP'\''s and Caddy'\''s do (cap_net_bind_service), and OpsCrew runs the app'\''s containers with every capability dropped (cap_drop: ALL) and no-new-privileges, under which the kernel refuses to start such a binary. Drop the capability in your Dockerfile after the FROM line, with setcap -r <binary> where the image has setcap, or by copying the binary over itself (cp <binary> /tmp/copy && mv /tmp/copy <binary>); have the app listen on a port above 1024, and push again.\n' "$1"; fi
    printf 'image=%s\ntime=%s\nfailed=%s\n' "$RUN_IMAGE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" > "$APPS_DIR"/nextjs-postgres-demo/.failed-deploy/about
    echo kept > .start.outcome
  ) || true
}
edge() { docker compose -p opscrew-edge -f "$EDGE_DIR"/compose.yaml "$@"; }
if [ -f .database.changed ]; then
  marked="$(sed -n 's/^target=//p' .database.changed)"
  before="$(sed -n 's/^APP_IMAGE=//p' .database.changed)"
  if [ "$marked" != "${1##*@sha256:}" ] || ! grep -qxF "APP_IMAGE=$before" .env.previous 2> /dev/null; then
    rm -f .database.changed
  fi
fi
if [ -f .database.changed ]; then
  result=unchanged
  if grep -qxF "APP_IMAGE=$1" .env 2> /dev/null; then
    result=restored
    outcome="$(cat .start.outcome 2> /dev/null || true)"
    if [ "$outcome" != kept ]; then
      why=start; if [ "$outcome" = finished ]; then why=check; fi
      for id in $(docker compose ps -aq app); do keep_failed app "$id" "$why"; done
    fi
  fi
  saved="$(sed -n 's/^saved=//p' .database.changed)"
  changed="$(sed -n 's/^changed=//p' .database.changed)"
  APP_IMAGE="$before"
  export APP_IMAGE
  {
    trap 'docker compose exec -T app-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true' EXIT
    docker compose exec -T app-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true
    docker compose stop app
    if [ "$changed" = 1 ]; then
      if [ -z "$saved" ]; then
        echo '::warning::The earlier version failed after the rollback changed the database, and no copy of the database from before the rollback was saved, so it stays as the rollback left it while the version that ran before starts again. The next deploy'\''s release command migrates it up again.'
      fi
    fi
    rm -f .database.changed
    docker network inspect opscrew-edge > /dev/null 2>&1 || docker network create opscrew-edge > /dev/null
    docker compose up -d --no-deps app-proxy
    trap 'docker compose exec -T app-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null > /dev/null 2>&1 || true' EXIT
    docker compose exec -T app-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true; edge exec -T kamal-proxy kamal-proxy pause nextjs-postgres-demo --drain-timeout 30s --max-pause 90s < /dev/null > /dev/null 2>&1 || true
    printf 'APP_IMAGE=%s\n' "$APP_IMAGE" > .env
    docker compose up -d --no-deps --remove-orphans app
    new="$(docker compose ps -aq app)"
    name="$(docker inspect --format '{{.Name}}' "$new")"
    if ! docker compose exec -T app-proxy kamal-proxy deploy nextjs-postgres-demo --target "${name#/}:3000" --health-check-path '/api/health' --deploy-timeout 60s --drain-timeout 30s --target-timeout 300s < /dev/null; then
      echo '::error::The previous version did not pass its health check either.'
      docker rm -f "$new" > /dev/null
      exit 1
    fi
    docker compose exec -T app-proxy kamal-proxy resume nextjs-postgres-demo < /dev/null
  } >&2
  rm -f .env.previous .processes.previous
  echo "$result"
  exit 0
fi
if ! grep -qxF "APP_IMAGE=$1" .env 2> /dev/null; then echo unchanged; exit 0; fi
if [ ! -f .env.previous ] || cmp -s .env .env.previous; then echo no-previous; exit 0; fi
outcome="$(cat .start.outcome 2> /dev/null || true)"
if [ "$outcome" != kept ]; then
  why=start; if [ "$outcome" = finished ]; then why=check; fi
  for id in $(docker compose ps -aq app); do keep_failed app "$id" "$why"; done
fi
APP_IMAGE="$(sed -n 's/^APP_IMAGE=//p' .env.previous)"
export APP_IMAGE
{
  docker network inspect opscrew-edge > /dev/null 2>&1 || docker network create opscrew-edge > /dev/null
  docker compose up -d --no-deps app-proxy
  old="$(docker compose ps -aq app | tr '\n' ' ')"
  docker compose up -d --no-deps --no-recreate --remove-orphans --scale "app=$(( $(echo $old | wc -w) + 1 ))" app
  new=""
  for id in $(docker compose ps -aq app); do
    case " $old " in *" $id "*) ;; *) new="$id" ;; esac
  done
  name="$(docker inspect --format '{{.Name}}' "$new")"
  if ! docker compose exec -T app-proxy kamal-proxy deploy nextjs-postgres-demo --target "${name#/}:3000" --health-check-path '/api/health' --deploy-timeout 60s --drain-timeout 30s --target-timeout 300s < /dev/null; then
    echo '::error::The previous version did not pass its health check either.'
    docker rm -f "$new" > /dev/null
    exit 1
  fi
  printf 'APP_IMAGE=%s\n' "$APP_IMAGE" > .env
  for id in $old; do
    docker stop "$id" > /dev/null
    docker rm "$id" > /dev/null
  done
} >&2
rm -f .env.previous .processes.previous
echo restored
REMOTE
outcome=unchanged
if [[ "${IMAGE:-}" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$ ]]; then
  outcome="$(ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- "$IMAGE" < "$RUNNER_TEMP/rollback.sh")"
fi
if [[ "$held" != none ]]; then
  case "$outcome" in
    restored | unchanged | no-previous) ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- resume < "$RUNNER_TEMP/opscrew-hold.sh" || true ;;
  esac
  ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- forget < "$RUNNER_TEMP/opscrew-hold.sh" || true
fi
case "$MODE:$outcome" in
  *:held*) case "$outcome" in "held rotation "*) printf '::error::This run stopped before changing anything: a credential rotation holds the app (the rotation of the plan %s), so its services may have new values the app does not use yet: finish the rotation with opscrew rotate, or put the old values back with opscrew rotate --undo, then try again.\n' "${outcome#held rotation }" ;; *) printf '::error::This run stopped before changing anything: a restore holds the app (.snapshots/.held in its folder), so its data may be partly restored: finish the restore with opscrew restore <copy>, or run sh snapshot.sh resume in the app'\''s folder as the deploy user, then try again.\n' ;; esac ;;
  rollback:restored)
    echo "::error::The rollback failed: the earlier version did not pass its checks, so OpsCrew put back the version that ran before the rollback." ;;
  rollback:unchanged)
    echo "::error::The rollback failed before the earlier version took traffic; the server still runs the version it had." ;;
  rollback:*)
    echo "::error::The rollback failed and OpsCrew could not put back the version that ran before it. Connect to the server and run \`docker compose ps\` in /srv/apps/nextjs-postgres-demo." ;;
  *:restored)
    echo "::error::The deploy failed; OpsCrew restored the previous version." ;;
  *:unchanged)
    echo "::error::The deploy failed before the new version took traffic; the server still runs the version it had." ;;
  *:no-previous)
    echo "::error::The deploy failed and there is no earlier version to restore (first deploy, or the same image was already running). Fix the problem and push again." ;;
  *)
    echo "::error::The deploy failed and OpsCrew could not restore the previous version. Connect to the server and run \`docker compose ps\` in /srv/apps/nextjs-postgres-demo." ;;
esac
exit 1
