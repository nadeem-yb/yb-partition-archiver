-- =====================================================================
-- Demo "production" database: two pg_partman-managed tables with ~8 months
-- of monthly partitions and data. One table has a mixed-case name to show
-- that the archiver handles pg_partman's unquoted form (public.PaymentEvents).
-- Run in database appdb on the production cluster.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS partman;
CREATE EXTENSION IF NOT EXISTS pg_partman SCHEMA partman;

CREATE TABLE public.order_changes (
    change_date  timestamp NOT NULL,
    id           bigint,
    type         text,
    description  text,
    PRIMARY KEY (id, change_date)
) PARTITION BY RANGE (change_date);
CREATE INDEX ON public.order_changes (type);

CREATE TABLE public."PaymentEvents" (
    event_time   timestamptz NOT NULL,
    payment_id   bigint,
    amount       numeric(12,2),
    status       text,
    PRIMARY KEY (payment_id, event_time)
) PARTITION BY RANGE (event_time);

-- Monthly partitions starting 8 months back; works with pg_partman 4.x and 5.x.
DO $$
DECLARE
    v_major int := split_part((SELECT extversion FROM pg_extension WHERE extname = 'pg_partman'), '.', 1)::int;
    v_start text := to_char(date_trunc('month', now()) - interval '8 months', 'YYYY-MM-DD');
BEGIN
    IF v_major >= 5 THEN
        PERFORM partman.create_parent(p_parent_table => 'public.order_changes', p_control => 'change_date',
                                      p_interval => '1 month', p_start_partition => v_start, p_premake => 2);
        PERFORM partman.create_parent(p_parent_table => 'public.PaymentEvents', p_control => 'event_time',
                                      p_interval => '1 month', p_start_partition => v_start, p_premake => 2);
    ELSE
        PERFORM partman.create_parent(p_parent_table => 'public.order_changes', p_control => 'change_date',
                                      p_type => 'native', p_interval => 'monthly',
                                      p_start_partition => v_start, p_premake => 2);
        PERFORM partman.create_parent(p_parent_table => 'public.PaymentEvents', p_control => 'event_time',
                                      p_type => 'native', p_interval => 'monthly',
                                      p_start_partition => v_start, p_premake => 2);
    END IF;
END $$;

-- One order change per hour, one payment event every 90 minutes, up to now.
INSERT INTO public.order_changes (change_date, id, type, description)
SELECT ts, row_number() OVER (ORDER BY ts),
       (ARRAY['created', 'updated', 'shipped', 'cancelled'])[1 + extract(hour FROM ts)::int % 4],
       'order change at ' || ts
FROM generate_series(date_trunc('month', now()) - interval '8 months', now(), interval '1 hour') AS ts;

INSERT INTO public."PaymentEvents" (event_time, payment_id, amount, status)
SELECT ts, row_number() OVER (ORDER BY ts),
       round((10 + random() * 990)::numeric, 2),
       (ARRAY['authorized', 'captured', 'refunded'])[1 + extract(hour FROM ts)::int % 3]
FROM generate_series(date_trunc('month', now()) - interval '8 months', now(), interval '90 minutes') AS ts;
