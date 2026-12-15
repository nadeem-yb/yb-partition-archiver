-- =====================================================================
-- uninstall.sql — removes the archiving objects from PRODUCTION.
-- Archived data in S3/NFS and in the archive cluster is NOT touched.
-- Export partman_archive.archive_log first if you need the audit history.
-- =====================================================================
SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname IN ('partition-registry-sync');
-- Point maintenance back at pg_partman directly:
SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = 'partman-maintenance';
SELECT cron.schedule('partman-maintenance', '30 0 * * *', $$SELECT partman.run_maintenance()$$);

DROP EVENT TRIGGER IF EXISTS trg_partition_registry;
DROP SCHEMA IF EXISTS partman_archive CASCADE;
