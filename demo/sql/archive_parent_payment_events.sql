-- Runbook Installation step 4, in the ARCHIVE database. The demo creates this
-- one late on purpose, to show a failed run that leaves production untouched.
-- Note the exact-case, quoted name: it must match production.
CREATE TABLE public."PaymentEvents" (
    event_time   timestamptz NOT NULL,
    payment_id   bigint,
    amount       numeric(12,2),
    status       text,
    PRIMARY KEY (payment_id, event_time)
) PARTITION BY RANGE (event_time);
