# PostgreSQL 16 with pg_partman and pg_cron, for the demo and CI only.
FROM postgres:16
RUN apt-get update \
 && apt-get install -y --no-install-recommends postgresql-16-partman postgresql-16-cron \
 && rm -rf /var/lib/apt/lists/*
