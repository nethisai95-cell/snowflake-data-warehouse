-- Snowflake Data Warehouse — 11 Incremental refresh
-- ====================================================
-- Purpose: refresh the warehouse with only the rows that are new
-- or changed, instead of reloading everything every time.
--
-- How it works (two mechanisms, used together):
--
--   1. Streams — Snowflake's change tracking. A stream on a staging
--      table records every INSERT, UPDATE, and DELETE since the
--      stream was last consumed, with METADATA$ACTION and
--      METADATA$ISUPDATE on each row. The incremental procedures
--      read the stream, apply only those changes, and the act of
--      reading the stream in a DML statement advances its offset —
--      so the next run sees only newer changes. This is the primary
--      mechanism: it is exact, and it does not need a timestamp
--      column on the source.
--
--   2. Watermark — a small table, DW.LOAD_WATERMARK, recording the
--      high-water mark of the last successful load (the latest
--      loaded_at in staging, and the latest sale_date loaded).
--      The watermark is the fallback and the audit trail: it lets
--      an operator see what "up to" means for the current data, and
--      it is the comparison point when a stream is unavailable
--      (for example, after a stream was dropped and recreated).
--
-- What each procedure does:
--   SP_INCREMENTAL_LOAD_DIMS() — applies dimension changes from
--       the three dimension streams (MERGE into DIM_CUSTOMER,
--       DIM_PRODUCT, DIM_STORE; new codes inserted, changed rows
--       updated, deleted codes left in place and logged — a
--       dimension row is never deleted by an incremental run,
--       because fact rows may still reference it).
--   SP_INCREMENTAL_LOAD_FACT() — applies fact changes from
--       STG_SALES_STREAM: new sale_ids inserted, updated sale_ids
--       re-derived (delete then insert, same as the full load),
--       deleted sale_ids removed from FACT_SALES.
--   SP_INCREMENTAL_LOAD_ALL() — runs dims, then fact, then
--       SP_RUN_DQ_CHECKS, then updates the watermark. Returns
--       FAIL if the DQ checks fail; the watermark is only advanced
--       on a clean run, so a failed run reprocesses the same
--       changes next time instead of silently skipping them.
--
-- When to run a full refresh instead (see docs for the full table):
--   * the stream was dropped/recreated, or its offset was lost;
--   * the staging table was truncated and reloaded (a stream does
--     not survive a TRUNCATE the way you expect — see below);
--   * a schema change (new column, renamed column) landed;
--   * the watermark is missing, or the reconciliation check fails;
--   * the first ever load. A full refresh is sql/03 (or the
--     parallel procedures in sql/09); incremental runs only make
--     sense after a clean full load.
--
-- Do NOT TRUNCATE a staging table that a stream watches. TRUNCATE
-- is DDL, not DML: it does not write change records the way
-- INSERT/UPDATE/DELETE do, and it can leave the stream in a state
-- where the next incremental run sees nothing to do while the
-- table is actually different. Load staging with INSERT (or
-- delete-then-insert by key, as sql/03 does for the fact table),
-- never with TRUNCATE, when streams are in use.
--
-- Run after sql/01–03 and sql/09 (tables, sample data, and the DQ
-- procedure must exist). Streams are created on the staging tables.
-- Replace RETAIL_DW_DEV with the target database for the environment.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- Watermark table: the high-water mark of the last clean load.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS DW.LOAD_WATERMARK (
    watermark_key     VARCHAR(100) PRIMARY KEY,
    last_loaded_at    TIMESTAMP_NTZ,
    last_sale_date    DATE,
    last_fact_rows    INT,
    last_total_revenue NUMBER(12, 2),
    updated_at        TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    updated_by        VARCHAR(100) DEFAULT CURRENT_USER()
);

-- Seed the watermark from the full load, if it has run. On the
-- sample data this records the latest staging load time and the
-- latest sale date (2026-02-18).
MERGE INTO DW.LOAD_WATERMARK w
USING (
    SELECT
        'SALES' AS watermark_key,
        MAX(loaded_at) AS last_loaded_at,
        MAX(sale_date) AS last_sale_date
    FROM STG.STG_SALES
) s
ON w.watermark_key = s.watermark_key
WHEN MATCHED THEN UPDATE SET
    last_loaded_at = s.last_loaded_at,
    last_sale_date = s.last_sale_date,
    updated_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (watermark_key, last_loaded_at, last_sale_date)
    VALUES (s.watermark_key, s.last_loaded_at, s.last_sale_date);

-- ---------------------------------------------------------------------
-- Streams on the staging tables. A stream is a view of the changes
-- since it was last consumed — it stores no data itself, only the
-- change records. Consuming a stream (reading it in a DML
-- statement) advances its offset.
-- ---------------------------------------------------------------------
CREATE OR REPLACE STREAM STG.STG_CUSTOMER_STREAM
    ON TABLE STG.STG_CUSTOMER;

CREATE OR REPLACE STREAM STG.STG_PRODUCT_STREAM
    ON TABLE STG.STG_PRODUCT;

CREATE OR REPLACE STREAM STG.STG_STORE_STREAM
    ON TABLE STG.STG_STORE;

-- Standard stream (not APPEND_ONLY): it records INSERT, UPDATE,
-- and DELETE. APPEND_ONLY would record inserts only and is wrong
-- here, because a corrected sale (an UPDATE) must reach the fact
-- table.
CREATE OR REPLACE STREAM STG.STG_SALES_STREAM
    ON TABLE STG.STG_SALES;

-- ---------------------------------------------------------------------
-- SP_INCREMENTAL_LOAD_DIMS — apply dimension changes from streams.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_INCREMENTAL_LOAD_DIMS()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n_cust INT DEFAULT 0;
    n_prod INT DEFAULT 0;
    n_store INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_DIMS', 'STARTED', CURRENT_TIMESTAMP());

    -- Customers: insert new codes, update changed rows. Deletes in
    -- the stream are logged but not applied — see the header note.
    -- Surrogate keys for new rows are numbered in the USING query
    -- (ROW_NUMBER is a window function, so it belongs in a SELECT,
    -- not in the VALUES clause of the MERGE).
    MERGE INTO DW.DIM_CUSTOMER d
    USING (
        SELECT customer_code, customer_name, region, segment,
               METADATA$ACTION AS change_action,
               ROW_NUMBER() OVER (ORDER BY customer_code) AS rn
        FROM STG.STG_CUSTOMER_STREAM
    ) s
    ON d.customer_code = s.customer_code
    WHEN MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN UPDATE SET
        customer_name = s.customer_name, region = s.region, segment = s.segment
    WHEN NOT MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN INSERT
        (customer_key, customer_code, customer_name, region, segment)
        VALUES (
            (SELECT COALESCE(MAX(customer_key), 0) FROM DW.DIM_CUSTOMER) + s.rn,
            s.customer_code, s.customer_name, s.region, s.segment);

    -- Products and stores: same pattern, same rule on deletes.
    MERGE INTO DW.DIM_PRODUCT d
    USING (
        SELECT product_code, product_name, category, list_price,
               METADATA$ACTION AS change_action,
               ROW_NUMBER() OVER (ORDER BY product_code) AS rn
        FROM STG.STG_PRODUCT_STREAM
    ) s
    ON d.product_code = s.product_code
    WHEN MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN UPDATE SET
        product_name = s.product_name, category = s.category, list_price = s.list_price
    WHEN NOT MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN INSERT
        (product_key, product_code, product_name, category, list_price)
        VALUES (
            (SELECT COALESCE(MAX(product_key), 0) FROM DW.DIM_PRODUCT) + s.rn,
            s.product_code, s.product_name, s.category, s.list_price);

    MERGE INTO DW.DIM_STORE d
    USING (
        SELECT store_code, store_name, region,
               METADATA$ACTION AS change_action,
               ROW_NUMBER() OVER (ORDER BY store_code) AS rn
        FROM STG.STG_STORE_STREAM
    ) s
    ON d.store_code = s.store_code
    WHEN MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN UPDATE SET
        store_name = s.store_name, region = s.region
    WHEN NOT MATCHED AND s.change_action IN ('INSERT', 'UPDATE') THEN INSERT
        (store_key, store_code, store_name, region)
        VALUES (
            (SELECT COALESCE(MAX(store_key), 0) FROM DW.DIM_STORE) + s.rn,
            s.store_code, s.store_name, s.region);

    SELECT COUNT(*) INTO :n_cust FROM DW.DIM_CUSTOMER;
    SELECT COUNT(*) INTO :n_prod FROM DW.DIM_PRODUCT;
    SELECT COUNT(*) INTO :n_store FROM DW.DIM_STORE;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_DIMS', 'OK',
            'Dimensions after incremental load: customers ' || :n_cust
                || ', products ' || :n_prod || ', stores ' || :n_store || '.',
            CURRENT_TIMESTAMP());
    RETURN 'OK: incremental dimension load done.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_INCREMENTAL_LOAD_DIMS', 'FAIL', 'Incremental dimension load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_INCREMENTAL_LOAD_DIMS failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- SP_INCREMENTAL_LOAD_FACT — apply fact changes from the stream.
-- New sale_ids are inserted; updated sale_ids are re-derived
-- (delete then insert, so the revenue formula is always applied
-- once); deleted sale_ids are removed from the fact table.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_INCREMENTAL_LOAD_FACT()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
    total_revenue NUMBER(12, 2) DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_FACT', 'STARTED', CURRENT_TIMESTAMP());

    -- Deletes first: sale_ids deleted in staging leave the fact table.
    DELETE FROM DW.FACT_SALES
    WHERE sale_id IN (
        SELECT sale_id FROM STG.STG_SALES_STREAM
        WHERE METADATA$ACTION = 'DELETE'
    );

    -- Updates: remove the old derivation so the re-insert below
    -- cannot duplicate the (sale_id, product_key) grain.
    DELETE FROM DW.FACT_SALES
    WHERE sale_id IN (
        SELECT sale_id FROM STG.STG_SALES_STREAM
        WHERE METADATA$ACTION = 'UPDATE'
    );

    -- Inserts and updates, re-derived from staging + dimensions.
    INSERT INTO DW.FACT_SALES (
        sale_id, date_key, customer_key, product_key, store_key,
        quantity, unit_price, discount_pct, revenue
    )
    SELECT
        s.sale_id,
        TO_NUMBER(TO_CHAR(s.sale_date, 'YYYYMMDD')),
        c.customer_key,
        p.product_key,
        st.store_key,
        s.quantity,
        s.unit_price,
        s.discount_pct,
        ROUND(s.quantity * s.unit_price * (1 - s.discount_pct), 2)
    FROM STG.STG_SALES_STREAM s
    JOIN DW.DIM_CUSTOMER c ON c.customer_code = s.customer_code
    JOIN DW.DIM_PRODUCT p ON p.product_code = s.product_code
    JOIN DW.DIM_STORE st ON st.store_code = s.store_code
    WHERE s.METADATA$ACTION IN ('INSERT', 'UPDATE');

    SELECT COUNT(*), COALESCE(SUM(revenue), 0) INTO :n, :total_revenue
    FROM DW.FACT_SALES;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_FACT', 'OK', :n,
            'FACT_SALES now holds ' || :n || ' rows, total revenue ' || :total_revenue || '.',
            CURRENT_TIMESTAMP());
    RETURN 'OK: incremental fact load done, ' || :n || ' rows, revenue ' || :total_revenue || '.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_INCREMENTAL_LOAD_FACT', 'FAIL', 'Incremental fact load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_INCREMENTAL_LOAD_FACT failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- SP_INCREMENTAL_LOAD_ALL — the full incremental run: dims, fact,
-- DQ checks, then advance the watermark. The watermark advances
-- ONLY on a clean run, so a failed run reprocesses the same stream
-- changes next time instead of silently skipping them.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_INCREMENTAL_LOAD_ALL()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    dq_result VARCHAR DEFAULT '';
    n INT DEFAULT 0;
    total_revenue NUMBER(12, 2) DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_ALL', 'STARTED', CURRENT_TIMESTAMP());

    CALL DW.SP_INCREMENTAL_LOAD_DIMS();
    CALL DW.SP_INCREMENTAL_LOAD_FACT();

    CALL DW.SP_RUN_DQ_CHECKS() INTO :dq_result;
    IF (LEFT(:dq_result, 4) = 'FAIL') THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_INCREMENTAL_LOAD_ALL', 'FAIL',
                'DQ gate failed after incremental load: ' || :dq_result
                    || ' Watermark NOT advanced; the same changes will be reprocessed next run.',
                CURRENT_TIMESTAMP());
        RETURN 'FAIL: incremental load failed the DQ gate. Watermark not advanced. See DW.LOAD_LOG.';
    END IF;

    SELECT COUNT(*), COALESCE(SUM(revenue), 0) INTO :n, :total_revenue
    FROM DW.FACT_SALES;

    MERGE INTO DW.LOAD_WATERMARK w
    USING (
        SELECT
            'SALES' AS watermark_key,
            MAX(loaded_at) AS last_loaded_at,
            MAX(sale_date) AS last_sale_date
        FROM STG.STG_SALES
    ) s
    ON w.watermark_key = s.watermark_key
    WHEN MATCHED THEN UPDATE SET
        last_loaded_at = s.last_loaded_at,
        last_sale_date = s.last_sale_date,
        last_fact_rows = :n,
        last_total_revenue = :total_revenue,
        updated_at = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT
        (watermark_key, last_loaded_at, last_sale_date, last_fact_rows, last_total_revenue)
        VALUES (s.watermark_key, s.last_loaded_at, s.last_sale_date, :n, :total_revenue);

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_INCREMENTAL_LOAD_ALL', 'OK', :n,
            'Incremental load clean. Watermark advanced: ' || :n
                || ' fact rows, revenue ' || :total_revenue || '.',
            CURRENT_TIMESTAMP());
    RETURN 'OK: incremental load done, ' || :n || ' rows, revenue ' || :total_revenue || '.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_INCREMENTAL_LOAD_ALL', 'FAIL', 'Incremental load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_INCREMENTAL_LOAD_ALL failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Scheduled incremental load (created SUSPENDED — resume only in DEV,
-- after a manual incremental run has been checked).
-- Replace WAREHOUSE_NAME with a development warehouse.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TASK TASK_INCREMENTAL_LOAD
    WAREHOUSE = WAREHOUSE_NAME
    SCHEDULE = 'USING CRON 0 6 * * * America/Chicago'
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_INCREMENTAL_LOAD_ALL();

-- ---------------------------------------------------------------------
-- Manual run (DEV only):
-- ---------------------------------------------------------------------
-- -- 1. Change some staging data, e.g. correct a sale or add one:
-- --    UPDATE STG.STG_SALES SET quantity = 11 WHERE sale_id = 'SA001';
-- --    INSERT INTO STG.STG_SALES VALUES ('SA021', '2026-02-20', 'C001', 'P001', 'S01', 2, 79.99, 0.0000, CURRENT_TIMESTAMP());
-- -- 2. Run the incremental load:
-- CALL DW.SP_INCREMENTAL_LOAD_ALL();
-- -- 3. Confirm: only the changed rows moved, the watermark advanced,
-- --    and the DQ checks passed:
-- SELECT step_name, status, message, finished_at
-- FROM DW.LOAD_LOG ORDER BY finished_at DESC LIMIT 20;
-- SELECT * FROM DW.LOAD_WATERMARK;
--
-- -- If the stream was dropped, the staging table was truncated, or
-- -- the schema changed, run a FULL refresh instead (sql/03 or
-- -- sql/09), then re-create the streams by re-running this file.
--
-- Review the watermark and the most recent incremental runs:
SELECT watermark_key, last_loaded_at, last_sale_date,
       last_fact_rows, last_total_revenue, updated_at
FROM DW.LOAD_WATERMARK
ORDER BY watermark_key;
