#!/usr/bin/env bash
# =====================================================================
# restore_partition.sh — reload an archived partition from S3/NFS into any
# cluster (for example a scratch database), using the saved ddl.sql and CSV.
#
#   restore_partition.sh -e archive.env <partition_name> "<target libpq conn>"
#   e.g. restore_partition.sh -e /opt/archiver/archive.env order_changes_p2026_05 \
#          "host=10.9.0.5 port=5433 dbname=restore_db user=yugabyte"
#
# Creates the table from ddl.sql, loads every part_*.csv.gz, prints the row
# count. Compare it with rows_prod in partman_archive.archive_log.
# =====================================================================
if [ -z "${BASH_VERSION:-}" ] || (shopt -qo posix) 2>/dev/null; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning"
while getopts "e:" opt; do case $opt in e) set -a; . "$OPTARG"; set +a ;; *) exit 2 ;; esac; done
shift $((OPTIND - 1))
[[ $# -eq 2 ]] || { sed -n '3,13p' "$0"; exit 2; }
name=$1; conn=$2
PSQL=${PSQL:-ysqlsh}; AWS=${AWS:-aws}; TARGET=${TARGET:-s3}
if [[ $TARGET == s3 ]]; then src="${S3_PREFIX%/}/$name"; get() { $AWS s3 cp "$1" - --only-show-errors; }
                         list() { $AWS s3 ls "$src/" | awk '{print $NF}' | grep '^part_.*\.csv\.gz$' | sort; }
else src="${NFS_DIR%/}/$name"; get() { cat "$1"; }; list() { ls "$src" | grep '^part_.*\.csv\.gz$' | sort; }; fi
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
get "$src/ddl.sql" > "$tmp"
table=$(grep -m1 -oE 'CREATE TABLE [^ (]+' "$tmp" | awk '{print $3}')
schema=${table%%.*}
echo "restoring $table from $src"
"$PSQL" "$conn" -X -q -v ON_ERROR_STOP=1 -c "CREATE SCHEMA IF NOT EXISTS $schema"
"$PSQL" "$conn" -X -q -v ON_ERROR_STOP=1 -f "$tmp" >/dev/null
for f in $(list); do
  get "$src/$f" | gzip -dc | "$PSQL" "$conn" -X -q -v ON_ERROR_STOP=1 -c "\\copy $table FROM STDIN WITH (FORMAT csv, HEADER true)"
done
echo "rows restored: $("$PSQL" "$conn" -X -At -c "SELECT count(*) FROM $table")"
