-- Runbook Installation step 4, in the ARCHIVE database: pre-create the parent.
-- Same columns and partition column as production; no pg_partman here.
CREATE TABLE public.order_changes (
    change_date  timestamp NOT NULL,
    id           bigint,
    type         text,
    description  text,
    PRIMARY KEY (id, change_date)
) PARTITION BY RANGE (change_date);
CREATE INDEX ON public.order_changes (type);
