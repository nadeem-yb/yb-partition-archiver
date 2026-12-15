-- =====================================================================
-- schedule_maintenance.sql — run on the PRODUCTION primary, in the database
-- named by ysql_cron_database_name, as a superuser. Replaces a direct
-- partman.run_maintenance() job with the registry-aware wrapper.
-- =====================================================================
SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = 'partman-maintenance';

SELECT cron.schedule('partman-maintenance', '30 0 * * *',
                     $$CALL partman_archive.run_maintenance()$$);

-- Optional safety net if the event trigger is disabled or not allowed:
-- SELECT cron.schedule('partition-registry-sync', '*/15 * * * *',
--                      $$CALL partman_archive.sync_partitions()$$);

SELECT jobid, jobname, schedule, command, active FROM cron.job ORDER BY jobid;
