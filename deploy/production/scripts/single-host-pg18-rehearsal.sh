#!/usr/bin/env bash
# The rehearsal of the move from PostgreSQL 16 to 18 on the single host (SINGLE-HOST.md, "Moving to
# PostgreSQL 18"), on one machine, touching nothing outside it. It uses the stack of the proof
# (single-host-proof.sh: MinIO in the place of R2, every way out closed) under a Compose project of its
# own: first the release that runs PostgreSQL 16, with data and backups of its own, then this release
# on the SAME bucket, so that the repository is upgraded the way the real one would be.
#
#   single-host-pg18-rehearsal.sh all <git-ref of the PostgreSQL 16 release>    run everything, then remove it
#   single-host-pg18-rehearsal.sh down                                           remove what a broken run left
#
# Builds from commits (commit first). Proves: the dump of a 16 database loads into a new 18 volume with
# the same rows, schema objects and grants; a 16 BACKUP restored from the bucket does too; `up` refuses
# the empty 18 volume and `stanza-create` refuses the 16 repository; after `stanza-upgrade` the stack
# backs up and passes its restore test; and going back to 16 works from the untouched 16 volume.
# Commands for the containers are written in single quotes on purpose.
# Each release is driven in a subshell of its own, so what it exports stays there on purpose.
# shellcheck disable=SC2016,SC2030,SC2031
set -euo pipefail

NEW_PRODUCTION="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NEW_REPO="$(cd "$NEW_PRODUCTION/../.." && pwd)"
LOCAL_DIR="$NEW_PRODUCTION/.local-single/upgrade"
OLD_REPO="$LOCAL_DIR/old-tree"
export LOCAL_DIR
export DEPLOY_PROJECT="${DEPLOY_PROJECT:-hb-single-upgrade}"
export DEPLOY_ENV_FILE="$LOCAL_DIR/proof.env"
export DEPLOY_STATE_DIR="$LOCAL_DIR/state"
export DEPLOY_BACKEND_IMAGE="${DEPLOY_BACKEND_IMAGE:-hb-single-upgrade/backend}"
export DEPLOY_PROXY_IMAGE="${DEPLOY_PROXY_IMAGE:-hb-single-upgrade/proxy}"
export DEPLOY_PGBACKUP_IMAGE="${DEPLOY_PGBACKUP_IMAGE:-hb-single-upgrade/pgbackup}"
export DEPLOY_TUNNEL_PREFIX="${DEPLOY_TUNNEL_PREFIX:-10.99.241}"
DUMP_DIR="$LOCAL_DIR/dump"
OUT="$LOCAL_DIR/results"
PROJECT="$DEPLOY_PROJECT"

case "$PROJECT" in
  hb-single-*) ;;
  *) echo "error: the rehearsal runs only under a project named hb-single-*: it removes that project's volumes" >&2; exit 1 ;;
esac

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
passes=0
failures=0
pass() { passes=$((passes + 1)); echo "PASS  $*"; }
fail() { failures=$((failures + 1)); echo "FAIL  $*"; }
section() { printf '\n== %s\n' "$*"; }
expect() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
# must NAME COMMAND...: the rehearsal cannot go on without it.
must() {
  local name="$1"; shift
  if "$@" > "$OUT/$name.out" 2> "$OUT/$name.err"; then
    pass "$name"
  else
    fail "$name"
    tail -n 25 "$OUT/$name.err" | sed 's/^/      | /'
    tail -n 10 "$OUT/$name.out" | sed 's/^/      | /'
    die "$name failed; the stack is left for reading (single-host-pg18-rehearsal.sh down removes it)"
  fi
}
# refused NAME TEXT COMMAND...: the command must fail, and say TEXT.
refused() {
  local name="$1" text="$2" code=0; shift 2
  "$@" > "$OUT/$name.out" 2> "$OUT/$name.err" || code=$?
  if [ "$code" != 0 ] && grep -qF -- "$text" "$OUT/$name.out" "$OUT/$name.err"; then
    pass "$name: refused (exit $code), saying '$text'"
  else
    fail "$name: exit $code, expected a refusal saying '$text'"
    tail -n 15 "$OUT/$name.err" | sed 's/^/      | /'
  fi
}

# --- the two releases -------------------------------------------------------------------------------
# tree_dc TREE RELEASE ARGS...: docker compose of that tree's composition (with the proof's overlay).
tree_dc() (
  local tree="$1" release="$2"; shift 2
  export DEPLOY_COMPOSE_OVERLAY="$tree/deploy/production/compose.single-host.yml"
  export DEPLOY_COMPOSE_OVERLAY_EXTRA="$tree/deploy/production/compose.single-host.proof.yml"
  # shellcheck source-path=SCRIPTDIR source=lib.sh
  . "$tree/deploy/production/scripts/lib.sh"
  RELEASE="$release"
  DEPLOY_PGBACKUP_TAG="$(pgbackup_tag "$release")"
  export DEPLOY_PGBACKUP_TAG
  MSYS_NO_PATHCONV=1 compose "$@"
)
old_dc() { tree_dc "$OLD_REPO" "$OLD_RELEASE" "$@"; }
new_dc() { tree_dc "$NEW_REPO" "$NEW_RELEASE" "$@"; }
tree_single() (
  local tree="$1"; shift
  export DEPLOY_COMPOSE_OVERLAY_EXTRA="$tree/deploy/production/compose.single-host.proof.yml"
  bash "$tree/deploy/production/scripts/single-host.sh" "$@"
)
old_single() { tree_single "$OLD_REPO" "$@"; }
new_single() { tree_single "$NEW_REPO" "$@"; }
tag_of() { ( . "$2/deploy/production/scripts/lib.sh"; pgbackup_tag "$1" ); }

# psql_in DC SQL...: one answer from the database of that composition.
q() { local dc="$1"; shift; "$dc" exec -T db psql -X -qAt -v ON_ERROR_STOP=1 -U postgres -d hiso_box -c "$1" | tr -d '\r'; }

# What must be the same in two databases: every table's rows, every sequence, and the objects that
# carry the rules (constraints, indexes, triggers, policies, functions, grants, roles). PostgreSQL 18
# also lists NOT NULL as a constraint (contype 'n'), which 16 does not: left out of the comparison.
# Three differences between the versions are not differences of the data and are written the same way
# on both sides: a function's default privileges (16 keeps them spelled out, 18 as NULL), the owner's
# MAINTAIN privilege that 17 added to a table's default ('m'), and the system catalogs' own columns.
# Any other privilege, and every grant to the application roles, is compared as it is.
read -r -d '' FINGERPRINT <<'SQL' || true
select format('select %L, count(*), md5(coalesce(string_agg(t::text, chr(10) order by t::text), %L)) from %I.%I t',
              schemaname || '.' || tablename, '', schemaname, tablename)
  from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by schemaname, tablename
\gexec
select 'sequence', schemaname, sequencename, last_value from pg_sequences order by 2, 3;
select 'constraint', conrelid::regclass::text, conname, contype, pg_get_constraintdef(oid)
  from pg_constraint where connamespace = 'public'::regnamespace and contype <> 'n' order by 2, 3;
select 'notnull', attrelid::regclass::text, attname from pg_attribute a join pg_class c on c.oid = a.attrelid
 where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and attnotnull and attnum > 0 and not attisdropped order by 2, 3;
select 'index', tablename, indexname, indexdef from pg_indexes where schemaname = 'public' order by 2, 3;
select 'trigger', tgrelid::regclass::text, tgname, tgenabled, pg_get_triggerdef(oid) from pg_trigger where not tgisinternal order by 2, 3;
select 'policy', tablename, policyname, cmd, roles::text, coalesce(qual, ''), coalesce(with_check, '') from pg_policies order by 2, 3;
select 'rls', relname, relrowsecurity, relforcerowsecurity from pg_class
 where relnamespace = 'public'::regnamespace and relkind = 'r' order by 2;
select 'function', oid::regprocedure::text, prosecdef, coalesce(proconfig::text, ''), md5(prosrc), coalesce(proacl, acldefault('f', proowner))::text, proowner::regrole::text
  from pg_proc where pronamespace = 'public'::regnamespace order by 2;
select 'relacl', relname, relowner::regrole::text, replace(coalesce(relacl, acldefault(case when relkind = 'S' then 's' else 'r' end, relowner))::text, 'arwdDxtm/', 'arwdDxt/') from pg_class where relnamespace = 'public'::regnamespace order by 2;
select 'colacl', attrelid::regclass::text, attname, attacl::text from pg_attribute a join pg_class c on c.oid = a.attrelid
 where c.relnamespace = 'public'::regnamespace and attacl is not null order by 2, 3;
select 'database', datname, datdba::regrole::text, coalesce(datacl::text, ''), pg_encoding_to_char(encoding), datcollate, datctype
  from pg_database where datname = 'hiso_box';
select 'role', rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolcanlogin, rolbypassrls from pg_roles
 where rolname !~ '^pg_' order by 2;
select 'membership', roleid::regrole::text, member::regrole::text from pg_auth_members where roleid::regrole::text !~ '^pg_' order by 2, 3;
select 'rolesetting', coalesce(setrole::regrole::text, ''), setconfig::text from pg_db_role_setting order by 2, 3;
select 'migration', version_num from alembic_version;
select 'open_debt_mismatches', count(*) from open_debt_mismatches(NULL);
SQL
# fingerprint_to FILE COMMAND...: runs the queries through COMMAND (a psql that reads standard input).
fingerprint_to() {
  local file="$1"; shift
  printf '%s\n' "$FINGERPRINT" | "$@" -X -qAt -v ON_ERROR_STOP=1 -U postgres -d hiso_box | tr -d '\r' > "$file"
  [ "$(wc -l < "$file")" -gt 100 ]
}
same() {
  if cmp -s "$1" "$2"; then return 0; fi
  diff "$1" "$2" | head -n 20 | cut -c 1-220 | sed 's/^/      | /'
  return 1
}

# Dumps through the socket volume of the running database, with the tools of the NEW image (pg_dump 18
# reads a 16 server; this is the order PostgreSQL asks for). Roles go without passwords: the `owner`
# and `roles` steps set them from the env file, as on any start.
dump_from_socket() { # dump_from_socket SOCKET_VOLUME NAME
  local image="$DEPLOY_PGBACKUP_IMAGE:$NEW_TAG"
  MSYS_NO_PATHCONV=1 docker run --rm --network none -v "$1:/var/run/postgresql" --entrypoint pg_dumpall "$image" \
    -h /var/run/postgresql -U postgres --roles-only --no-role-passwords > "$DUMP_DIR/$2.roles.sql"
  MSYS_NO_PATHCONV=1 docker run --rm --network none -v "$1:/var/run/postgresql" --entrypoint pg_dump "$image" \
    -h /var/run/postgresql -U postgres --format=custom --create hiso_box > "$DUMP_DIR/$2.dump"
}
# load_into NAME EXEC...: EXEC runs a program inside the 18 server's container, with standard input.
load_into() {
  local name="$1"; shift
  # `postgres` is there already; every other role is created. Any other error stops the load.
  grep -v -E '^CREATE ROLE postgres;' "$DUMP_DIR/$name.roles.sql" \
    | "$@" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres
  # --create with --clean: the empty database made at the first start is replaced by the dumped one,
  # with its own owner, encoding and database-level grants.
  "$@" pg_restore --exit-on-error --clean --if-exists --create -U postgres -d postgres < "$DUMP_DIR/$name.dump"
}

# Close the current WAL segment and wait until the bucket has it.
archive_now() { # archive_now DC
  local segment waited=0
  segment="$(q "$1" "select pg_walfile_name(pg_current_wal_lsn())")"
  q "$1" "select pg_logical_emit_message(true, 'proof', ''); select pg_switch_wal()" > /dev/null
  until [ "$(q "$1" "select coalesce(last_archived_wal, '') >= '$segment' from pg_stat_archiver")" = t ]; do
    [ "$waited" -lt 150 ] || return 1
    sleep 2; waited=$((waited + 2))
  done
}
newest_label() { # newest_label DC
  "$1" exec -T backup bash -c '. /opt/hiso-box-single/env.sh; pgbackrest --stanza=qarz --log-level-console=warn info --output=json | jq -r ".[0].backup | sort_by(.timestamp.stop) | last | .label"' | tr -d '\r'
}

# --------------------------------------------------------------------------------------------- down
down() {
  local ids name
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT")"
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker rm -f -v $ids > /dev/null
  docker rm -f -v "$PROJECT-restore16" "$PROJECT-load18" > /dev/null 2>&1 || true
  for name in $(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT"); do docker volume rm "$name" > /dev/null; done
  for name in pgdata pgdata18 files backup-state backup-figures files-state restore16 restore16-socket load18 load18-socket; do
    docker volume rm "${PROJECT}_$name" > /dev/null 2>&1 || true
  done
  for name in $(docker network ls -q --filter "label=com.docker.compose.project=$PROJECT"); do docker network rm "$name" > /dev/null; done
  for name in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -E '^hb-single-upgrade/' || true); do
    docker image rm "$name" > /dev/null 2>&1 || true
  done
  [ ! -d "$OLD_REPO" ] || git -C "$NEW_REPO" worktree remove --force "$OLD_REPO"
  rm -rf "$LOCAL_DIR"
  say "removed: project $PROJECT with its volumes, networks and images, $LOCAL_DIR"
}

# ---------------------------------------------------------------------------------------------- run
run() {
  local old_ref="$1" started image16 image18 old16_volume
  started="$(date +%s)"
  NEW_RELEASE="$(git -C "$NEW_REPO" rev-parse --verify HEAD)"
  OLD_RELEASE="$(git -C "$NEW_REPO" rev-parse --verify "$old_ref^{commit}")"
  mkdir -p "$LOCAL_DIR" "$OUT"
  ( umask 077; mkdir -p "$DUMP_DIR" )
  git -C "$NEW_REPO" worktree add --quiet --detach "$OLD_REPO" "$OLD_RELEASE"
  grep -q '^FROM postgres:16' "$OLD_REPO/deploy/production/single-host/postgres/Dockerfile" \
    || die "$old_ref is not a PostgreSQL 16 release"
  NEW_TAG="$(tag_of "$NEW_RELEASE" "$NEW_REPO")"
  image16="$DEPLOY_PGBACKUP_IMAGE:$(tag_of "$OLD_RELEASE" "$OLD_REPO")"
  image18="$DEPLOY_PGBACKUP_IMAGE:$NEW_TAG"
  old16_volume="${PROJECT}_pgdata"

  section "1. The PostgreSQL 16 release ($OLD_RELEASE), with data and backups of its own"
  must old-up env LOCAL_DIR="$LOCAL_DIR" bash "$OLD_REPO/deploy/production/scripts/single-host-proof.sh" up
  expect "it runs PostgreSQL 16 ($(q old_dc 'show server_version'))" bash -c 'case "$1" in 16.*) ;; *) exit 1 ;; esac' _ "$(q old_dc 'show server_version')"
  q old_dc "create table hb_proof_marker (id bigserial primary key, label text not null, at timestamptz not null default clock_timestamp())"
  q old_dc "
    insert into app_user (id, tg_id) values ('00000000-0000-4000-8000-0000000000a1', 9900000001);
    insert into shop (id, name) values ('00000000-0000-4000-8000-0000000000b1', 'Proof shop');
    insert into membership (id, shop_id, user_id, role) values ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-4000-8000-0000000000b1', '00000000-0000-4000-8000-0000000000a1', 'owner');
    insert into customer (id, shop_id, display_name, name_norm) values ('00000000-0000-4000-8000-0000000000d1', '00000000-0000-4000-8000-0000000000b1', 'Proof customer — O''zbek Қарз', 'proof customer');
    insert into ledger_entry (id, shop_id, customer_id, seq, kind, amount, author_id) values ('00000000-0000-4000-8000-0000000000e1', '00000000-0000-4000-8000-0000000000b1', '00000000-0000-4000-8000-0000000000d1', 1, 'credit', 50000, '00000000-0000-4000-8000-0000000000c1');
    insert into promise (id, shop_id, entry_id, promised_date, actor) values (gen_random_uuid(), '00000000-0000-4000-8000-0000000000b1', '00000000-0000-4000-8000-0000000000e1', current_date + 7, 'default');
    insert into hb_proof_marker (label) select 'on-16-' || g from generate_series(1, 2000) g" > /dev/null
  must old-first-backup old_single backup full
  must old-archive archive_now old_dc

  section "2. Writers stop; the last backup on 16; the dump (rows written after this would be lost)"
  must stop-writers old_dc stop cloudflared proxy api worker files-backup
  must old-last-backup old_single backup diff
  must old-last-archive archive_now old_dc
  LABEL16="$(newest_label old_dc)"
  say "      newest backup made on 16: $LABEL16"
  must stop-scheduler old_dc stop backup
  must fingerprint-16 fingerprint_to "$OUT/fingerprint-16.txt" old_dc exec -T db psql
  must build-18-images bash -c '. "$0/deploy/production/scripts/lib.sh"; DEPLOY_PGBACKUP_TAG="$2"; ensure_images "$1"; ensure_pgbackup_image "$1"' "$NEW_REPO" "$NEW_RELEASE" "$NEW_TAG"
  must dump-16 dump_from_socket "${PROJECT}_pgsocket" live
  expect "the dump and the roles file are not empty" bash -c '[ -s "$1.dump" ] && grep -q "CREATE ROLE hb_app" "$1.roles.sql"' _ "$DUMP_DIR/live"
  must stop-db-16 old_dc stop db
  local volume16_before
  volume16_before="$(MSYS_NO_PATHCONV=1 docker run --rm --network none --user 0 -v "$old16_volume:/v:ro" --entrypoint bash "$image16" -c 'cd /v && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum')"

  section "3. This release: the new volume, and the two refusals that protect the repository"
  must volumes-init new_single volumes-init
  expect "volumes-init made only the 18 volume" grep -q "created, empty: ${PROJECT}_pgdata18" "$OUT/volumes-init.out"
  refused up-on-empty-18-volume "REFUSED" new_single up "$NEW_RELEASE"
  must start-db-18 new_dc up --detach --wait --wait-timeout 180 db
  expect "it runs PostgreSQL 18 ($(q new_dc 'show server_version'))" bash -c 'case "$1" in 18.*) ;; *) exit 1 ;; esac' _ "$(q new_dc 'show server_version')"
  refused stanza-create-on-16-repository "stanza-upgrade" new_dc run --rm --no-deps backup job stanza

  section "4. The dump of 16 loads into 18, and everything is the same"
  must load-18 load_into live new_dc exec -T db
  must fingerprint-18 fingerprint_to "$OUT/fingerprint-18.txt" new_dc exec -T db psql
  expect "rows, sequences, constraints, indexes, triggers, policies, functions, grants and roles are identical ($(wc -l < "$OUT/fingerprint-16.txt") lines)" \
    same "$OUT/fingerprint-16.txt" "$OUT/fingerprint-18.txt"
  must analyze-18 new_dc exec -T db vacuumdb -U postgres --all --analyze-in-stages
  expect "no ON DELETE/UPDATE RESTRICT key exists (SQLSTATE 23001 in 18 touches nothing here)" \
    [ "$(q new_dc "select count(*) from pg_constraint where contype = 'f' and (confdeltype = 'r' or confupdtype = 'r')")" = 0 ]

  section "5. stanza-upgrade (THIS CHANGES THE REPOSITORY), then the release as usual"
  must stanza-upgrade new_dc run --rm --no-deps backup pgbackrest --stanza=qarz --log-level-console=info stanza-upgrade
  must stanza-create-now-agrees new_dc run --rm --no-deps backup job stanza
  must up-18 new_single up "$NEW_RELEASE"
  must backup-full-18 new_single backup full
  must archive-18 archive_now new_dc
  must restore-test-18 new_single restore-test
  expect "the restore test of the 18 backup passed" grep -q '"outcome":"ok"' "$OUT/restore-test-18.out"
  must check-18 new_dc exec -T backup /opt/hiso-box-single/job.sh check
  must info-after-upgrade new_dc exec -T backup bash -c '. /opt/hiso-box-single/env.sh; pgbackrest --stanza=qarz --log-level-console=warn info'
  sed 's/^/      /' "$OUT/info-after-upgrade.out"
  expect "the backup made on 16 is still in the repository" grep -qF "$LABEL16" "$OUT/info-after-upgrade.out"
  expect "the 16 volume has not changed by one byte" \
    [ "$(MSYS_NO_PATHCONV=1 docker run --rm --network none --user 0 -v "$old16_volume:/v:ro" --entrypoint bash "$image16" -c 'cd /v && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum')" = "$volume16_before" ]

  section "6. A BACKUP made on 16, restored from the upgraded bucket, then dumped and loaded into a new 18 volume"
  # The path for when the 16 volume is lost or not trusted. The 16 image restores its own backup by
  # label into a volume of its own, with archiving off; nothing is written to the repository.
  local net="${PROJECT}_egress" v
  for v in restore16 restore16-socket load18 load18-socket; do docker volume create "${PROJECT}_$v" > /dev/null; done
  must init-restore16-volumes env MSYS_NO_PATHCONV=1 docker run --rm --network none --user 0 -v "${PROJECT}_restore16:/a" -v "${PROJECT}_restore16-socket:/b" -v "${PROJECT}_load18-socket:/c" --entrypoint bash "$image16" -c 'chown postgres:postgres /a /b /c && chmod 700 /a && chmod 775 /b /c'
  local r2_env="$OUT/r2.env"
  # The proof's throwaway bucket settings, under the names the image reads.
  ( umask 077
    sed -n -e 's/^DEPLOY_R2_ENDPOINT=/HB_R2_ENDPOINT=/p' -e 's/^DEPLOY_R2_BUCKET=/HB_R2_BUCKET=/p' \
      -e 's/^DEPLOY_R2_ACCESS_KEY_ID=/HB_R2_ACCESS_KEY_ID=/p' -e 's/^DEPLOY_R2_SECRET_ACCESS_KEY=/HB_R2_SECRET_ACCESS_KEY=/p' \
      -e 's/^DEPLOY_BACKUP_PASSPHRASE=/HB_BACKUP_PASSPHRASE=/p' "$DEPLOY_ENV_FILE" > "$r2_env"
    printf 'HB_R2_REGION=auto\nHB_R2_CA_FILE=/proof-certs/ca.crt\n' >> "$r2_env" )
  must restore-16-backup env MSYS_NO_PATHCONV=1 docker run --rm --network "$net" --env-file "$(cygpath -m "$r2_env" 2>/dev/null || echo "$r2_env")" \
    -v "${PROJECT}_proof-certs:/proof-certs:ro" -v "${PROJECT}_restore16:/var/lib/postgresql/data" "$image16" \
    bash -c 'pgbackrest --stanza=qarz --pg1-path=/var/lib/postgresql/data --set="$1" --type=immediate --target-action=promote --archive-mode=off --log-level-console=warn restore' _ "$LABEL16"
  must start-restored-16 env MSYS_NO_PATHCONV=1 docker run -d --name "$PROJECT-restore16" --network "$net" --env-file "$(cygpath -m "$r2_env" 2>/dev/null || echo "$r2_env")" \
    -v "${PROJECT}_proof-certs:/proof-certs:ro" -v "${PROJECT}_restore16:/var/lib/postgresql/data" -v "${PROJECT}_restore16-socket:/var/run/postgresql" \
    "$image16" bash -c 'exec postgres -D /var/lib/postgresql/data -c max_connections=60 -c archive_mode=off -c listen_addresses="" -c unix_socket_directories=/var/run/postgresql'
  wait_ready() { for _ in $(seq 1 90); do [ "$(MSYS_NO_PATHCONV=1 docker exec "$1" psql -X -qAt -U postgres -d postgres -c 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r')" = f ] && return 0; sleep 2; done; docker logs --tail 30 "$1" >&2; return 1; }
  must restored-16-opens wait_ready "$PROJECT-restore16"
  in_restored16() { MSYS_NO_PATHCONV=1 docker exec -i "$PROJECT-restore16" "$@"; }
  must fingerprint-restored-16 fingerprint_to "$OUT/fingerprint-restored-16.txt" in_restored16 psql
  expect "the restored 16 backup is the database as it was when writers stopped" same "$OUT/fingerprint-16.txt" "$OUT/fingerprint-restored-16.txt"
  must dump-restored-16 dump_from_socket "${PROJECT}_restore16-socket" frombackup
  must start-second-18 env MSYS_NO_PATHCONV=1 docker run -d --name "$PROJECT-load18" --network none -e POSTGRES_PASSWORD=throwaway-load -e POSTGRES_DB=hiso_box \
    -v "${PROJECT}_load18:/var/lib/postgresql" -v "${PROJECT}_load18-socket:/var/run/postgresql" --entrypoint docker-entrypoint.sh "$image18" postgres
  wait_tcp() { for _ in $(seq 1 90); do MSYS_NO_PATHCONV=1 docker exec "$1" pg_isready -h 127.0.0.1 -U postgres -d hiso_box > /dev/null 2>&1 && return 0; sleep 2; done; docker logs --tail 30 "$1" >&2; return 1; }
  must second-18-ready wait_tcp "$PROJECT-load18"
  in_load18() { MSYS_NO_PATHCONV=1 docker exec -i "$PROJECT-load18" "$@"; }
  must load-from-backup-into-18 load_into frombackup in_load18
  must fingerprint-load18 fingerprint_to "$OUT/fingerprint-from-backup-18.txt" in_load18 psql
  expect "the 16 backup, loaded into a new 18 volume, is identical too" same "$OUT/fingerprint-16.txt" "$OUT/fingerprint-from-backup-18.txt"
  docker rm -f -v "$PROJECT-restore16" "$PROJECT-load18" > /dev/null
  rm -f "$r2_env"

  section "7. Going back: this release stops, the previous one starts on the untouched 16 volume"
  q new_dc "insert into hb_proof_marker (label) values ('written-on-18')" > /dev/null
  must stop-18 new_dc stop
  must start-db-16-again old_dc up --detach --wait --wait-timeout 180 db
  refused old-stanza-create-after-upgrade "stanza-upgrade" old_dc run --rm --no-deps backup job stanza
  must stanza-upgrade-back-to-16 old_dc run --rm --no-deps backup pgbackrest --stanza=qarz --log-level-console=info stanza-upgrade
  must up-16-again old_single up "$OLD_RELEASE"
  expect "it is PostgreSQL 16 again" bash -c 'case "$1" in 16.*) ;; *) exit 1 ;; esac' _ "$(q old_dc 'show server_version')"
  expect "with the rows of the moment writers stopped, and not the one written on 18 (it must be re-entered)" \
    [ "$(q old_dc "select count(*) || ' ' || count(*) filter (where label = 'written-on-18') from hb_proof_marker")" = "2000 0" ]
  must backup-full-16-again old_single backup full
  must archive-16-again archive_now old_dc
  must restore-test-16-again old_single restore-test
  expect "the restore test passes on 16 again" grep -q '"outcome":"ok"' "$OUT/restore-test-16-again.out"
  must info-after-rollback old_dc exec -T backup bash -c '. /opt/hiso-box-single/env.sh; pgbackrest --stanza=qarz --log-level-console=warn info'
  sed 's/^/      /' "$OUT/info-after-rollback.out"

  printf '\n== Result: %s passed, %s failed, in %s s\n' "$passes" "$failures" "$(($(date +%s) - started))"
  [ "$failures" = 0 ]
}

case "${1:-}" in
  all)
    [ -n "${2:-}" ] || die "usage: single-host-pg18-rehearsal.sh all <git-ref of the PostgreSQL 16 release>"
    code=0
    (run "$2") || code=$?
    down
    exit "$code"
    ;;
  run) run "${2:?git ref of the PostgreSQL 16 release}" ;;
  down) down ;;
  *) die "usage: single-host-pg18-rehearsal.sh all <git-ref> | run <git-ref> | down" ;;
esac
