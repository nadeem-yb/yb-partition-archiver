-- =====================================================================
-- status_queries.sql — day-to-day checks (run on the PRODUCTION primary)
-- =====================================================================

-- 1. Partitions waiting to be archived
SELECT table_name, partition_range, detached_at, detected_by
FROM partman_archive.partition_registry
WHERE state IN ('detached', 'failed') ORDER BY detached_at;

-- 2. Tables named like partitions that were never attached (review, then release)
SELECT table_name, first_seen_at FROM partman_archive.partition_registry
WHERE state = 'standalone' ORDER BY table_name;
-- release one for archiving:
-- UPDATE partman_archive.partition_registry SET state = 'detached', detached_at = now(), updated_at = now()
-- WHERE state = 'standalone' AND table_name = 'public.order_changes_p2026_01';

-- 3. Archiving history with the three counts
SELECT table_name, status, rows_prod, rows_copied_out, rows_copied_in,
       target_uri, validated_at, dropped_at
FROM partman_archive.archive_log ORDER BY started_at DESC LIMIT 50;

-- 4. Failures to investigate
SELECT table_name, status, error, started_at
FROM partman_archive.archive_log WHERE status = 'failed';

-- 5. ALERT: anything not dropped 2+ days after archiving started
SELECT table_name, status, error, started_at
FROM partman_archive.archive_log
WHERE status <> 'dropped' AND started_at < now() - interval '2 days';

-- 6. ALERT: detached partitions waiting more than 2 days
SELECT table_name, detached_at FROM partman_archive.partition_registry
WHERE state = 'detached' AND detached_at < now() - interval '2 days';

-- 7. Full lifecycle of one parent table
--    resolve_table() accepts the name in either form, so mixed case works without quoting:
--    'public.OrderChanges' (as in part_config) or 'public."OrderChanges"'
SELECT table_name, state, partition_range, first_seen_at, detached_at, dropped_at, dropped_by
FROM partman_archive.partition_registry
WHERE partman_archive.resolve_table(parent_table) = partman_archive.resolve_table('public.order_changes')
ORDER BY table_name;

-- 8. Is the event trigger installed and enabled? (evtenabled 'O' = on, 'D' = disabled)
SELECT evtname, evtevent, evtenabled FROM pg_event_trigger WHERE evtname = 'trg_partition_registry';
