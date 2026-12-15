#!/usr/bin/env bash
# =====================================================================
# run_demo.sh — end-to-end demo of yb-partition-archiver on Docker
#
#   demo/run_demo.sh [yugabyte|postgres]
#
#   yugabyte (default)  two single-node YugabyteDB clusters (prod + archive)
#   postgres            the same flow on PostgreSQL 16 (fast; used by CI)
#
# Options (environment):
#   PAUSE=true    wait for Enter between steps (for a live walkthrough)
#   KEEP=false    remove the containers at the end (default: leave them up)
#
# What it shows, following the runbook:
#   1. production with pg_partman-managed monthly partitions (+ a mixed-case table)
#   2. archive_setup.sql installed; archive parent pre-created for ONE table only
#   3. pg_partman maintenance detaches the expired months -> registry 'detached'
#   4. dry run
#   5. real run: order_changes archived + dropped; PaymentEvents FAILS
#      (no archive parent) and stays in production
#   6. parent created, re-run: the failed partitions are retried and archived
#   7. results: archive log, archive cluster via the parent, files on "NFS"
#   8. restore one partition from the files into a scratch database
#   9. automatic checks (exit 1 if anything is off)
# =====================================================================
set -Eeuo pipefail
ENGINE=${1:-yugabyte}
HERE=$(cd "$(dirname "$0")" && pwd)
case $ENGINE in
  yugabyte) CLI=/home/yugabyte/bin/ysqlsh; PORT=5433; SU=yugabyte; ADMIN_DB=yugabyte ;;
  postgres) CLI=psql;                      PORT=5432; SU=postgres; ADMIN_DB=postgres ;;
  *) echo "usage: $0 [yugabyte|postgres]"; exit 2 ;;
esac
# compose command: COMPOSE="..." overrides; else "docker compose", else "docker-compose"
if [[ -n ${COMPOSE:-} ]]; then read -ra DC <<< "$COMPOSE"
elif docker compose version >/dev/null 2>&1; then DC=(docker compose)
else DC=(docker-compose); fi
DC+=(-f "$HERE/compose.$ENGINE.yml")
ENV_FILE=/opt/archiver/demo/env/$ENGINE.env
LIST=/opt/archiver/demo/tables.demo.list

if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'; else B=; G=; R=; C=; N=; fi
STEP=0
step() {
  STEP=$((STEP + 1))
  printf '\n%s━━ Step %d: %s%s\n' "$B$C" "$STEP" "$*" "$N"
  if [[ ${PAUSE:-false} == true ]]; then read -rp "   (press Enter) " _; fi
}
say()  { printf '   %s\n' "$*"; }
ok()   { printf '   %s✔ %s%s\n' "$G" "$*" "$N"; }
die()  { printf '   %s✘ %s%s\n' "$R" "$*" "$N"; exit 1; }

# SQL helpers: run the cluster's own client inside the prod (= job host) container
sqlc()     { local host=$1 db=$2; shift 2
             "${DC[@]}" exec -T prod "$CLI" -h "$host" -p "$PORT" -U "$SU" -d "$db" -X -q -v ON_ERROR_STOP=1 "$@"; }
prod_sql() { sqlc prod appdb "$@"; }
arch_sql() { sqlc archive archivedb "$@"; }
prod_val() { prod_sql -At -c "$1"; }
arch_val() { arch_sql -At -c "$1"; }
# The job runs as root in the container: a fresh Docker named volume (/mnt/archive)
# is root-owned, while the YugabyteDB image's default user is uid 10001.
archiver() { "${DC[@]}" exec -T -u root "$@" prod bash /opt/archiver/archive_partitions.sh -e "$ENV_FILE" -f "$LIST"; }

REGISTRY_Q="SELECT parent_table, table_name, state, detected_by, partition_range
            FROM partman_archive.partition_registry ORDER BY parent_table, table_name"
LOG_Q="SELECT table_name, status, rows_prod AS prod, rows_copied_out AS out, rows_copied_in AS in,
              archive_parent, left(coalesce(error, ''), 70) AS error
       FROM partman_archive.archive_log ORDER BY table_name"

# ---------------------------------------------------------------------
step "Start the production and archive clusters ($ENGINE)"
"${DC[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
"${DC[@]}" up -d --build --wait
sqlc prod    "$ADMIN_DB" -c "CREATE DATABASE appdb"
sqlc archive "$ADMIN_DB" -c "CREATE DATABASE archivedb"
sqlc archive "$ADMIN_DB" -c "CREATE DATABASE restoredb"
ok "clusters up: prod (appdb), archive (archivedb, restoredb)"

# ---------------------------------------------------------------------
step "Production: two pg_partman tables with 8 months of monthly partitions"
prod_sql -f /opt/archiver/demo/sql/prod_tables.sql
prod_sql -c "SELECT p.relname AS parent, count(*) AS partitions
             FROM pg_inherits i JOIN pg_class p ON p.oid = i.inhparent
             WHERE p.relname IN ('order_changes', 'PaymentEvents') GROUP BY 1 ORDER BY 1"
prod_sql -c "SELECT 'order_changes' AS parent_table, count(*) AS total_rows FROM public.order_changes
             UNION ALL SELECT 'PaymentEvents', count(*) FROM public.\"PaymentEvents\""

# ---------------------------------------------------------------------
step "Install the archiving objects on production (sql/archive_setup.sql)"
prod_sql -f /opt/archiver/sql/archive_setup.sql
if [[ $ENGINE == postgres ]]; then
  say "pg_cron is available here: switching the maintenance job (sql/schedule_maintenance.sql)"
  prod_sql -c "CREATE EXTENSION IF NOT EXISTS pg_cron"
  prod_sql -f /opt/archiver/sql/schedule_maintenance.sql
else
  say "(pg_cron is not enabled in this demo cluster; the demo calls the maintenance procedure itself)"
fi
prod_sql -c "SELECT state, count(*) FROM partman_archive.partition_registry GROUP BY 1 ORDER BY 1"

# ---------------------------------------------------------------------
step "Archive cluster: pre-create the parent for order_changes (PaymentEvents is 'forgotten' on purpose)"
arch_sql -f /opt/archiver/demo/sql/archive_parent_order_changes.sql
ok "public.order_changes created in archivedb; public.\"PaymentEvents\" NOT created yet"

# ---------------------------------------------------------------------
step "Monthly maintenance: retention = 3 months, pg_partman detaches the expired partitions"
prod_sql -f /opt/archiver/demo/sql/set_retention.sql
prod_sql -c "CALL partman_archive.run_maintenance()"
prod_sql -c "$REGISTRY_Q"
DETACHED=$(prod_val "SELECT count(*) FROM partman_archive.partition_registry WHERE state = 'detached'")
(( DETACHED > 0 )) || die "pg_partman detached nothing"
ok "$DETACHED partition(s) detached and recorded in the registry"

# ---------------------------------------------------------------------
step "Dry run: find and count only"
archiver -e DRY_RUN=true

# ---------------------------------------------------------------------
step "First real run: expect order_changes to succeed and PaymentEvents to FAIL (no archive parent)"
if archiver; then die "expected exit code 1 (PaymentEvents has no archive parent)"; fi
ok "exit code 1, as expected"
prod_sql -c "$LOG_Q"
STILL=$(prod_val "SELECT count(*) FROM partman_archive.partition_registry r
                  WHERE r.state = 'failed' AND to_regclass(r.table_name) IS NOT NULL")
ok "$STILL failed partition(s) are still in production — nothing was dropped"

# ---------------------------------------------------------------------
step "Fix: create the missing archive parent, then re-run (failed partitions are retried)"
arch_sql -f /opt/archiver/demo/sql/archive_parent_payment_events.sql
archiver || die "second run failed"
ok "exit code 0"

# ---------------------------------------------------------------------
step "Results"
say "archive_log (production):"
prod_sql -c "$LOG_Q"
say "registry (production):"
prod_sql -c "SELECT parent_table, state, dropped_by, count(*) FROM partman_archive.partition_registry
             GROUP BY 1, 2, 3 ORDER BY 1, 2"
say "archive cluster, queried through the parents (rows per archived partition):"
arch_sql -c "SELECT tableoid::regclass AS partition, count(*) AS rows, min(change_date), max(change_date)
             FROM public.order_changes GROUP BY 1 ORDER BY 1"
arch_sql -c "SELECT tableoid::regclass AS partition, count(*) AS rows, min(event_time), max(event_time)
             FROM public.\"PaymentEvents\" GROUP BY 1 ORDER BY 1"
say "files on the NFS target:"
"${DC[@]}" exec -T prod sh -c 'cd /mnt/archive && find . -type f | sort | head -40'

# ---------------------------------------------------------------------
step "Restore one partition from the files into a scratch database (restore_partition.sh)"
RESTORE_TBL=$(prod_val "SELECT table_name FROM partman_archive.archive_log
                        WHERE parent_table = 'public.order_changes' ORDER BY table_name LIMIT 1")
RESTORE_NAME=${RESTORE_TBL#*.}
EXPECTED=$(prod_val "SELECT rows_prod FROM partman_archive.archive_log WHERE table_name = '$RESTORE_TBL'")
RESTORE_OUT=$("${DC[@]}" exec -T -u root prod bash /opt/archiver/restore_partition.sh -e "$ENV_FILE" "$RESTORE_NAME" \
              "host=archive port=$PORT dbname=restoredb user=$SU")
echo "$RESTORE_OUT" | sed 's/^/   /'
RESTORED=$(echo "$RESTORE_OUT" | awk '/rows restored:/ {print $NF}')

# ---------------------------------------------------------------------
step "Checks"
PENDING=$(prod_val "SELECT count(*) FROM partman_archive.partition_registry WHERE state IN ('detached', 'failed', 'archiving')")
[[ $PENDING == 0 ]] || die "$PENDING partition(s) still waiting in the registry"
ok "no detached/failed partitions left in the registry"

DROPPED=$(prod_val "SELECT count(*) FROM partman_archive.archive_log WHERE status = 'dropped'")
[[ $DROPPED == "$DETACHED" ]] || die "archive_log has $DROPPED dropped, expected $DETACHED"
ok "all $DETACHED detached partitions archived, validated and dropped"

LEFT=$(prod_val "SELECT count(*) FROM partman_archive.archive_log WHERE to_regclass(table_name) IS NOT NULL")
[[ $LEFT == 0 ]] || die "$LEFT archived partition(s) still exist in production"
ok "none of them exist in production any more"

PROD_ROWS=$(prod_val "SELECT sum(rows_prod) FROM partman_archive.archive_log")
ARCH_ROWS=$(arch_val "SELECT (SELECT count(*) FROM public.order_changes) + (SELECT count(*) FROM public.\"PaymentEvents\")")
[[ $PROD_ROWS == "$ARCH_ROWS" ]] || die "archive has $ARCH_ROWS rows, production had $PROD_ROWS"
ok "archive cluster holds exactly the $ARCH_ROWS rows counted in production"

[[ $RESTORED == "$EXPECTED" ]] || die "restore loaded $RESTORED rows, expected $EXPECTED"
ok "restore of $RESTORE_NAME loaded $RESTORED rows = rows_prod"

printf '\n%sDemo finished successfully on %s.%s\n' "$B$G" "$ENGINE" "$N"
if [[ ${KEEP:-true} == true ]]; then
  cat <<EOF

The clusters are still running, to explore:
  docker compose -f demo/compose.$ENGINE.yml exec prod $CLI -h prod    -p $PORT -U $SU -d appdb
  docker compose -f demo/compose.$ENGINE.yml exec prod $CLI -h archive -p $PORT -U $SU -d archivedb
Tear down:   make down   (or: docker compose -f demo/compose.$ENGINE.yml down -v)
EOF
else
  "${DC[@]}" down -v --remove-orphans >/dev/null
fi
