# yb-partition-archiver

[![CI](https://github.com/nadeem-yb/yb-partition-archiver/actions/workflows/ci.yml/badge.svg)](https://github.com/nadeem-yb/yb-partition-archiver/actions/workflows/ci.yml)

Automated, verified archiving of expired **pg_partman** partitions on **YugabyteDB**.

Every night the archiver picks up each partition that pg_partman has detached and:

1. copies it to S3 or NFS as `ddl.sql` + gzipped CSV,
2. loads it into a separate archive cluster,
3. attaches it to the matching parent table there,
4. proves the copy is complete. It checks that four independent row counts agree: the production count, the exported records, the archive table, and the rows visible through the archive parent.

Only then does it drop the partition from production. A partition that fails any step stays in production, and the next run retries it.

Full operator documentation: [docs/runbook.pdf](docs/runbook.pdf).

```mermaid
flowchart LR
  subgraph P[Production cluster]
    M["1 pg_partman maintenance<br/>detaches expired month"] --> R["2 registry: detached<br/>(event trigger)"]
    R --> A["3 archiver: count rows,<br/>ysql_dump DDL"]
    A --> O["4 COPY OUT<br/>CSV, records counted"]
    D["9 DROP partition<br/>registry: dropped"]
  end
  subgraph S[S3 / NFS]
    F["ddl.sql +<br/>part_*.csv.gz"]
  end
  subgraph X[Archive cluster]
    I["5 import DDL"] --> C["6 COPY IN<br/>count rows"] --> T["7 ATTACH to<br/>pre-created parent"]
  end
  O --> F --> I
  T --> V{"8 prod = out<br/>= in = parent?"}
  V -- yes --> D
  V -- no --> K["failed: kept in prod,<br/>retried next run"]
```

## Try it: end-to-end demo

The demo needs Docker (or Podman with `docker-compose`) and about 3 GB of free memory. It starts two single-node YugabyteDB clusters: **production** with pg_partman, and **archive**. A shared volume plays the role of the NFS share. The demo then runs the whole workflow:

```bash
make demo              # YugabyteDB (about 2–3 minutes after the image is pulled)
make walkthrough       # same, pausing between steps; for presenting
make demo-postgres     # same flow on PostgreSQL 16 (fast; also run in CI)
make down              # remove the containers
```

| Step | What you see |
|---|---|
| 1–2 | Production gets `public.order_changes` and the mixed-case `public."PaymentEvents"`. pg_partman manages both, with 8 months of monthly partitions and data |
| 3 | `sql/archive_setup.sql` installs the registry, the archive log, the procedures and the event trigger |
| 4 | The archive parent is pre-created for `order_changes` only. `PaymentEvents` is left out **on purpose** |
| 5 | Retention is set to 3 months. `partman_archive.run_maintenance()` detaches 10 partitions, and the event trigger records them as `detached` |
| 6 | Dry run |
| 7 | Real run: the `order_changes` months are archived, validated and dropped. The `PaymentEvents` months **fail** (no archive parent), stay in production, and the exit code is 1 |
| 8 | After the parent is created, a re-run retries the failed months, which succeed |
| 9 | The archive log with all counts, the archive cluster queried through its parents, and the files on the "NFS" share |
| 10 | `restore_partition.sh` reloads one month from the files into a scratch database |
| 11 | Automatic checks: nothing pending, every partition dropped, row totals equal, restore count equal |

When the demo finishes, the containers keep running so you can look around (the connect commands are printed). Set `KEEP=false` to remove them automatically.

## Repository layout

| Path | Where it runs | Purpose |
|---|---|---|
| `archive_partitions.sh` | Job host | The archiver: find detached partitions, dump DDL, copy out, copy in, attach in archive DB, validate, drop |
| `restore_partition.sh` | Job host | Reload an archived partition from S3/NFS into any cluster |
| `archive.env` | Job host | Settings: connections, S3/NFS target, options (no passwords) |
| `tables.list` | Job host | Parent tables to archive, one per line |
| `pgpass.example` | Job host | Template for the `.pgpass` password file (both clusters) |
| `crontab.example` | Job host | Daily schedule line |
| `sql/archive_setup.sql` | Production, once, superuser | Registry, audit log, procedures, event trigger |
| `sql/schedule_maintenance.sql` | Production, once, superuser | Point the pg_cron maintenance job at `partman_archive.run_maintenance()` |
| `sql/status_queries.sql` | Production | Day-to-day checks and alert queries |
| `sql/uninstall.sql` | Production | Remove the archiving objects (archived data is kept) |
| `k8s/` | Kubernetes | `Dockerfile`, `archive-cronjob.yaml`, `configmap-example.yaml`: alternative to cron on a host |
| `demo/` | Docker | The end-to-end demo above |
| `docs/runbook.pdf` | — | Runbook: design, installation, configuration, monitoring, troubleshooting |

## Install in production (summary)

See the [runbook](docs/runbook.pdf) for prerequisites, grants and the pre-production checklist.

1. **Production primary, as superuser:** `ysqlsh -h <prod> -U yugabyte -d <APPDB> -f sql/archive_setup.sql`
2. **Production, cron database, as superuser:** `ysqlsh ... -f sql/schedule_maintenance.sql`
3. **Grant the archiver role** (runbook step 3). The role must **own** the partitions so it can drop them.
4. **Archive DB (user action):** create each parent table with the same `schema.name` and columns as production, `PARTITION BY RANGE` on the same column, and no overlapping or default partitions.
5. **Job host:** `make package` (or download a release), extract to `/opt/archiver`, then fill in `archive.env`, `tables.list` and `.pgpass` (`chmod 600`).
6. **Preview:** `DRY_RUN=true /opt/archiver/archive_partitions.sh -e /opt/archiver/archive.env -f /opt/archiver/tables.list`
7. **Schedule:** add the line from `crontab.example` (`crontab -e`), or deploy `k8s/`.

### Kubernetes

```bash
make image IMAGE=<registry>/yb-partition-archiver YB_VERSION=<cluster version>   # ysqlsh/ysql_dump must match
docker push <registry>/yb-partition-archiver:<tag>
kubectl create namespace yb-archiver
kubectl -n yb-archiver create secret generic yb-partition-archiver \
  --from-file=pgpass=.pgpass --from-file=prod_ca.crt=certs/prod_ca.crt --from-file=archive_ca.crt=certs/archive_ca.crt
# edit the ConfigMap part of k8s/configmap-example.yaml (skip its Secret, created above) and the image in archive-cronjob.yaml
kubectl apply -f k8s/archive-cronjob.yaml   # plus your edited ConfigMap
```

## Configuration

| Setting | Default | Meaning |
|---|---|---|
| `PROD_CONN`, `ARCHIVE_CONN` | — | libpq connection strings; passwords come from `PGPASSFILE` |
| `TARGET` | `s3` | `s3` (with `S3_PREFIX`, `SSE_ARGS`) or `nfs` (with `NFS_DIR`) |
| `CHUNKS` | `16` | CSV files per partition, split by `yb_hash_code()` of the first PK column |
| `LATEST_ONLY` | `false` | `true`: only the newest detached partition per parent |
| `ARCHIVE_ATTACH` | `true` | Attach to the pre-created parent in the archive DB |
| `DROP_AFTER_VALIDATE` | `true` | `false`: archive and validate, but keep the table in production |
| `DRY_RUN` | `false` | Find and count only |
| `REPLACE_NONEMPTY` | `false` | Allow replacing a non-empty archive table of the same name (check it first) |
| `PSQL`, `DUMP` | `ysqlsh`, `ysql_dump` | Client binaries |
| `LOCK_FILE` | `/tmp/archive_partitions.lock` | Prevents two runs at once |

**Exit codes:** `0` means every partition succeeded. `1` means at least one failed; it is kept in production and retried on the next run. `2` means a configuration problem stopped the run before it started.

## Mixed-case table names

Keep `partman.part_config.parent_table` exactly as pg_partman writes it: `schema.table`, exact case, **no double quotes** (e.g. `public.OrderChanges`). pg_partman compares that text literally with the catalog. A quoted value breaks `create_parent` and makes `partman.run_maintenance()` fail for every table.

The package handles case itself:

- `partman_archive.resolve_table()` accepts either `public.OrderChanges` or `public."OrderChanges"`.
- The registry and the archive log store the quoted form.
- In `tables.list`, either form works.
- The archive-DB parent must have the same exact-case name.

The demo covers this with `public."PaymentEvents"`.

Always run the scripts with bash (or directly). If they are started with `sh`, they re-launch themselves under bash.

## Development

- `make lint`: `bash -n` and ShellCheck (settings in `.shellcheckrc`).
- CI (`.github/workflows/ci.yml`): runs lint and the package build, then the end-to-end demo on **PostgreSQL 16** and on **YugabyteDB**, then builds and smoke-tests the k8s image.
- Releases: push a tag `vX.Y.Z`. `release.yml` attaches `yb-partition-archiver-vX.Y.Z.tar.gz` to a GitHub release.

Tested end to end with YugabyteDB `2026.1.2.0-b137` (pg_partman 4.x) and PostgreSQL 16 (pg_partman 5.x, pg_cron). Before production, rehearse on a non-production xCluster DR pair, as the runbook's checklist describes.
