#!/usr/bin/env bash
# =====================================================================
# archive_partitions.sh  —  fully automated archiving of detached partitions
#
# Usage:
#   archive_partitions.sh -f /opt/archiver/tables.list   # parent tables listed in a file
#   archive_partitions.sh public.order_changes ...       # parent tables as arguments
#   archive_partitions.sh                                # all tables managed by pg_partman
#   archive_partitions.sh -e /opt/archiver/archive.env -f /opt/archiver/tables.list
#                                                        # settings from an env file
# tables.list: one schema-qualified parent table per line; blank lines and
# lines starting with # are ignored.
#
# For every detached partition found (oldest first; LATEST_ONLY=true = newest only):
#
#  PRODUCTION CLUSTER
#   1. find      sync partman_archive.partition_registry, take its 'detached'/'failed' rows
#   2. count     count(*) of the detached partition
#   3. ddl       ysql_dump --schema-only of the table (saved next to the data)
#   4. copy out  CSV to S3 (gzip, SSE-KMS) or NFS, counting exported records
#  ARCHIVE CLUSTER
#   5. ddl       import the dumped DDL (creates the table, PK, indexes)
#   6. copy in   load the CSV files, then count(*) in the archive table
#   7. attach    ATTACH PARTITION to the parent of the same name in the archive DB,
#                using the range recorded in partman_archive.partition_registry
#                (the parent must be pre-created in the archive DB by the user)
#   8. validate  production count = exported records = archive count
#                = rows visible through the archive parent
#  PRODUCTION CLUSTER
#   9. drop      re-check it is still detached, DROP TABLE (replicates to DR)
#
# Any failure: partition marked 'failed' in partman_archive.archive_log with the
# error, NOT dropped; remaining partitions still processed; exit code 1.
# A re-run retries it (an archive table left by a failed attempt is recreated).
#
# Environment:
#   PROD_CONN, ARCHIVE_CONN   libpq connection strings (passwords via PGPASSFILE)
#   TARGET=s3|nfs             S3_PREFIX=s3://bucket/path | NFS_DIR=/mnt/archive
#   SSE_ARGS                  default "--sse aws:kms" (add --sse-kms-key-id <arn>)
#   CHUNKS                    CSV files per partition (default 16, 1 = single file)
#   LATEST_ONLY               true = only the newest detached partition per parent
#   ARCHIVE_ATTACH            default true: attach to the archive parent (step 7)
#   DROP_AFTER_VALIDATE       default true
#   DRY_RUN                   true = find and count only
#   PSQL / DUMP               default ysqlsh / ysql_dump
# =====================================================================
# Needs bash (arrays, [[ ]], process substitution). If started with `sh` (dash, or bash
# in POSIX mode), restart under bash with the same arguments.
if [ -z "${BASH_VERSION:-}" ] || (shopt -qo posix) 2>/dev/null; then
  exec bash "$0" "$@"
fi
set -Eeuo pipefail

# ---- options: -e settings file, -f table list file --------------------
LIST_FILE=""
while getopts "e:f:h" opt; do
  case $opt in
    e) [[ -r "$OPTARG" ]] || { echo "cannot read env file $OPTARG"; exit 2; }
       set -a; . "$OPTARG"; set +a ;;
    f) LIST_FILE=$OPTARG ;;
    *) sed -n '3,16p' "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [[ -n "$LIST_FILE" ]]; then
  [[ -r "$LIST_FILE" ]] || { echo "cannot read table list $LIST_FILE"; exit 2; }
  # strip comments and leading/trailing blanks (blanks inside a quoted name are kept)
  mapfile -t listed < <(sed -e 's/^[[:space:]]*#.*//' -e 's/[[:space:]]\+#.*//' \
                            -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$LIST_FILE" | grep -v '^$' || true)
  (( ${#listed[@]} > 0 )) || { echo "table list $LIST_FILE is empty"; exit 2; }
  set -- "${listed[@]}" "$@"
fi

: "${PROD_CONN:?set PROD_CONN}"
: "${ARCHIVE_CONN:?set ARCHIVE_CONN}"
TARGET=${TARGET:-s3}
SSE_ARGS=${SSE_ARGS:---sse aws:kms}
CHUNKS=${CHUNKS:-16}
LATEST_ONLY=${LATEST_ONLY:-false}
ARCHIVE_ATTACH=${ARCHIVE_ATTACH:-true}
DROP_AFTER_VALIDATE=${DROP_AFTER_VALIDATE:-true}
DRY_RUN=${DRY_RUN:-false}
PSQL=${PSQL:-ysqlsh}
DUMP=${DUMP:-ysql_dump}
AWS=${AWS:-aws}
LOCK_FILE=${LOCK_FILE:-/tmp/archive_partitions.lock}
case "$TARGET" in
  s3)  : "${S3_PREFIX:?set S3_PREFIX for TARGET=s3}" ;;
  nfs) : "${NFS_DIR:?set NFS_DIR for TARGET=nfs}"; [[ -d "$NFS_DIR" && -w "$NFS_DIR" ]] || { echo "NFS_DIR $NFS_DIR not writable"; exit 2; } ;;
  *)   echo "TARGET must be s3 or nfs"; exit 2 ;;
esac

export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning"
WORK_DIR=$(mktemp -d); trap 'rm -rf "$WORK_DIR"' EXIT
log()  { echo "$(date -u +%FT%TZ) $*"; }
lit()  { printf "'%s'" "${1//\'/\'\'}"; }
prod() { "$PSQL" "$PROD_CONN"    -X -q -v ON_ERROR_STOP=1 -At -c "$1"; }
arch() { "$PSQL" "$ARCHIVE_CONN" -X -q -v ON_ERROR_STOP=1 -At -c "$1"; }
count_csv() { awk -v out="$1" '{ q += gsub(/"/, "\""); if (q % 2 == 0) { n++; q = 0 } print } END { print n + 0 > out }'; }
put_file()  { if [[ $TARGET == s3 ]]; then $AWS s3 cp - "$1" $SSE_ARGS --only-show-errors; else cat > "$1"; fi; }
get_file()  { if [[ $TARGET == s3 ]]; then $AWS s3 cp "$1" - --only-show-errors; else cat "$1"; fi; }
setlog()    { prod "UPDATE partman_archive.archive_log SET $2 WHERE table_name = $(lit "$1")" >/dev/null; }
setreg()    { prod "UPDATE partman_archive.partition_registry SET $2, updated_at = now() WHERE table_name = $(lit "$1")" >/dev/null; }

exec 9>"$LOCK_FILE"
flock -n 9 || { log "another archive run is active; exiting"; exit 0; }
prod "SELECT 1 FROM partman_archive.archive_log, partman_archive.partition_registry LIMIT 0" >/dev/null \
  || { log "run archive_setup.sql on production first"; exit 2; }
arch "SELECT 1" >/dev/null || { log "cannot connect to the archive cluster"; exit 2; }

# ---- 1. find detached partitions (production) --------------------------
if (( $# > 0 )); then
  parents=("$@")
else
  mapfile -t parents < <(prod "SELECT parent_table FROM partman.part_config ORDER BY 1")
fi
order=ASC; [[ $LATEST_ONLY == true ]] && order=DESC
prod "CALL partman_archive.sync_partitions('scan')" >/dev/null     # registry up to date first
partitions=()
for given in "${parents[@]}"; do
  [[ -z "$given" ]] && continue
  # Accept pg_partman's form (public.OrderChanges: exact case, no quotes) or SQL form
  # (public."OrderChanges"); continue with the quoted identifier, safe in any SQL.
  parent=$(prod "SELECT partman_archive.table_ident($(lit "$given"))")
  [[ -n "$parent" ]] || { log "$given: table not found in production; skipping"; continue; }
  [[ $(prod "SELECT relkind::text FROM pg_class WHERE oid = partman_archive.resolve_table($(lit "$parent"))") == p ]] \
    || { log "$parent is not a partitioned table; skipping"; continue; }
  mapfile -t found < <(prod "
    SELECT table_name FROM partman_archive.partition_registry
    WHERE partman_archive.resolve_table(parent_table) = partman_archive.resolve_table($(lit "$parent"))
      AND state IN ('detached', 'failed', 'archiving')
      AND to_regclass(table_name) IS NOT NULL
    ORDER BY table_name $order $( [[ $LATEST_ONLY == true ]] && echo 'LIMIT 1' )")
  log "$parent: ${#found[@]} detached partition(s) in registry ${found[*]:-}"
  for f in "${found[@]}"; do [[ -n "$f" ]] && partitions+=("$f|$parent"); done
done
(( ${#partitions[@]} > 0 )) || { log "no detached partitions to archive"; exit 0; }

archive_one() {     # subshell with set -e: any failure aborts this partition
  local tbl=$1 parent=$2 schema name dump_pat dest rows_prod out=0 in pkcol chunks=$CHUNKS i lo hi sel f
  # tbl and parent are quoted identifiers (public."OrderChanges_p2026_05"); casts are exact-case
  schema=$(prod "SELECT quote_ident(nspname) FROM pg_namespace WHERE oid = (SELECT relnamespace FROM pg_class WHERE oid = $(lit "$tbl")::regclass)")
  name=$(prod "SELECT relname FROM pg_class WHERE oid = $(lit "$tbl")::regclass")
  # ysql_dump -t pattern: both parts always double-quoted, so case is kept and * ? . are literal
  dump_pat=$(prod "SELECT '\"' || replace(n.nspname, '\"', '\"\"') || '\".\"' || replace(c.relname, '\"', '\"\"') || '\"'
                   FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = $(lit "$tbl")::regclass")
  if [[ $TARGET == s3 ]]; then dest="${S3_PREFIX%/}/$name"; else dest="${NFS_DIR%/}/$name"; mkdir -p "$dest"; fi

  echo "== production cluster"
  # 2. count
  [[ $(prod "SELECT count(*) FROM pg_inherits WHERE inhrelid = $(lit "$tbl")::regclass") == 0 ]] \
    || { echo "FAILED: table is attached to a parent"; return 1; }
  rows_prod=$(prod "SELECT count(*) FROM $tbl")
  local prev_status
  prev_status=$(prod "SELECT status FROM partman_archive.archive_log WHERE table_name = $(lit "$tbl")")
  prod "INSERT INTO partman_archive.archive_log (table_name, parent_table, status, rows_prod, target_uri, archive_table)
        VALUES ($(lit "$tbl"), $(lit "$parent"), 'started', $rows_prod, $(lit "$dest"), $(lit "$tbl"))
        ON CONFLICT (table_name) DO UPDATE SET status = 'started', rows_prod = EXCLUDED.rows_prod,
          rows_copied_out = NULL, rows_copied_in = NULL, error = NULL, started_at = now(),
          validated_at = NULL, target_uri = EXCLUDED.target_uri" >/dev/null
  setreg "$tbl" "state = 'archiving'"
  echo "count: $rows_prod rows in $tbl"

  # 3. ddl via ysql_dump
  "$DUMP" -d "$PROD_CONN" --schema-only --no-owner --no-privileges --no-tablespaces --no-comments \
          -t "$dump_pat" -f "$WORK_DIR/ddl.sql"
  grep -q "CREATE TABLE" "$WORK_DIR/ddl.sql" || { echo "FAILED: dump has no CREATE TABLE"; return 1; }
  put_file "$dest/ddl.sql" < "$WORK_DIR/ddl.sql"
  setlog "$tbl" "status = 'dumped'"
  echo "ddl: dumped ($(grep -c '^CREATE\|^ALTER' "$WORK_DIR/ddl.sql") statements) to $dest/ddl.sql"

  # 4. copy out
  pkcol=$(prod "SELECT quote_ident(a.attname) FROM pg_index x
                JOIN pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = x.indkey[0]
                WHERE x.indrelid = $(lit "$tbl")::regclass AND x.indisprimary")
  [[ -z "$pkcol" ]] && chunks=1
  for ((i = 0; i < chunks; i++)); do
    lo=$(( i * 65536 / chunks )); hi=$(( (i + 1) * 65536 / chunks - 1 ))
    if (( chunks == 1 )); then sel="SELECT * FROM $tbl"
    else sel="SELECT * FROM $tbl WHERE yb_hash_code($pkcol) BETWEEN $lo AND $hi"; fi
    f=$(printf '%s/part_%04d.csv.gz' "$dest" "$i")
    "$PSQL" "$PROD_CONN" -X -q -v ON_ERROR_STOP=1 -c "\\copy ($sel) TO STDOUT WITH (FORMAT csv, HEADER true)" \
      | count_csv "$WORK_DIR/cnt" | gzip -c | put_file "$f"
    out=$(( out + $(cat "$WORK_DIR/cnt") - 1 ))
  done
  setlog "$tbl" "status = 'copied_out', rows_copied_out = $out"
  echo "copy out: $out records to $dest ($chunks file(s))"
  echo "== logout production"

  echo "== archive cluster"
  # 5. import ddl (recreate if a previous attempt left the table behind)
  # An archive table of the same name may exist:
  #   attached to a parent in the archive DB -> never replaced (unless REPLACE_NONEMPTY=true)
  #   left by this archiver's own failed attempt, not attached -> rebuilt
  #   empty -> rebuilt;  anything else with rows -> stop and let a person check
  if [[ $(arch "SELECT to_regclass($(lit "$tbl")) IS NOT NULL") == t ]]; then
    local a_attached a_rows
    a_attached=$(arch "SELECT count(*) FROM pg_inherits WHERE inhrelid = $(lit "$tbl")::regclass")
    a_rows=$(arch "SELECT count(*) FROM $tbl")
    if [[ "${REPLACE_NONEMPTY:-false}" == true ]] \
       || [[ $a_rows == 0 && $a_attached == 0 ]] \
       || [[ $prev_status == failed && $a_attached == 0 ]]; then
      arch "DROP TABLE $tbl" >/dev/null
      echo "ddl: removed $tbl left by an earlier attempt ($a_rows rows, attached=$a_attached)"
    else
      if [[ $a_attached != 0 ]]; then
        echo "FAILED: $tbl already exists in the archive DB and is ATTACHED to a parent there ($a_rows rows); it is protected. Check it, or set REPLACE_NONEMPTY=true"
      else
        echo "FAILED: $tbl already exists in the archive DB with $a_rows rows and was not left by a failed run of this archiver; check it, or set REPLACE_NONEMPTY=true"
      fi
      return 1
    fi
  fi
  arch "CREATE SCHEMA IF NOT EXISTS $schema" >/dev/null
  "$PSQL" "$ARCHIVE_CONN" -X -q -v ON_ERROR_STOP=1 -f "$WORK_DIR/ddl.sql" >/dev/null
  echo "ddl: imported into archive DB"

  # 6. copy in
  for ((i = 0; i < chunks; i++)); do
    f=$(printf '%s/part_%04d.csv.gz' "$dest" "$i")
    get_file "$f" | gzip -dc \
      | "$PSQL" "$ARCHIVE_CONN" -X -q -v ON_ERROR_STOP=1 -c "\\copy $tbl FROM STDIN WITH (FORMAT csv, HEADER true)"
  done
  in=$(arch "SELECT count(*) FROM $tbl")
  setlog "$tbl" "status = 'copied_in', rows_copied_in = $in"
  echo "copy in: $in rows in archive $tbl"

  # 7. attach to the pre-created parent in the archive DB
  local via_parent=$in range
  if [[ $ARCHIVE_ATTACH == true ]]; then
    [[ $(arch "SELECT relkind::text FROM pg_class WHERE oid = to_regclass($(lit "$parent"))") == p ]] \
      || { echo "FAILED: parent $parent does not exist as a partitioned table in the archive DB; create it first"; return 1; }
    range=$(prod "SELECT partition_range FROM partman_archive.partition_registry WHERE table_name = $(lit "$tbl")")
    [[ -n "$range" ]] || { echo "FAILED: partition range of $tbl is unknown (detached before the registry existed); set it with UPDATE partman_archive.partition_registry SET partition_range = 'FOR VALUES FROM (...) TO (...)' WHERE table_name = '$tbl'"; return 1; }
    arch "ALTER TABLE $parent ATTACH PARTITION $tbl $range" >/dev/null
    [[ $(arch "SELECT count(*) FROM pg_inherits WHERE inhrelid = $(lit "$tbl")::regclass AND inhparent = $(lit "$parent")::regclass") == 1 ]] \
      || { echo "FAILED: $tbl is not attached to $parent in the archive DB"; return 1; }
    via_parent=$(arch "SELECT count(*) FROM $parent WHERE tableoid = $(lit "$tbl")::regclass")
    setlog "$tbl" "status = 'attached', archive_parent = $(lit "$parent")"
    echo "attach: $tbl attached to $parent in archive DB ($range), $via_parent rows visible through the parent"
  fi

  # 8. validate
  [[ $rows_prod == "$out" && $out == "$in" && $in == "$via_parent" ]] \
    || { echo "FAILED: validation production=$rows_prod copied_out=$out copied_in=$in via_parent=$via_parent"; return 1; }
  setlog "$tbl" "status = 'validated', validated_at = now()"
  echo "validate: OK production=$rows_prod copied_out=$out copied_in=$in via_parent=$via_parent"
  echo "== logout archive"

  # 9. drop (production)
  if [[ $DROP_AFTER_VALIDATE == true ]]; then
    echo "== production cluster"
    [[ $(prod "SELECT count(*) FROM pg_inherits WHERE inhrelid = to_regclass($(lit "$tbl"))") == 0 ]] \
      || { echo "FAILED: table was re-attached; not dropping"; return 1; }
    prod "DROP TABLE $tbl" >/dev/null
    setlog "$tbl" "status = 'dropped', dropped_at = now()"
    setreg "$tbl" "state = 'dropped', dropped_at = now(), dropped_by = 'archiver'"
    echo "drop: $tbl dropped in production"
  else
    setreg "$tbl" "state = 'archived'"
  fi
}

failures=0; report=()
for item in "${partitions[@]}"; do
  tbl=${item%%|*}; parent=${item#*|}
  if [[ $DRY_RUN == true ]]; then
    log "[$tbl] DRY_RUN: $(prod "SELECT count(*) FROM $tbl") rows; would dump, copy to $TARGET, load, attach=$ARCHIVE_ATTACH, validate, drop=$DROP_AFTER_VALIDATE"
    report+=("DRY_RUN  $tbl"); continue
  fi
  log "[$tbl] start"
  set +e
  ( set -Eeuo pipefail; archive_one "$tbl" "$parent" ) > "$WORK_DIR/out" 2>&1
  rc=$?
  set -e
  sed "s|^|$(date -u +%FT%TZ) [$tbl]   |" "$WORK_DIR/out"
  if (( rc != 0 )); then
    err=$( { grep -E 'ERROR|FAILED|DETAIL' "$WORK_DIR/out" || tail -n 3 "$WORK_DIR/out"; } \
           | awk '!seen[$0]++' | head -n 3 | tr '\n' ' ' | cut -c1-900 )
    setlog "$tbl" "status = 'failed', error = $(lit "$err")" 2>/dev/null || true
    setreg "$tbl" "state = 'failed'" 2>/dev/null || true
    report+=("FAILED   $tbl"); failures=$(( failures + 1 ))
  else
    report+=("OK       $tbl")
  fi
done
log "summary:"; printf '    %s\n' "${report[@]}"
log "done: ${#partitions[@]} partition(s), $failures failure(s)"
(( failures == 0 ))
