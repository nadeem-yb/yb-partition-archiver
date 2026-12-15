-- Keep 3 months in production; older partitions are DETACHED (not dropped)
-- by pg_partman so the archiver can pick them up.
UPDATE partman.part_config
SET retention = '3 months', retention_keep_table = true
WHERE parent_table IN ('public.order_changes', 'public.PaymentEvents');

SELECT parent_table, partition_interval, retention, retention_keep_table FROM partman.part_config ORDER BY 1;
