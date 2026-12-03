set -euo pipefail
if [[ ! "$IMAGE" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::The build job did not report the image digest; re-run the workflow."
  exit 1
fi
if [[ -n "$RUNNING" && ! "$RUNNING" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$ || ( "$MODE" != deploy && "$MODE" != rollback ) ]]; then
  echo "::error::The step for the server standby was given no running version or mode it can use, so nothing changed there; re-run the workflow."
  exit 1
fi
ssh_opts=(-i "$RUNNER_TEMP/opscrew-servers/key" -o UserKnownHostsFile="$RUNNER_TEMP/opscrew-servers/known_hosts" -F "$RUNNER_TEMP/opscrew-servers/config" -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=20)
ssh "${ssh_opts[@]}" "deploy@${HOST}" 'mkdir -p /srv/apps/nextjs-postgres-demo/services'
scp "${ssh_opts[@]}" opscrew/runtime/servers/standby/compose.yaml "deploy@${HOST}:/srv/apps/nextjs-postgres-demo/compose.yaml"
scp -r "${ssh_opts[@]}" opscrew/runtime/services/db "deploy@${HOST}:/srv/apps/nextjs-postgres-demo/services/"
printf '%s\n' "${OPSCREW_SERVICE_DB_ENV:-}" | ssh "${ssh_opts[@]}" "deploy@${HOST}" 'umask 077 && cat > /srv/apps/nextjs-postgres-demo/db.env'
ssh "${ssh_opts[@]}" "deploy@${HOST}" 'umask 077 && cat > /srv/apps/nextjs-postgres-demo/snapshot.sh.new && mv -f /srv/apps/nextjs-postgres-demo/snapshot.sh.new /srv/apps/nextjs-postgres-demo/snapshot.sh' <<'SNAPSHOT'
# OpsCrew's snapshots of nextjs-postgres-demo's data on the server standby, generated from opscrew/plan.yaml; each deploy uploads it.
#   sh snapshot.sh take <manual|release|scheduled> [--skip <service>]... [--stop <service>]... [--id <id>] [--version sha256:<hex>]
#   sh snapshot.sh restore <id> [--only <service>] [--no-wait <service>]...
#   sh snapshot.sh list
#   sh snapshot.sh delete <id>
#   sh snapshot.sh offsite <id>
APPS_DIR="${OPSCREW_APPS_DIR:-/srv/apps}"
EDGE_DIR="${OPSCREW_EDGE_DIR:-/srv/edge}"
set -eu
cd "$APPS_DIR"/nextjs-postgres-demo
SNAPSHOT_PARTS='db'
SNAPSHOT_ONLINE='db'
part_file() {
  case "$1" in
    db)
      echo db.dump
      ;;
    *) return 1 ;;
  esac
}
part_kind() {
  case "$1" in
    db)
      echo postgres
      ;;
    *) return 1 ;;
  esac
}
part_image() {
  case "$1" in
    db)
      echo 'postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb'
      ;;
    *) return 1 ;;
  esac
}
snapshot_room() {
  if df -Pk . | awk 'NR == 2 { exit !($4 >= 1048576 && $4 * 10 >= $2) }'; then return 0; fi
  rm -rf .snapshots/*.partial .snapshots/*.taking
  return 1
}
snapshot_run() {
  (umask 077; docker compose run --rm --no-deps -T --user "$(id -u):$(id -g)" -v "$APPS_DIR"/nextjs-postgres-demo/.snapshots/"$1":/snapshot:"$2" --entrypoint sh "$3" -c "$4" < /dev/null >> .snapshots/snapshot.log 2>&1)
}
snapshot_box() {
  _box="$(docker compose ps -aq "$2")"
  [ -n "$_box" ] || return 1
  docker run --rm -i --network none --volumes-from "$_box:$1" busybox:1.38.0@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 sh -c "$3" 2>> .snapshots/snapshot.log
}
snapshot_stop() {
  docker compose stop -t 120 "$1" >> .snapshots/snapshot.log 2>&1 || return 1
  for _stopped in $(docker compose ps -aq "$1"); do
    case "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$_stopped")" in
      "exited 137") return 1 ;;
      "exited "* | "created "*) ;;
      *) return 1 ;;
    esac
  done
}
snapshot_start() {
  case " ${SNAPSHOT_NO_WAIT:-} " in
    *" $1 "*) docker compose up -d --no-deps --no-recreate "$1" >> .snapshots/snapshot.log 2>&1 ;;
    *) docker compose up -d --no-deps --no-recreate --wait "$1" >> .snapshots/snapshot.log 2>&1 ;;
  esac
}
snapshot_tar() {
  _ran="$(docker compose ps -q "$1")"
  _copied=1
  if [ -n "$_ran" ]; then
    _tar_service="$1"
    trap 'snapshot_start "$_tar_service"' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  fi
  if ! snapshot_stop "$1"; then
    printf '%s did not stop cleanly within 120 seconds (Docker killed it when the time ran out, or it ran out of memory), so OpsCrew did not copy its files.\n' "$1" >&2
  elif snapshot_box ro "$1" "tar -C / -cf - $3" < /dev/null > .snapshots/"$2"/"$1".tar; then
    _copied=0
  fi
  if [ -n "$_ran" ] && ! snapshot_start "$1"; then
    trap - EXIT HUP INT TERM
    printf '%s did not start again after its copy. Its output is in %s/.snapshots/snapshot.log; start it with docker compose up -d %s in %s.\n' "$1" "$APPS_DIR"/nextjs-postgres-demo "$1" "$APPS_DIR"/nextjs-postgres-demo >&2
    return 1
  fi
  trap - EXIT HUP INT TERM
  return "$_copied"
}
snapshot_untar() {
  docker compose stop -t 120 "$1" >> .snapshots/snapshot.log 2>&1 || return 1
  snapshot_box rw "$1" "$3" < .snapshots/"$2"/"$1".tar || return 1
  snapshot_start "$1"
}
part_take() {
  case "$1" in
    db)
      snapshot_run "$2" rw db 'umask 077 && export PGPASSWORD="$POSTGRES_PASSWORD" && pg_dump -h db -U app -Fc -f /snapshot/db.dump app'
      ;;
    *) return 1 ;;
  esac
}
part_restore() {
  case "$1" in
    db)
      snapshot_run "$2" ro db 'umask 077 && export PGPASSWORD="$POSTGRES_PASSWORD" && ( d="$(mktemp -d)" && trap '\''rm -rf "$d"'\'' EXIT && pg_restore -l /snapshot/db.dump > "$d/toc" && { ! grep -qE '\''^[0-9]+; [0-9]+ [0-9]+ (EVENT TRIGGER) '\'' "$d/toc" || { echo '\''PostgreSQL db has event triggers, and separate logins cannot run safely with them: OpsCrew changes the database as the superuser, which would run their code. Remove them with DROP EVENT TRIGGER, then try again.'\'' >&2; false; }; } && printf '\''%s\n'\'' '\''BEGIN;
SET LOCAL search_path = pg_catalog;
SET LOCAL log_statement = '\''\'\'''\''none'\''\'\'''\'';
SET LOCAL log_min_error_statement = '\''\'\'''\''panic'\''\'\'''\'';
DO $$
DECLARE taken text;
BEGIN
  SELECT r.rolname INTO taken FROM pg_roles r WHERE r.rolname IN ('\''\'\'''\''app_owner'\''\'\'''\'', '\''\'\'''\''app_runtime'\''\'\'''\'')
    AND (NOT r.rolcanlogin OR r.rolsuper OR r.rolinherit OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
      OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid))
    ORDER BY r.rolname LIMIT 1;
  IF taken IS NOT NULL THEN
    RAISE EXCEPTION '\''\'\'''\''The role % already exists in db with other rights than OpsCrew gives it. Drop or rename it, then deploy again.'\''\'\'''\'', taken;
  END IF;
END $$;
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''app_owner'\''\'\'''\'') AS create_owner,
  NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''app_runtime'\''\'\'''\'') AS create_runtime \gset
\if :create_owner
\getenv owner_password OPSCREW_OWNER_PASSWORD
CREATE ROLE app_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD :'\''\'\'''\''owner_password'\''\'\'''\'';
\endif
\if :create_runtime
\getenv runtime_password OPSCREW_RUNTIME_PASSWORD
CREATE ROLE app_runtime LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD :'\''\'\'''\''runtime_password'\''\'\'''\'';
\endif
COMMIT;'\'' | psql -X -q -v ON_ERROR_STOP=1 -h db -U app -d postgres && psql -X -q -v ON_ERROR_STOP=1 -h db -U app -d postgres -c "DROP DATABASE IF EXISTS app WITH (FORCE)" -c "CREATE DATABASE app" && { grep -E '\''^[0-9]+; [0-9]+ [0-9]+ (SCHEMA|EXTENSION|COMMENT - EXTENSION|COMMENT - SCHEMA) '\'' "$d/toc" || true; } > "$d/first" && pg_restore -h db -U app -d app --no-owner --single-transaction -L "$d/first" /snapshot/db.dump && printf '\''%s\n'\'' '\''BEGIN;
SET LOCAL search_path = pg_catalog;
ALTER DATABASE app OWNER TO app_owner;
SELECT format('\''\'\'''\''ALTER SCHEMA %I OWNER TO app_owner'\''\'\'''\'', n.nspname) FROM pg_namespace n
  WHERE n.nspowner IN ('\''\'\'''\''app'\''\'\'''\''::regrole, '\''\'\'''\''pg_database_owner'\''\'\'''\''::regrole) AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_namespace'\''\'\'''\''::regclass AND d.objid = n.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
  AND (n.nspname = '\''\'\'''\''public'\''\'\'''\'' OR NOT EXISTS (SELECT FROM pg_extension e JOIN pg_available_extension_versions v ON v.name = e.extname AND v.version = e.extversion WHERE e.extnamespace = n.oid AND v.schema = n.nspname))
UNION ALL
SELECT format('\''\'\'''\''ALTER %s %s OWNER TO app_owner'\''\'\'''\'', CASE c.relkind WHEN '\''\'\'''\''v'\''\'\'''\'' THEN '\''\'\'''\''VIEW'\''\'\'''\'' WHEN '\''\'\'''\''m'\''\'\'''\'' THEN '\''\'\'''\''MATERIALIZED VIEW'\''\'\'''\'' WHEN '\''\'\'''\''S'\''\'\'''\'' THEN '\''\'\'''\''SEQUENCE'\''\'\'''\'' WHEN '\''\'\'''\''f'\''\'\'''\'' THEN '\''\'\'''\''FOREIGN TABLE'\''\'\'''\'' ELSE '\''\'\'''\''TABLE'\''\'\'''\'' END, c.oid::regclass)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_class'\''\'\'''\''::regclass AND d.objid = c.oid AND (d.deptype = '\''\'\'''\''e'\''\'\'''\'' OR c.relkind = '\''\'\'''\''S'\''\'\'''\'' AND d.deptype IN ('\''\'\'''\''a'\''\'\'''\'', '\''\'\'''\''i'\''\'\'''\'')))
UNION ALL
SELECT format('\''\'\'''\''ALTER ROUTINE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regprocedure)
  FROM pg_proc o JOIN pg_namespace n ON n.oid = o.pronamespace
  WHERE o.proowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_proc'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TYPE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regtype)
  FROM pg_type o JOIN pg_namespace n ON n.oid = o.typnamespace
  WHERE o.typowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_type'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'') AND o.typtype IN ('\''\'\'''\''c'\''\'\'''\'', '\''\'\'''\''d'\''\'\'''\'', '\''\'\'''\''e'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''r'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''c'\''\'\'''\'' OR (SELECT c.relkind FROM pg_class c WHERE c.oid = o.typrelid) = '\''\'\'''\''c'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''m'\''\'\'''\'' OR current_setting('\''\'\'''\''server_version_num'\''\'\'''\'')::int < 170000)
UNION ALL
SELECT format('\''\'\'''\''ALTER COLLATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regcollation)
  FROM pg_collation o JOIN pg_namespace n ON n.oid = o.collnamespace
  WHERE o.collowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_collation'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER STATISTICS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I'\''\'\'''\'', n.nspname, o.stxname))
  FROM pg_statistic_ext o JOIN pg_namespace n ON n.oid = o.stxnamespace
  WHERE o.stxowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_statistic_ext'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH CONFIGURATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regconfig)
  FROM pg_ts_config o JOIN pg_namespace n ON n.oid = o.cfgnamespace
  WHERE o.cfgowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_config'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH DICTIONARY %s OWNER TO app_owner'\''\'\'''\'', o.oid::regdictionary)
  FROM pg_ts_dict o JOIN pg_namespace n ON n.oid = o.dictnamespace
  WHERE o.dictowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_dict'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR %s OWNER TO app_owner'\''\'\'''\'', o.oid::regoperator)
  FROM pg_operator o JOIN pg_namespace n ON n.oid = o.oprnamespace
  WHERE o.oprowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_operator'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR CLASS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opcname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opcmethod)))
  FROM pg_opclass o JOIN pg_namespace n ON n.oid = o.opcnamespace
  WHERE o.opcowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opclass'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR FAMILY %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opfname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opfmethod)))
  FROM pg_opfamily o JOIN pg_namespace n ON n.oid = o.opfnamespace
  WHERE o.opfowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opfamily'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER LARGE OBJECT %s OWNER TO app_owner'\''\'\'''\'', l.oid)
  FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app'\''\'\'''\''::regrole
\gexec
COMMIT;'\'' | psql -X -q -v ON_ERROR_STOP=1 -h db -U app -d app && printf '\''%s\n'\'' '\''SET search_path = pg_catalog;
SELECT CASE c.relkind WHEN '\''\'\'''\''S'\''\'\'''\'' THEN '\''\'\'''\''SEQUENCE SET '\''\'\'''\'' ELSE '\''\'\'''\''TABLE DATA '\''\'\'''\'' END
    || n.nspname || '\''\'\'''\'' '\''\'\'''\'' || c.relname || '\''\'\'''\'' '\''\'\'''\'' || pg_get_userbyid(c.relowner)
  FROM pg_extension e CROSS JOIN LATERAL unnest(e.extconfig) AS x(oid)
  JOIN pg_class c ON c.oid = x.oid JOIN pg_namespace n ON n.oid = c.relnamespace;'\'' | psql -X -q -v ON_ERROR_STOP=1 -At -h db -U app -d app > "$d/extension-tables" && { awk '\''FILENAME == ARGV[1] { t[$0]; next } { e = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", e) } (e in t) == 0'\'' "$d/extension-tables" "$d/toc" | grep -vE '\''^[0-9]+; [0-9]+ [0-9]+ (SCHEMA|EXTENSION|COMMENT - EXTENSION|COMMENT - SCHEMA|ACL|DEFAULT ACL) '\'' || true; } > "$d/owner" && PGPASSWORD="$OPSCREW_OWNER_PASSWORD" pg_restore -h db -U app_owner -d app --no-owner --single-transaction -L "$d/owner" /snapshot/db.dump && { grep -E '\''^[0-9]+; [0-9]+ [0-9]+ (ACL|DEFAULT ACL) '\'' "$d/toc"; awk '\''FILENAME == ARGV[1] { t[$0]; next } { e = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", e) } (e in t) == 1'\'' "$d/extension-tables" "$d/toc"; true; } > "$d/last" && pg_restore -h db -U app -d app --single-transaction -L "$d/last" /snapshot/db.dump && printf '\''%s\n'\'' '\''BEGIN;
SET LOCAL search_path = pg_catalog;
ALTER DATABASE app OWNER TO app_owner;
SELECT format('\''\'\'''\''ALTER SCHEMA %I OWNER TO app_owner'\''\'\'''\'', n.nspname) FROM pg_namespace n
  WHERE n.nspowner IN ('\''\'\'''\''app'\''\'\'''\''::regrole, '\''\'\'''\''pg_database_owner'\''\'\'''\''::regrole) AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_namespace'\''\'\'''\''::regclass AND d.objid = n.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
  AND (n.nspname = '\''\'\'''\''public'\''\'\'''\'' OR NOT EXISTS (SELECT FROM pg_extension e JOIN pg_available_extension_versions v ON v.name = e.extname AND v.version = e.extversion WHERE e.extnamespace = n.oid AND v.schema = n.nspname))
UNION ALL
SELECT format('\''\'\'''\''ALTER %s %s OWNER TO app_owner'\''\'\'''\'', CASE c.relkind WHEN '\''\'\'''\''v'\''\'\'''\'' THEN '\''\'\'''\''VIEW'\''\'\'''\'' WHEN '\''\'\'''\''m'\''\'\'''\'' THEN '\''\'\'''\''MATERIALIZED VIEW'\''\'\'''\'' WHEN '\''\'\'''\''S'\''\'\'''\'' THEN '\''\'\'''\''SEQUENCE'\''\'\'''\'' WHEN '\''\'\'''\''f'\''\'\'''\'' THEN '\''\'\'''\''FOREIGN TABLE'\''\'\'''\'' ELSE '\''\'\'''\''TABLE'\''\'\'''\'' END, c.oid::regclass)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_class'\''\'\'''\''::regclass AND d.objid = c.oid AND (d.deptype = '\''\'\'''\''e'\''\'\'''\'' OR c.relkind = '\''\'\'''\''S'\''\'\'''\'' AND d.deptype IN ('\''\'\'''\''a'\''\'\'''\'', '\''\'\'''\''i'\''\'\'''\'')))
UNION ALL
SELECT format('\''\'\'''\''ALTER ROUTINE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regprocedure)
  FROM pg_proc o JOIN pg_namespace n ON n.oid = o.pronamespace
  WHERE o.proowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_proc'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TYPE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regtype)
  FROM pg_type o JOIN pg_namespace n ON n.oid = o.typnamespace
  WHERE o.typowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_type'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'') AND o.typtype IN ('\''\'\'''\''c'\''\'\'''\'', '\''\'\'''\''d'\''\'\'''\'', '\''\'\'''\''e'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''r'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''c'\''\'\'''\'' OR (SELECT c.relkind FROM pg_class c WHERE c.oid = o.typrelid) = '\''\'\'''\''c'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''m'\''\'\'''\'' OR current_setting('\''\'\'''\''server_version_num'\''\'\'''\'')::int < 170000)
UNION ALL
SELECT format('\''\'\'''\''ALTER COLLATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regcollation)
  FROM pg_collation o JOIN pg_namespace n ON n.oid = o.collnamespace
  WHERE o.collowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_collation'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER STATISTICS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I'\''\'\'''\'', n.nspname, o.stxname))
  FROM pg_statistic_ext o JOIN pg_namespace n ON n.oid = o.stxnamespace
  WHERE o.stxowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_statistic_ext'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH CONFIGURATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regconfig)
  FROM pg_ts_config o JOIN pg_namespace n ON n.oid = o.cfgnamespace
  WHERE o.cfgowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_config'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH DICTIONARY %s OWNER TO app_owner'\''\'\'''\'', o.oid::regdictionary)
  FROM pg_ts_dict o JOIN pg_namespace n ON n.oid = o.dictnamespace
  WHERE o.dictowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_dict'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR %s OWNER TO app_owner'\''\'\'''\'', o.oid::regoperator)
  FROM pg_operator o JOIN pg_namespace n ON n.oid = o.oprnamespace
  WHERE o.oprowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_operator'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR CLASS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opcname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opcmethod)))
  FROM pg_opclass o JOIN pg_namespace n ON n.oid = o.opcnamespace
  WHERE o.opcowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opclass'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR FAMILY %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opfname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opfmethod)))
  FROM pg_opfamily o JOIN pg_namespace n ON n.oid = o.opfnamespace
  WHERE o.opfowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opfamily'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER LARGE OBJECT %s OWNER TO app_owner'\''\'\'''\'', l.oid)
  FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app'\''\'\'''\''::regrole
\gexec
REVOKE TEMPORARY ON DATABASE app FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
SELECT NOT EXISTS (SELECT FROM pg_default_acl d WHERE d.defaclrole = '\''\'\'''\''app_owner'\''\'\'''\''::regrole) AS first_grants \gset
\if :first_grants
SELECT format('\''\'\'''\''GRANT USAGE ON SCHEMA %I TO app_runtime'\''\'\'''\'', n.nspname) FROM pg_namespace n
  WHERE n.nspowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
UNION ALL
SELECT CASE c.relkind WHEN '\''\'\'''\''S'\''\'\'''\'' THEN format('\''\'\'''\''GRANT USAGE, SELECT ON SEQUENCE %s TO app_runtime'\''\'\'''\'', c.oid::regclass)
  ELSE format('\''\'\'''\''GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO app_runtime'\''\'\'''\'', c.oid::regclass) END
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''GRANT SELECT, UPDATE ON LARGE OBJECT %s TO app_runtime'\''\'\'''\'', l.oid)
  FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole
\gexec
\endif
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT USAGE, SELECT ON SEQUENCES TO app_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT USAGE ON SCHEMAS TO app_runtime;
COMMIT;'\'' | psql -X -q -v ON_ERROR_STOP=1 -h db -U app -d app )'
      ;;
    *) return 1 ;;
  esac
}
snapshot_running() {
  if [ -f .env ]; then
    sed -n 's/^APP_IMAGE=.*@sha256:\([0-9a-f]\{64\}\)$/\1/p' .env
  elif [ -f .running ]; then
    sed -n 's/^[^=]*@sha256:\([0-9a-f]\{64\}\)$/\1/p' .running
  fi
}
snapshot_version() {
  _version="$(snapshot_running)"
  if [ -z "$_version" ] && [ -f .env ]; then
    _version_image="$(sed -n 's/^APP_IMAGE=//p' .env)"
    case "$_version_image" in
      "" | *@sha256:*) ;;
      *) _version="$(docker image inspect --format '{{.Id}}' "$_version_image" 2> /dev/null | sed -n 's/^sha256:\([0-9a-f]\{64\}\)$/\1/p')" ;;
    esac
  fi
  echo "$_version"
}
snapshot_about() {
  _about_version=""
  if [ -n "$4" ]; then _about_version="sha256:$4"; fi
  printf '{"id":"%s","kind":"%s","taken":"%s","version":"%s","services":[' "$1" "$2" "$3" "$_about_version"
  _about_folder="$5"
  shift 5
  _about_sep=""
  for _about_part in $SNAPSHOT_PARTS; do
    printf %s "$_about_sep"
    _about_sep=","
    case " $* " in
      *" $_about_part "*)
        _about_file="$(part_file "$_about_part")"
        _about_image="$(part_image "$_about_part")"
        if [ -n "$_about_image" ]; then _about_image=",\"image\":\"$_about_image\""; fi
        _about_generation=""
        case " $SNAPSHOT_ONLINE " in *" $_about_part "*) ;; *) if [ -f .snapshots/generations ]; then _about_generation="$(awk -v s="$_about_part" '$1 == s && $2 ~ /^[1-9][0-9]*$/ { g = $2 } END { if (g != "") print g }' .snapshots/generations)"; fi ;; esac
        if [ -n "$_about_generation" ]; then _about_generation=",\"generation\":$_about_generation"; fi
        printf '{"name":"%s","kind":"%s","file":"%s","size":%s%s%s}' "$_about_part" "$(part_kind "$_about_part")" "$_about_file" "$(wc -c < "$_about_folder/$_about_file" | tr -d ' ')" "$_about_image" "$_about_generation" ;;
      *) printf '{"name":"%s","kind":"%s","skipped":true}' "$_about_part" "$(part_kind "$_about_part")" ;;
    esac
  done
  printf ']}\n'
}
snapshot_take() {
  _take_id="$1"; _take_kind="$2"; _take_version="$3"; shift 3
  _take_folder="$_take_id.partial"
  if [ "$_take_kind" = manual ]; then _take_folder="$_take_id.taking"; fi
  _take_in=.snapshots/"$_take_folder"
  (umask 077 && mkdir -p .snapshots && rm -rf .snapshots/*.partial .snapshots/*.taking && mkdir "$_take_in" && : > .snapshots/snapshot.log) || return 1
  snapshot_room || return 2
  _take_done=""
  for _take_part in "$@"; do
    _take_rc=0
    (umask 077; part_take "$_take_part" "$_take_folder") || _take_rc=$?
    if [ "$_take_rc" -eq 3 ]; then
      rm -f "$_take_in"/"$(part_file "$_take_part")"
    elif [ "$_take_rc" -ne 0 ]; then
      printf 'The copy of %s failed.\n' "$_take_part" >&2
      rm -rf "$_take_in"
      return 1
    else
      _take_done="$_take_done $_take_part"
    fi
    snapshot_room || return 2
  done
  _taken="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  (umask 077 && echo "$_taken" > "$_take_in"/taken && snapshot_about "$_take_id" "$_take_kind" "$_taken" "$_take_version" "$_take_in" $_take_done > "$_take_in"/about.json) || return 1
  rm -rf .snapshots/"$_take_id" && mv "$_take_in" .snapshots/"$_take_id"
}
snapshot_complete() {
  [ -f .snapshots/"$1"/about.json ] || return 1
  for _complete_file in $(grep -o '"file":"[^"]*"' .snapshots/"$1"/about.json | cut -d '"' -f 4); do
    [ -f .snapshots/"$1"/"$_complete_file" ] || return 1
  done
}
snapshot_parts() {
  for _listed in $SNAPSHOT_PARTS; do
    if [ -f .snapshots/"$1"/"$(part_file "$_listed")" ]; then echo "$_listed"; fi
  done
}
snapshot_restore() {
  _restore_id="$1"; shift
  if [ "$#" -eq 0 ]; then set -- $(snapshot_parts "$_restore_id"); fi
  for _restore_part in "$@"; do
    part_restore "$_restore_part" "$_restore_id" || return 1
  done
}
snapshot_usage() {
  echo 'Usage: sh snapshot.sh take <manual|release|scheduled> [--skip <service>]... [--stop <service>]... [--id <id>] [--version sha256:<hex>] | restore <id> [--only <service>] [--no-wait <service>]... | list | delete <id> | offsite <id>' >&2
}
snapshot_id() {
  case "$1" in
    "" | *[!0-9A-Za-z]*) echo 'A snapshot'\''s id has only letters and digits.' >&2; return 1 ;;
  esac
}
snapshot_known() {
  case " $SNAPSHOT_PARTS " in *" $1 "*) return 0 ;; esac
  printf '%s is no service with data on the server standby.\n' "$1" >&2
  return 1
}
snapshot_new_id() {
  _new="$(date -u +%Y%m%dT%H%M%SZ)"
  while [ -e .snapshots/"$_new" ]; do sleep 1; _new="$(date -u +%Y%m%dT%H%M%SZ)"; done
  echo "$_new"
}
snapshot_rotation_held() {
  _holder="held $(cat .snapshots/.held 2> /dev/null || true)"
  case "$_holder" in "held rotation "*) printf '%sa credential rotation holds the app (the rotation of the plan %s), so its services may have new values the app does not use yet: finish the rotation with opscrew rotate, or put the old values back with opscrew rotate --undo, then try again.\n' "$1" "${_holder#held rotation }" >&2; return 0 ;; esac
  return 1
}
snapshot_cmd_take() {
  _kind="${1:-}"
  case "$_kind" in manual | release | scheduled) shift ;; *) snapshot_usage; return 1 ;; esac
  if [ "$_kind" = manual ] && snapshot_rotation_held 'OpsCrew took no snapshot: '; then return 1; fi
  case "$_kind" in
    release) _stop='' ;;
    scheduled) _stop='' ;;
    *) _stop="" ;;
  esac
  _skip=""; _id=""; _hex="$(snapshot_version)"
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || { snapshot_usage; return 1; }
    case "$1" in
      --skip) snapshot_known "$2" || return 1; _skip="$_skip $2" ;;
      --stop)
        snapshot_known "$2" || return 1
        case " $SNAPSHOT_ONLINE " in *" $2 "*)
          printf '%s is copied while it runs, so it never stops: leave out --stop %s.\n' "$2" "$2" >&2
          return 1 ;;
        esac
        _stop="$_stop $2" ;;
      --id) snapshot_id "$2" || return 1; _id="$2" ;;
      --version)
        case "$2" in sha256:*) _hex="${2#sha256:}" ;; *) _hex="" ;; esac
        case "$_hex" in *[!0-9a-f]*) _hex="" ;; esac
        if [ "${#_hex}" -ne 64 ]; then
          echo '--version needs an image digest: sha256: and 64 lower-case hexadecimal digits.' >&2
          return 1
        fi ;;
      *) snapshot_usage; return 1 ;;
    esac
    shift 2
  done
  case "$_kind" in
    release)
      if [ -z "$_hex" ]; then
        echo 'No version runs here by its image digest (the app'\''s .env, or .running on an extra server), and no --version names one, so there is no release to take a snapshot of.' >&2
        return 1
      fi
      _id="${_id:-$_hex}" ;;
    scheduled)
      echo 'Scheduled snapshots are off (snapshots.schedule in opscrew/plan.yaml).' >&2
      return 1 ;;
    *)
      if [ -n "$_id" ] && [ -e .snapshots/"$_id" ]; then
        printf 'There is already a snapshot %s on the server standby.\n' "$_id" >&2
        return 1
      fi
      _id="${_id:-$(snapshot_new_id)}" ;;
  esac
  _parts=""
  for _each in $SNAPSHOT_PARTS; do
    case " $_skip " in *" $_each "*) continue ;; esac
    case " $SNAPSHOT_ONLINE $_stop " in *" $_each "*) _parts="$_parts $_each"; continue ;; esac
    case "$_kind" in
      manual) printf '%s was left out: it must stop for its copy. Name it with --stop %s to stop it for its copy.\n' "$_each" "$_each" >&2 ;;
      release) printf '%s was left out of the snapshot before this release: it must stop for its copy. Name it in deploy.snapshotStop in opscrew/plan.yaml to copy it before each release.\n' "$_each" >&2 ;;
      scheduled) printf '%s was left out of the scheduled snapshot: it must stop for its copy. Name it in snapshots.schedule.stop in opscrew/plan.yaml to copy it on the schedule.\n' "$_each" >&2 ;;
    esac
  done
  _rc=0
  snapshot_take "$_id" "$_kind" "$_hex" $_parts || _rc=$?
  if [ "$_rc" -eq 2 ]; then
    printf 'The disk that holds %s has less than 1 GiB or 10%% free, so OpsCrew took no snapshot. Free some space, or delete snapshots you no longer need (opscrew snapshot delete).\n' "$APPS_DIR"/nextjs-postgres-demo >&2
    return 2
  fi
  if [ "$_rc" -ne 0 ]; then
    printf 'OpsCrew took no snapshot. The output of the copies stays on the server in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo >&2
    return 1
  fi
  case "$_kind" in
    release)
      for _each in .snapshots/*/taken; do
        _folder="${_each%/taken}"
        case "${_folder#.snapshots/}" in *[!0-9a-f]*) continue ;; esac
        if [ -f "$_each" ]; then echo "$(cat "$_each") $_folder"; fi
      done | sort -r | sed '1,3d' | while read -r _ _folder; do rm -rf "$_folder"; done
      ;;
  esac
  echo "$_id"
}
snapshot_cmd_restore() {
  [ "$#" -ge 1 ] || { snapshot_usage; return 1; }
  _id="$1"
  shift
  snapshot_id "$_id" || return 1
  _only=""; _nowait=""
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || { snapshot_usage; return 1; }
    snapshot_known "$2" || return 1
    case "$1" in
      --only) [ -z "$_only" ] || { snapshot_usage; return 1; }; _only="$2" ;;
      --no-wait) _nowait="$_nowait $2" ;;
      *) snapshot_usage; return 1 ;;
    esac
    shift 2
  done
  if [ ! -f .restore-snapshot ]; then
    echo 'A restore needs its one-time approval on this server (.restore-snapshot), which opscrew restore writes once you approve it, so nothing was changed. Run opscrew restore.' >&2
    return 1
  fi
  approved=""; choice=""; expiry=""; kept=""
  read -r approved choice expiry kept < .restore-snapshot || true
  rm -f .restore-snapshot
  if [ "$approved" != "$_id" ] || [ "$choice" != "${_only:--}" ]; then
    echo 'The one-time approval on this server (.restore-snapshot) is for another restore, so OpsCrew removed it and changed nothing. Run opscrew restore again.' >&2
    return 1
  fi
  case "$expiry" in "" | *[!0-9]* | ???????????*) expiry=0 ;; esac
  if [ "$expiry" -le "$(date +%s)" ]; then
    echo 'The one-time approval of this restore expired before it started, so nothing was changed. Run opscrew restore again.' >&2
    return 1
  fi
  if snapshot_rotation_held 'OpsCrew changed nothing: '; then return 1; fi
  if ! snapshot_complete "$_id"; then
    printf 'The snapshot %s is not complete on this server, so nothing was changed.\n' "$_id" >&2
    return 1
  fi
  if [ -z "$_only" ]; then
    _parts="$(snapshot_parts "$_id")"
  elif [ -f .snapshots/"$_id"/"$(part_file "$_only")" ]; then
    _parts="$_only"
  else
    printf 'The snapshot %s holds no copy of %s, so nothing was changed.\n' "$_id" "$_only" >&2
    return 1
  fi
  _saved="$(snapshot_new_id)"
  _rc=0
  snapshot_take "$_saved" manual "$(snapshot_version)" $_parts || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    if [ "$_rc" -eq 2 ]; then
      printf 'The disk that holds %s has too little free space to copy the current data before the restore, so nothing was changed. Free some space and run opscrew restore again.\n' "$APPS_DIR"/nextjs-postgres-demo >&2
    else
      printf 'OpsCrew could not copy the current data before the restore, so nothing was changed. The output of the copies and restores stays on the server in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$APPS_DIR"/nextjs-postgres-demo >&2
    fi
    return 1
  fi
  echo "saved $_saved"
  SNAPSHOT_NO_WAIT="$_nowait"
  if snapshot_restore "$_id" $_parts; then
    SNAPSHOT_NO_WAIT=""
    printf 'OpsCrew restored the snapshot %s. The data from just before the restore is the snapshot %s.\n' "$_id" "$_saved" >&2
    return 0
  fi
  SNAPSHOT_NO_WAIT=""
  if snapshot_restore "$_saved" $_parts; then
    printf 'Restoring the snapshot %s failed, so OpsCrew put the data back as it was before the restore (the snapshot %s): nothing changed. The output of the copies and restores stays on the server in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$_id" "$_saved" "$APPS_DIR"/nextjs-postgres-demo >&2
    return 1
  fi
  printf 'Restoring the snapshot %s failed, and putting the data back as it was before the restore failed too, so it may be partly changed. The copy from just before the restore stays in %s/.snapshots/%s: restore it with opscrew restore %s once the cause is fixed. The output of the copies and restores stays on the server in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here).\n' "$_id" "$APPS_DIR"/nextjs-postgres-demo "$_saved" "$_saved" "$APPS_DIR"/nextjs-postgres-demo >&2
  return 5
}
if [ "${OPSCREW_SNAPSHOT_FUNCTIONS:-}" = 1 ]; then return 0; fi
case "${1:-}" in
  list)
    for _each in .snapshots/*/about.json; do
      case "$_each" in *.partial/* | *.taking/*) continue ;; esac
      if [ -f "$_each" ]; then cat "$_each"; fi
    done ;;
  offsite)
    [ "$#" -eq 2 ] || { snapshot_usage; exit 1; }
    snapshot_id "$2" ;;
  take | restore | delete)
    exec 7> .start.lock
    flock 7
    _command="$1"
    shift
    case "$_command" in
      take) snapshot_cmd_take "$@" ;;
      restore) snapshot_cmd_restore "$@" ;;
      delete)
        [ "$#" -eq 1 ] || { snapshot_usage; exit 1; }
        snapshot_id "$1"
        if [ ! -d .snapshots/"$1" ]; then
          printf 'There is no snapshot %s on the server standby.\n' "$1" >&2
          exit 1
        fi
        rm -rf .snapshots/"$1" ;;
    esac ;;
  *)
    snapshot_usage
    exit 1 ;;
esac
SNAPSHOT
ssh "${ssh_opts[@]}" "deploy@${HOST}" sh -s -- "$IMAGE" "$MODE" "$RUNNING" <<'REMOTE'
APPS_DIR="${OPSCREW_APPS_DIR:-/srv/apps}"
EDGE_DIR="${OPSCREW_EDGE_DIR:-/srv/edge}"
set -eu
cd "$APPS_DIR"/nextjs-postgres-demo
rm -f .database.changed
target="${1:-}"
MODE="${2:-}"
running="${3:-}"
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
if [ -z "$target" ] || ! image_ref "$target" || ! image_ref "$running" || { [ "$MODE" != deploy ] && [ "$MODE" != rollback ]; }; then
  echo '::error::The deploy step of the server standby was given no image digests or mode it can use, so nothing changed there. Run the workflow again.'
  exit 1
fi
docker compose pull
if [ "$MODE" = deploy ] && [ -n "$running" ] && [ "${running##*@sha256:}" != "${target##*@sha256:}" ]; then
  skip=""
  for part in db; do
    if [ -z "$(docker compose ps -aq "$part")" ]; then skip="$skip --skip $part"; fi
  done
  snap=0
  sh ./snapshot.sh take release --version "sha256:${running##*@sha256:}" $skip > /dev/null || snap=$?
  case "$snap" in
    0) echo 'OpsCrew took a snapshot of the data on the server standby before this release: a rollback to the previous version can restore it.' ;;
    2) printf '::warning::The disk that holds %s on the server standby has less than 1 GiB or 10%% free, so OpsCrew takes no snapshot of the data there this time, and a rollback can'\''t restore it to this moment. Free some space, or keep fewer snapshots (deploy.keepSnapshots in opscrew/plan.yaml).\n' "$APPS_DIR"/nextjs-postgres-demo ;;
    *)
      printf '::error::The snapshot of the data on the server standby before this release failed, so the new version was not started and the previous version keeps serving. The output of the copies and restores stays on the server standby in %s/.snapshots/snapshot.log (it can quote data, so it is not printed here). Fix its cause and push again, or set deploy.snapshots: false in opscrew/plan.yaml to deploy without snapshots.\n' "$APPS_DIR"/nextjs-postgres-demo
      exit 1 ;;
  esac
fi
docker compose up -d --wait --remove-orphans
published() { [ "$(docker compose port "$1" "$2" 2> /dev/null)" = "$3" ]; }
if ! published db 5432 10.206.244.3:5432; then
  echo '::warning::The db service on the server standby was running without its port 10.206.244.3:5432 on the private network (Docker starts it so when the network was not up yet), so OpsCrew recreated it.'
  docker compose up -d --force-recreate --no-deps --wait db
  if ! published db 5432 10.206.244.3:5432; then
    echo '::error::The db service on the server standby is still not published on 10.206.244.3:5432 after OpsCrew recreated it, so the deploy stopped before the app changed. Check that the private network is up on that server (opscrew status), then deploy again.'
    exit 1
  fi
fi
if ! docker compose exec -T db 'sh' '-c' '[ "$(printf '\''%s\n'\'' '\''SET search_path = pg_catalog;
SELECT (
  (SELECT count(*) FROM pg_roles r WHERE r.rolname IN ('\''\'\'''\''app_owner'\''\'\'''\'', '\''\'\'''\''app_runtime'\''\'\'''\'') AND r.rolcanlogin
    AND NOT (r.rolsuper OR r.rolinherit OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
    AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid)) = 2
  AND (SELECT d.datdba FROM pg_database d WHERE d.datname = '\''\'\'''\''app'\''\'\'''\'') = to_regrole('\''\'\'''\''app_owner'\''\'\'''\'')
  AND (SELECT n.nspowner FROM pg_namespace n WHERE n.nspname = '\''\'\'''\''public'\''\'\'''\'') = to_regrole('\''\'\'''\''app_owner'\''\'\'''\'')
  AND NOT EXISTS (
    SELECT format('\''\'\'''\''ALTER SCHEMA %I OWNER TO app_owner'\''\'\'''\'', n.nspname) FROM pg_namespace n
      WHERE n.nspowner IN ('\''\'\'''\''app'\''\'\'''\''::regrole, '\''\'\'''\''pg_database_owner'\''\'\'''\''::regrole) AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
      AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_namespace'\''\'\'''\''::regclass AND d.objid = n.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
      AND (n.nspname = '\''\'\'''\''public'\''\'\'''\'' OR NOT EXISTS (SELECT FROM pg_extension e JOIN pg_available_extension_versions v ON v.name = e.extname AND v.version = e.extversion WHERE e.extnamespace = n.oid AND v.schema = n.nspname))
    UNION ALL
    SELECT format('\''\'\'''\''ALTER %s %s OWNER TO app_owner'\''\'\'''\'', CASE c.relkind WHEN '\''\'\'''\''v'\''\'\'''\'' THEN '\''\'\'''\''VIEW'\''\'\'''\'' WHEN '\''\'\'''\''m'\''\'\'''\'' THEN '\''\'\'''\''MATERIALIZED VIEW'\''\'\'''\'' WHEN '\''\'\'''\''S'\''\'\'''\'' THEN '\''\'\'''\''SEQUENCE'\''\'\'''\'' WHEN '\''\'\'''\''f'\''\'\'''\'' THEN '\''\'\'''\''FOREIGN TABLE'\''\'\'''\'' ELSE '\''\'\'''\''TABLE'\''\'\'''\'' END, c.oid::regclass)
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
      AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_class'\''\'\'''\''::regclass AND d.objid = c.oid AND (d.deptype = '\''\'\'''\''e'\''\'\'''\'' OR c.relkind = '\''\'\'''\''S'\''\'\'''\'' AND d.deptype IN ('\''\'\'''\''a'\''\'\'''\'', '\''\'\'''\''i'\''\'\'''\'')))
    UNION ALL
    SELECT format('\''\'\'''\''ALTER ROUTINE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regprocedure)
      FROM pg_proc o JOIN pg_namespace n ON n.oid = o.pronamespace
      WHERE o.proowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_proc'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER TYPE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regtype)
      FROM pg_type o JOIN pg_namespace n ON n.oid = o.typnamespace
      WHERE o.typowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_type'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'') AND o.typtype IN ('\''\'\'''\''c'\''\'\'''\'', '\''\'\'''\''d'\''\'\'''\'', '\''\'\'''\''e'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''r'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''c'\''\'\'''\'' OR (SELECT c.relkind FROM pg_class c WHERE c.oid = o.typrelid) = '\''\'\'''\''c'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''m'\''\'\'''\'' OR current_setting('\''\'\'''\''server_version_num'\''\'\'''\'')::int < 170000)
    UNION ALL
    SELECT format('\''\'\'''\''ALTER COLLATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regcollation)
      FROM pg_collation o JOIN pg_namespace n ON n.oid = o.collnamespace
      WHERE o.collowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_collation'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER STATISTICS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I'\''\'\'''\'', n.nspname, o.stxname))
      FROM pg_statistic_ext o JOIN pg_namespace n ON n.oid = o.stxnamespace
      WHERE o.stxowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_statistic_ext'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER TEXT SEARCH CONFIGURATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regconfig)
      FROM pg_ts_config o JOIN pg_namespace n ON n.oid = o.cfgnamespace
      WHERE o.cfgowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_config'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER TEXT SEARCH DICTIONARY %s OWNER TO app_owner'\''\'\'''\'', o.oid::regdictionary)
      FROM pg_ts_dict o JOIN pg_namespace n ON n.oid = o.dictnamespace
      WHERE o.dictowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_dict'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER OPERATOR %s OWNER TO app_owner'\''\'\'''\'', o.oid::regoperator)
      FROM pg_operator o JOIN pg_namespace n ON n.oid = o.oprnamespace
      WHERE o.oprowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_operator'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER OPERATOR CLASS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opcname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opcmethod)))
      FROM pg_opclass o JOIN pg_namespace n ON n.oid = o.opcnamespace
      WHERE o.opcowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opclass'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER OPERATOR FAMILY %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opfname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opfmethod)))
      FROM pg_opfamily o JOIN pg_namespace n ON n.oid = o.opfnamespace
      WHERE o.opfowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opfamily'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
    UNION ALL
    SELECT format('\''\'\'''\''ALTER LARGE OBJECT %s OWNER TO app_owner'\''\'\'''\'', l.oid)
      FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app'\''\'\'''\''::regrole
  )
  AND NOT has_database_privilege('\''\'\'''\''public'\''\'\'''\'', '\''\'\'''\''app'\''\'\'''\'', '\''\'\'''\''TEMPORARY'\''\'\'''\'')
  AND NOT has_schema_privilege('\''\'\'''\''public'\''\'\'''\'', '\''\'\'''\''public'\''\'\'''\'', '\''\'\'''\''USAGE, CREATE'\''\'\'''\'')
  AND (SELECT count(*) FROM pg_default_acl d, aclexplode(d.defaclacl) a
    WHERE d.defaclrole = to_regrole('\''\'\'''\''app_owner'\''\'\'''\'') AND d.defaclnamespace = 0 AND a.grantee = to_regrole('\''\'\'''\''app_runtime'\''\'\'''\'')
    AND (d.defaclobjtype, a.privilege_type) IN (('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''SELECT'\''\'\'''\''), ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''INSERT'\''\'\'''\''), ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''UPDATE'\''\'\'''\''),
      ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''DELETE'\''\'\'''\''), ('\''\'\'''\''S'\''\'\'''\'', '\''\'\'''\''USAGE'\''\'\'''\''), ('\''\'\'''\''S'\''\'\'''\'', '\''\'\'''\''SELECT'\''\'\'''\''), ('\''\'\'''\''n'\''\'\'''\'', '\''\'\'''\''USAGE'\''\'\'''\''))) = 7
) IS TRUE;'\'' | psql -X -q -v ON_ERROR_STOP=1 -At -U app -d app)" = t ]' < /dev/null > /dev/null 2>&1; then
  if ! (umask 077; docker compose exec -T db 'sh' '-c' 'printf '\''%s\n'\'' '\''BEGIN;
SET LOCAL search_path = pg_catalog;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_event_trigger) THEN RAISE EXCEPTION '\''\'\'''\''PostgreSQL db has event triggers, and separate logins cannot run safely with them: OpsCrew changes the database as the superuser, which would run their code. Remove them with DROP EVENT TRIGGER, then try again.'\''\'\'''\''; END IF;
END $$;
SET LOCAL log_statement = '\''\'\'''\''none'\''\'\'''\'';
SET LOCAL log_min_error_statement = '\''\'\'''\''panic'\''\'\'''\'';
DO $$
DECLARE taken text;
BEGIN
  SELECT r.rolname INTO taken FROM pg_roles r WHERE r.rolname IN ('\''\'\'''\''app_owner'\''\'\'''\'', '\''\'\'''\''app_runtime'\''\'\'''\'')
    AND (NOT r.rolcanlogin OR r.rolsuper OR r.rolinherit OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
      OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid))
    ORDER BY r.rolname LIMIT 1;
  IF taken IS NOT NULL THEN
    RAISE EXCEPTION '\''\'\'''\''The role % already exists in db with other rights than OpsCrew gives it. Drop or rename it, then deploy again.'\''\'\'''\'', taken;
  END IF;
END $$;
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''app_owner'\''\'\'''\'') AS create_owner,
  NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''app_runtime'\''\'\'''\'') AS create_runtime \gset
\if :create_owner
\getenv owner_password OPSCREW_OWNER_PASSWORD
CREATE ROLE app_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD :'\''\'\'''\''owner_password'\''\'\'''\'';
\endif
\if :create_runtime
\getenv runtime_password OPSCREW_RUNTIME_PASSWORD
CREATE ROLE app_runtime LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD :'\''\'\'''\''runtime_password'\''\'\'''\'';
\endif
ALTER DATABASE app OWNER TO app_owner;
SELECT format('\''\'\'''\''ALTER SCHEMA %I OWNER TO app_owner'\''\'\'''\'', n.nspname) FROM pg_namespace n
  WHERE n.nspowner IN ('\''\'\'''\''app'\''\'\'''\''::regrole, '\''\'\'''\''pg_database_owner'\''\'\'''\''::regrole) AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_namespace'\''\'\'''\''::regclass AND d.objid = n.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
  AND (n.nspname = '\''\'\'''\''public'\''\'\'''\'' OR NOT EXISTS (SELECT FROM pg_extension e JOIN pg_available_extension_versions v ON v.name = e.extname AND v.version = e.extversion WHERE e.extnamespace = n.oid AND v.schema = n.nspname))
UNION ALL
SELECT format('\''\'\'''\''ALTER %s %s OWNER TO app_owner'\''\'\'''\'', CASE c.relkind WHEN '\''\'\'''\''v'\''\'\'''\'' THEN '\''\'\'''\''VIEW'\''\'\'''\'' WHEN '\''\'\'''\''m'\''\'\'''\'' THEN '\''\'\'''\''MATERIALIZED VIEW'\''\'\'''\'' WHEN '\''\'\'''\''S'\''\'\'''\'' THEN '\''\'\'''\''SEQUENCE'\''\'\'''\'' WHEN '\''\'\'''\''f'\''\'\'''\'' THEN '\''\'\'''\''FOREIGN TABLE'\''\'\'''\'' ELSE '\''\'\'''\''TABLE'\''\'\'''\'' END, c.oid::regclass)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
  AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_class'\''\'\'''\''::regclass AND d.objid = c.oid AND (d.deptype = '\''\'\'''\''e'\''\'\'''\'' OR c.relkind = '\''\'\'''\''S'\''\'\'''\'' AND d.deptype IN ('\''\'\'''\''a'\''\'\'''\'', '\''\'\'''\''i'\''\'\'''\'')))
UNION ALL
SELECT format('\''\'\'''\''ALTER ROUTINE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regprocedure)
  FROM pg_proc o JOIN pg_namespace n ON n.oid = o.pronamespace
  WHERE o.proowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_proc'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TYPE %s OWNER TO app_owner'\''\'\'''\'', o.oid::regtype)
  FROM pg_type o JOIN pg_namespace n ON n.oid = o.typnamespace
  WHERE o.typowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_type'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'') AND o.typtype IN ('\''\'\'''\''c'\''\'\'''\'', '\''\'\'''\''d'\''\'\'''\'', '\''\'\'''\''e'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''r'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''c'\''\'\'''\'' OR (SELECT c.relkind FROM pg_class c WHERE c.oid = o.typrelid) = '\''\'\'''\''c'\''\'\'''\'') AND (o.typtype <> '\''\'\'''\''m'\''\'\'''\'' OR current_setting('\''\'\'''\''server_version_num'\''\'\'''\'')::int < 170000)
UNION ALL
SELECT format('\''\'\'''\''ALTER COLLATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regcollation)
  FROM pg_collation o JOIN pg_namespace n ON n.oid = o.collnamespace
  WHERE o.collowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_collation'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER STATISTICS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I'\''\'\'''\'', n.nspname, o.stxname))
  FROM pg_statistic_ext o JOIN pg_namespace n ON n.oid = o.stxnamespace
  WHERE o.stxowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_statistic_ext'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH CONFIGURATION %s OWNER TO app_owner'\''\'\'''\'', o.oid::regconfig)
  FROM pg_ts_config o JOIN pg_namespace n ON n.oid = o.cfgnamespace
  WHERE o.cfgowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_config'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER TEXT SEARCH DICTIONARY %s OWNER TO app_owner'\''\'\'''\'', o.oid::regdictionary)
  FROM pg_ts_dict o JOIN pg_namespace n ON n.oid = o.dictnamespace
  WHERE o.dictowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_ts_dict'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR %s OWNER TO app_owner'\''\'\'''\'', o.oid::regoperator)
  FROM pg_operator o JOIN pg_namespace n ON n.oid = o.oprnamespace
  WHERE o.oprowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_operator'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR CLASS %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opcname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opcmethod)))
  FROM pg_opclass o JOIN pg_namespace n ON n.oid = o.opcnamespace
  WHERE o.opcowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opclass'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER OPERATOR FAMILY %s OWNER TO app_owner'\''\'\'''\'', format('\''\'\'''\''%I.%I USING %I'\''\'\'''\'', n.nspname, o.opfname, (SELECT a.amname FROM pg_am a WHERE a.oid = o.opfmethod)))
  FROM pg_opfamily o JOIN pg_namespace n ON n.oid = o.opfnamespace
  WHERE o.opfowner = '\''\'\'''\''app'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = '\''\'\'''\''pg_opfamily'\''\'\'''\''::regclass AND d.objid = o.oid AND d.deptype = '\''\'\'''\''e'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''ALTER LARGE OBJECT %s OWNER TO app_owner'\''\'\'''\'', l.oid)
  FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app'\''\'\'''\''::regrole
\gexec
REVOKE TEMPORARY ON DATABASE app FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
SELECT NOT EXISTS (SELECT FROM pg_default_acl d WHERE d.defaclrole = '\''\'\'''\''app_owner'\''\'\'''\''::regrole) AS first_grants \gset
\if :first_grants
SELECT format('\''\'\'''\''GRANT USAGE ON SCHEMA %I TO app_runtime'\''\'\'''\'', n.nspname) FROM pg_namespace n
  WHERE n.nspowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\''
UNION ALL
SELECT CASE c.relkind WHEN '\''\'\'''\''S'\''\'\'''\'' THEN format('\''\'\'''\''GRANT USAGE, SELECT ON SEQUENCE %s TO app_runtime'\''\'\'''\'', c.oid::regclass)
  ELSE format('\''\'\'''\''GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO app_runtime'\''\'\'''\'', c.oid::regclass) END
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole AND n.nspname <> '\''\'\'''\''information_schema'\''\'\'''\'' AND n.nspname !~ '\''\'\'''\''^pg_'\''\'\'''\'' AND c.relkind IN ('\''\'\'''\''r'\''\'\'''\'', '\''\'\'''\''p'\''\'\'''\'', '\''\'\'''\''v'\''\'\'''\'', '\''\'\'''\''m'\''\'\'''\'', '\''\'\'''\''f'\''\'\'''\'', '\''\'\'''\''S'\''\'\'''\'')
UNION ALL
SELECT format('\''\'\'''\''GRANT SELECT, UPDATE ON LARGE OBJECT %s TO app_runtime'\''\'\'''\'', l.oid)
  FROM pg_largeobject_metadata l WHERE l.lomowner = '\''\'\'''\''app_owner'\''\'\'''\''::regrole
\gexec
\endif
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT USAGE, SELECT ON SEQUENCES TO app_runtime;
ALTER DEFAULT PRIVILEGES FOR ROLE app_owner GRANT USAGE ON SCHEMAS TO app_runtime;
COMMIT;'\'' | psql -X -q -v ON_ERROR_STOP=1 -U app -d app' < /dev/null > "$APPS_DIR"/nextjs-postgres-demo/init.log 2>&1); then
    echo '::error::The one-time setup of the db service failed, so the new version was not started and the previous version keeps serving. The step'\''s output stays on the server standby in '"$APPS_DIR"'/nextjs-postgres-demo/init.log (it can quote a key, so it is not printed here): fix the cause and push again. The steps already done are skipped.'
    exit 1
  fi
fi
if ! docker compose exec -T db 'sh' '-c' '[ "$(printf '\''%s\n'\'' '\''SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''replicator'\''\'\'''\'' AND rolcanlogin AND rolreplication AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls));'\'' | psql -X -q -v ON_ERROR_STOP=1 -U app -d app -At)" = t ]' < /dev/null > /dev/null 2>&1; then
  if ! (umask 077; docker compose exec -T db 'sh' '-c' 'printf '\''%s\n'\'' '\''BEGIN;
SET LOCAL log_statement = '\''\'\'''\''none'\''\'\'''\'';
SET LOCAL log_min_error_statement = '\''\'\'''\''panic'\''\'\'''\'';
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = '\''\'\'''\''replicator'\''\'\'''\'') THEN RAISE EXCEPTION '\''\'\'''\''The role replicator already exists in db with other rights than OpsCrew gives it. Drop or rename it, then deploy again.'\''\'\'''\''; END IF;
END $$;
\getenv password OPSCREW_REPLICATOR_PASSWORD
CREATE ROLE replicator LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD :'\''\'\'''\''password'\''\'\'''\'';
COMMIT;'\'' | psql -X -q -v ON_ERROR_STOP=1 -U app -d app' < /dev/null > "$APPS_DIR"/nextjs-postgres-demo/init.log 2>&1); then
    echo '::error::The one-time setup of the db service failed, so the new version was not started and the previous version keeps serving. The step'\''s output stays on the server standby in '"$APPS_DIR"'/nextjs-postgres-demo/init.log (it can quote a key, so it is not printed here): fix the cause and push again. The steps already done are skipped.'
    exit 1
  fi
fi
if crontab -l 2> /dev/null | grep -q ' # opscrew-snapshots nextjs-postgres-demo$'; then crontab -l | grep -v ' # opscrew-snapshots nextjs-postgres-demo$' | crontab -; fi
REMOTE
