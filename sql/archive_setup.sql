-- =====================================================================
-- archive_setup.sql  —  run ONCE on the PRODUCTION primary, in <APPDB>
-- State/audit table for archive_partitions.sh (replicates to the DR standby).
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS partman_archive;

-- =====================================================================
-- Table names: upper/lower case and quoting
--   partman.part_config.parent_table holds pg_partman's own form: schema.table
--   in EXACT case and WITHOUT double quotes, e.g. public.OrderChanges.
--   pg_partman requires that form (create_parent/run_maintenance compare the two
--   halves literally with pg_class/pg_namespace), so it must never be quoted.
--   Casting that text with ::regclass or to_regclass() is wrong: unquoted names
--   are folded to lower case (public.orderchanges -> "does not exist").
--
--   Everything in this package therefore resolves names with resolve_table(),
--   which accepts either form, and stores names in partman_archive tables as
--   quoted SQL identifiers (format('%I.%I')): public."OrderChanges",
--   public.order_changes. That form is safe to paste into SQL and to cast.
-- =====================================================================
CREATE OR REPLACE FUNCTION partman_archive.resolve_table(p_name text)
RETURNS regclass LANGUAGE plpgsql STABLE AS $$
DECLARE
    v regclass;
BEGIN
    IF p_name IS NULL OR btrim(p_name) = '' THEN
        RETURN NULL;
    END IF;
    -- 1. pg_partman form: schema.table, exact case, no quotes (public.OrderChanges)
    IF position('"' IN p_name) = 0 THEN
        SELECT c.oid::regclass INTO v
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = split_part(p_name, '.', 1)
          AND c.relname = split_part(p_name, '.', 2);
        IF v IS NOT NULL THEN
            RETURN v;
        END IF;
    END IF;
    -- 2. SQL identifier form: public."OrderChanges", or unquoted (folded to lower case)
    BEGIN
        v := to_regclass(p_name);
    EXCEPTION WHEN OTHERS THEN      -- malformed name, e.g. an unbalanced quote
        v := NULL;
    END;
    RETURN v;
END $$;

-- Quoted, schema-qualified identifier of a table given in either form; NULL if not found
CREATE OR REPLACE FUNCTION partman_archive.table_ident(p_name text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT format('%I.%I', n.nspname, c.relname)
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = partman_archive.resolve_table(p_name)
$$;

CREATE TABLE IF NOT EXISTS partman_archive.archive_log (
    table_name       text PRIMARY KEY,     -- schema.table of the detached partition (quoted identifier form)
    parent_table     text,                 -- quoted identifier form, e.g. public."OrderChanges"
    status           text NOT NULL DEFAULT 'started',
                     -- started -> dumped -> copied_out -> copied_in -> attached -> validated -> dropped   (or failed)
    rows_prod        bigint,               -- count(*) in production before export
    rows_copied_out  bigint,               -- CSV records written to S3/NFS
    rows_copied_in   bigint,               -- count(*) in the archive DB after load
    target_uri       text,                 -- s3://... or NFS directory
    archive_table    text,                 -- schema.table in the archive DB
    error            text,
    started_at       timestamptz DEFAULT now(),
    validated_at     timestamptz,
    dropped_at       timestamptz
);
-- added for the archive-side ATTACH step (safe on existing installs)
ALTER TABLE partman_archive.archive_log ADD COLUMN IF NOT EXISTS archive_parent text;  -- parent in the archive DB

-- Grants for the archiving role (it must OWN the partitions to drop them):
-- GRANT USAGE ON SCHEMA partman_archive TO <archiver_role>;
-- GRANT SELECT, INSERT, UPDATE ON partman_archive.archive_log TO <archiver_role>;

-- Alert: anything not dropped 2+ days after it started
-- SELECT table_name, status, error, started_at FROM partman_archive.archive_log
-- WHERE status <> 'dropped' AND started_at < now() - interval '2 days';


-- =====================================================================
-- Partition registry: one row per partition ever seen, with its state
--   attached -> detached -> archiving -> dropped        (or failed / archived)
--   standalone = a table named like a partition that has never been attached
--                (being prepared for ATTACH, or detached before the registry
--                existed). The archiver never touches standalone tables.
--   Partitions dropped by pg_partman itself (retention_keep_table = false)
--   or by hand are marked 'dropped' with dropped_by = 'outside archiver'.
-- =====================================================================
CREATE TABLE IF NOT EXISTS partman_archive.partition_registry (
    table_name       text PRIMARY KEY,        -- schema.table of the partition
    parent_table     text NOT NULL,           -- quoted identifier form, e.g. public."OrderChanges"
    partition_range  text,                    -- e.g. FOR VALUES FROM ('2026-05-01 00:00:00') TO ('2026-06-01 00:00:00')
    state            text NOT NULL,           -- attached | detached | archiving | archived | dropped | failed | standalone
    detected_by      text,                    -- event (trigger) | maintenance | scan
    dropped_by       text,                    -- archiver | outside archiver
    first_seen_at    timestamptz NOT NULL DEFAULT now(),
    detached_at      timestamptz,
    dropped_at       timestamptz,
    updated_at       timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- sync_partitions(): bring the registry in line with the catalog
--   * every attached partition: upsert as 'attached' and keep its range
--     (the range is only readable while attached, so it is captured here)
--   * registered as attached but no longer attached:
--       table still exists -> 'detached', detached_at = now()
--       table gone         -> 'dropped' (outside archiver)
--   * tables matching <parent>_pYYYY... never seen attached: 'standalone'
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE partman_archive.sync_partitions(p_detected_by text DEFAULT 'scan')
LANGUAGE plpgsql AS $$
BEGIN
    -- 1. attached partitions
    --    (part_config names are exact case and unquoted: resolve_table(), never ::regclass)
    INSERT INTO partman_archive.partition_registry (table_name, parent_table, partition_range, state)
    SELECT format('%I.%I', n.nspname, c.relname), format('%I.%I', pn.nspname, p.relname),
           pg_get_expr(c.relpartbound, c.oid), 'attached'
    FROM partman.part_config pc
    JOIN pg_class     p  ON p.oid = partman_archive.resolve_table(pc.parent_table)
    JOIN pg_namespace pn ON pn.oid = p.relnamespace
    JOIN pg_inherits  i  ON i.inhparent = p.oid
    JOIN pg_class     c  ON c.oid = i.inhrelid
    JOIN pg_namespace n  ON n.oid = c.relnamespace
    ON CONFLICT (table_name) DO UPDATE
       SET partition_range = EXCLUDED.partition_range,
           state = 'attached', detached_at = NULL, detected_by = NULL, updated_at = now()
       WHERE partman_archive.partition_registry.state <> 'attached'
          OR partman_archive.partition_registry.partition_range IS DISTINCT FROM EXCLUDED.partition_range;

    -- 2a. registered as attached, now detached but still present
    UPDATE partman_archive.partition_registry r
    SET state = 'detached', detached_at = now(), detected_by = p_detected_by, updated_at = now()
    WHERE r.state = 'attached'
      AND to_regclass(r.table_name) IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhrelid = to_regclass(r.table_name));

    -- 2b. registered but the table no longer exists (dropped by pg_partman or by hand)
    UPDATE partman_archive.partition_registry r
    SET state = 'dropped', dropped_at = now(), dropped_by = 'outside archiver', updated_at = now()
    WHERE r.state IN ('attached', 'detached', 'failed', 'standalone')
      AND to_regclass(r.table_name) IS NULL;

    -- 3. tables named like partitions that were never seen attached: 'standalone'
    --    (not archived until someone confirms them, see "Backlog" below)
    INSERT INTO partman_archive.partition_registry
           (table_name, parent_table, state, detected_by)
    SELECT format('%I.%I', n.nspname, c.relname), format('%I.%I', n.nspname, p.relname), 'standalone', 'scan'
    FROM partman.part_config pc
    JOIN pg_class     p ON p.oid = partman_archive.resolve_table(pc.parent_table)
    JOIN pg_namespace n ON n.oid = p.relnamespace
    JOIN pg_class     c ON c.relnamespace = n.oid AND c.relkind = 'r' AND NOT c.relispartition
                       -- <parent>_pYYYY..., case-sensitive; compared literally, not as a regex,
                       -- so names containing $ or other regex characters are matched correctly
                       AND left(c.relname, length(p.relname) + 2) = p.relname || '_p'
                       AND substr(c.relname, length(p.relname) + 3) ~ '^[0-9]{4}'
    ON CONFLICT (table_name) DO NOTHING;
END $$;

-- ---------------------------------------------------------------------
-- run_maintenance(): pg_partman maintenance with the registry kept in step.
-- Schedule THIS instead of partman.run_maintenance():
--   SELECT cron.unschedule('partman-maintenance');
--   SELECT cron.schedule('partman-maintenance', '30 0 * * *',
--                        $$CALL partman_archive.run_maintenance()$$);
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE partman_archive.run_maintenance()
LANGUAGE plpgsql AS $$
BEGIN
    CALL partman_archive.sync_partitions('scan');         -- capture ranges, catch manual detaches
    PERFORM partman.run_maintenance();                    -- create future, detach expired
    CALL partman_archive.sync_partitions('maintenance');  -- record what maintenance detached
END $$;


-- =====================================================================
-- Automatic registry updates (DDL event trigger) — ON BY DEFAULT
--   Fires after every CREATE / ALTER / DROP TABLE in this database, so
--   adding a partition, ATTACH, DETACH (by hand or by pg_partman) and DROP
--   are recorded in partition_registry immediately, with no explicit call.
--   Creating an event trigger requires a superuser.
--   Any error inside the sync is caught and turned into a WARNING, so the
--   trigger can never fail or roll back the DDL that fired it.
--   Disable: ALTER EVENT TRIGGER trg_partition_registry DISABLE;
--   Remove:  DROP EVENT TRIGGER trg_partition_registry;
-- =====================================================================
CREATE OR REPLACE FUNCTION partman_archive.on_table_ddl() RETURNS event_trigger
LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        CALL partman_archive.sync_partitions('event');
    EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'partition_registry not updated (%): run CALL partman_archive.sync_partitions()', SQLERRM;
    END;
END $$;

DROP EVENT TRIGGER IF EXISTS trg_partition_registry;
CREATE EVENT TRIGGER trg_partition_registry
    ON ddl_command_end
    WHEN TAG IN ('CREATE TABLE', 'ALTER TABLE', 'DROP TABLE')
    EXECUTE FUNCTION partman_archive.on_table_ddl();

-- Existing installs: convert parent names stored in pg_partman's unquoted form
-- (public.OrderChanges) to the quoted identifier form (public."OrderChanges").
-- Idempotent; lower-case names are unchanged; names that no longer resolve are left as they are.
UPDATE partman_archive.partition_registry
SET parent_table = partman_archive.table_ident(parent_table)
WHERE partman_archive.table_ident(parent_table) IS DISTINCT FROM parent_table
  AND partman_archive.table_ident(parent_table) IS NOT NULL;
UPDATE partman_archive.archive_log
SET parent_table = partman_archive.table_ident(parent_table)
WHERE partman_archive.table_ident(parent_table) IS DISTINCT FROM parent_table
  AND partman_archive.table_ident(parent_table) IS NOT NULL;

-- Initial load of the registry from the current catalog
CALL partman_archive.sync_partitions('scan');

-- Grants for the archiving role:
-- GRANT SELECT, INSERT, UPDATE ON partman_archive.partition_registry TO <archiver_role>;
-- GRANT EXECUTE ON PROCEDURE partman_archive.sync_partitions(text) TO <archiver_role>;

-- Backlog: partitions detached BEFORE the registry was installed show up as
-- 'standalone'. Check them, then release the ones to archive:
--   SELECT table_name FROM partman_archive.partition_registry WHERE state = 'standalone';
--   UPDATE partman_archive.partition_registry SET state = 'detached', detached_at = now(), updated_at = now()
--   WHERE state = 'standalone' AND table_name IN ('public.order_changes_p2026_01', ...);

-- Useful queries
-- Current detached partitions waiting for archiving:
--   SELECT table_name, partition_range, detached_at, detected_by
--   FROM partman_archive.partition_registry WHERE state IN ('detached', 'failed') ORDER BY detached_at;
-- Full lifecycle of one table:
--   SELECT table_name, state, partition_range, first_seen_at, detached_at, dropped_at, dropped_by
--   FROM partman_archive.partition_registry WHERE parent_table = 'public.order_changes' ORDER BY table_name;
