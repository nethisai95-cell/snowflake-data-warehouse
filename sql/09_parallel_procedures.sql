-- Snowflake Data Warehouse — 09 Parallel stored procedures
-- ================================================================
-- Purpose: run the warehouse load as independent branches that can
-- execute in parallel, then merge their results into final data
-- only if the branches agree with each other.
--
-- Branch design (each branch writes only its own objects, so
-- branches never block each other):
--
--   Branch A  SP_LOAD_DIM_CUSTOMER  — STG_CUSTOMER -> DIM_CUSTOMER
--   Branch B  SP_LOAD_DIM_PRODUCT   — STG_PRODUCT  -> DIM_PRODUCT
--   Branch C  SP_LOAD_DIM_STORE     — STG_STORE    -> DIM_STORE
--   (A, B, C are independent: no branch reads another branch's output)
--
--   Step D    SP_LOAD_FACT_SALES    — STG_SALES + the three dims
--                                     -> FACT_SALES (needs A, B, C)
--
--   Branch E  SP_BUILD_KPI_MONTHLY  — FACT_SALES -> DW.KPI_MONTHLY
--   Branch F  SP_BUILD_KPI_CATEGORY — FACT_SALES -> DW.KPI_CATEGORY
--   (E, F are independent: each reads FACT_SALES, writes its own table)
--
--   Step G    SP_MERGE_FINAL_DATA   — merges FACT_SALES, KPI_MONTHLY
--                                     and KPI_CATEGORY into
--                                     DW.FINAL_SALES_REPORT, but only
--                                     after reconciling them:
--                                     total revenue in FACT_SALES must
--                                     equal the sum in KPI_MONTHLY and
--                                     the sum in KPI_CATEGORY. On a
--                                     mismatch it logs FAIL and does
--                                     NOT replace the final table.
--
--   Step H    SP_RUN_DQ_CHECKS      — runs the 9 DQ checks from
--                                     sql/05 as a procedure, logs each
--                                     result, returns FAIL if any
--                                     check is above zero.
--
-- Every procedure logs its start, finish, row count, and status to
-- DW.LOAD_LOG, and returns a status string ('OK: ...' or 'FAIL: ...').
-- The Task DAG in sql/10_parallel_tasks.sql calls these procedures in
-- the order above, with A/B/C and E/F running in parallel.
--
-- All loads are idempotent for the sample: dimension loads only
-- insert codes that are not already present, and the fact load
-- deletes the sample sale IDs before inserting.
--
-- Run after sql/01–03 (tables and sample staging data must exist).
-- Replace RETAIL_DW_DEV with the target database for the environment.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- Log table: one row per procedure run, per step.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS DW.LOAD_LOG (
    log_id        INT AUTOINCREMENT,
    run_id        VARCHAR(50),
    step_name     VARCHAR(100),
    status        VARCHAR(20),
    rows_affected INT,
    message       VARCHAR(1000),
    started_at    TIMESTAMP_NTZ,
    finished_at   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- ---------------------------------------------------------------------
-- Branch A — load DIM_CUSTOMER (independent)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_LOAD_DIM_CUSTOMER()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_CUSTOMER', 'STARTED', CURRENT_TIMESTAMP());

    INSERT INTO DW.DIM_CUSTOMER (customer_key, customer_code, customer_name, region, segment)
    SELECT
        (SELECT COALESCE(MAX(customer_key), 0) FROM DW.DIM_CUSTOMER)
            + ROW_NUMBER() OVER (ORDER BY customer_code),
        customer_code, customer_name, region, segment
    FROM STG.STG_CUSTOMER
    WHERE customer_code NOT IN (SELECT customer_code FROM DW.DIM_CUSTOMER);

    SELECT COUNT(*) INTO :n FROM DW.DIM_CUSTOMER;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_CUSTOMER', 'OK', :n,
            'DIM_CUSTOMER now holds ' || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: DIM_CUSTOMER loaded, ' || :n || ' rows.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_LOAD_DIM_CUSTOMER', 'FAIL', 'Load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_LOAD_DIM_CUSTOMER failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Branch B — load DIM_PRODUCT (independent)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_LOAD_DIM_PRODUCT()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_PRODUCT', 'STARTED', CURRENT_TIMESTAMP());

    INSERT INTO DW.DIM_PRODUCT (product_key, product_code, product_name, category, list_price)
    SELECT
        (SELECT COALESCE(MAX(product_key), 0) FROM DW.DIM_PRODUCT)
            + ROW_NUMBER() OVER (ORDER BY product_code),
        product_code, product_name, category, list_price
    FROM STG.STG_PRODUCT
    WHERE product_code NOT IN (SELECT product_code FROM DW.DIM_PRODUCT);

    SELECT COUNT(*) INTO :n FROM DW.DIM_PRODUCT;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_PRODUCT', 'OK', :n,
            'DIM_PRODUCT now holds ' || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: DIM_PRODUCT loaded, ' || :n || ' rows.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_LOAD_DIM_PRODUCT', 'FAIL', 'Load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_LOAD_DIM_PRODUCT failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Branch C — load DIM_STORE (independent)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_LOAD_DIM_STORE()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_STORE', 'STARTED', CURRENT_TIMESTAMP());

    INSERT INTO DW.DIM_STORE (store_key, store_code, store_name, region)
    SELECT
        (SELECT COALESCE(MAX(store_key), 0) FROM DW.DIM_STORE)
            + ROW_NUMBER() OVER (ORDER BY store_code),
        store_code, store_name, region
    FROM STG.STG_STORE
    WHERE store_code NOT IN (SELECT store_code FROM DW.DIM_STORE);

    SELECT COUNT(*) INTO :n FROM DW.DIM_STORE;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_LOAD_DIM_STORE', 'OK', :n,
            'DIM_STORE now holds ' || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: DIM_STORE loaded, ' || :n || ' rows.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_LOAD_DIM_STORE', 'FAIL', 'Load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_LOAD_DIM_STORE failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Step D — load FACT_SALES (needs all three dimensions)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_LOAD_FACT_SALES()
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
    VALUES (:run_id, 'SP_LOAD_FACT_SALES', 'STARTED', CURRENT_TIMESTAMP());

    DELETE FROM DW.FACT_SALES
    WHERE sale_id IN (SELECT sale_id FROM STG.STG_SALES);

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
    FROM STG.STG_SALES s
    JOIN DW.DIM_CUSTOMER c ON c.customer_code = s.customer_code
    JOIN DW.DIM_PRODUCT p ON p.product_code = s.product_code
    JOIN DW.DIM_STORE st ON st.store_code = s.store_code;

    SELECT COUNT(*), COALESCE(SUM(revenue), 0) INTO :n, :total_revenue
    FROM DW.FACT_SALES;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_LOAD_FACT_SALES', 'OK', :n,
            'FACT_SALES now holds ' || :n || ' rows, total revenue ' || :total_revenue || '.',
            CURRENT_TIMESTAMP());
    RETURN 'OK: FACT_SALES loaded, ' || :n || ' rows, revenue ' || :total_revenue || '.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_LOAD_FACT_SALES', 'FAIL', 'Load failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_LOAD_FACT_SALES failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Branch E — build DW.KPI_MONTHLY (independent of Branch F)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_BUILD_KPI_MONTHLY()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_BUILD_KPI_MONTHLY', 'STARTED', CURRENT_TIMESTAMP());

    CREATE OR REPLACE TABLE DW.KPI_MONTHLY AS
    SELECT
        d.year_num,
        d.month_num,
        d.month_name,
        COUNT(DISTINCT f.sale_id) AS orders,
        SUM(f.quantity) AS units,
        ROUND(SUM(f.revenue), 2) AS revenue
    FROM DW.FACT_SALES f
    JOIN DW.DIM_DATE d ON d.date_key = f.date_key
    GROUP BY d.year_num, d.month_num, d.month_name;

    SELECT COUNT(*) INTO :n FROM DW.KPI_MONTHLY;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_BUILD_KPI_MONTHLY', 'OK', :n,
            'KPI_MONTHLY built with ' || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: KPI_MONTHLY built, ' || :n || ' rows.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_BUILD_KPI_MONTHLY', 'FAIL', 'Build failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_BUILD_KPI_MONTHLY failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Branch F — build DW.KPI_CATEGORY (independent of Branch E)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_BUILD_KPI_CATEGORY()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_BUILD_KPI_CATEGORY', 'STARTED', CURRENT_TIMESTAMP());

    CREATE OR REPLACE TABLE DW.KPI_CATEGORY AS
    SELECT
        p.category,
        COUNT(DISTINCT f.sale_id) AS orders,
        SUM(f.quantity) AS units,
        ROUND(SUM(f.revenue), 2) AS revenue
    FROM DW.FACT_SALES f
    JOIN DW.DIM_PRODUCT p ON p.product_key = f.product_key
    GROUP BY p.category;

    SELECT COUNT(*) INTO :n FROM DW.KPI_CATEGORY;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_BUILD_KPI_CATEGORY', 'OK', :n,
            'KPI_CATEGORY built with ' || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: KPI_CATEGORY built, ' || :n || ' rows.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_BUILD_KPI_CATEGORY', 'FAIL', 'Build failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_BUILD_KPI_CATEGORY failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Step G — merge the parallel results into final data.
-- Reconciliation rule: total revenue in FACT_SALES must equal the
-- sum in KPI_MONTHLY and the sum in KPI_CATEGORY. If any of the
-- three disagree, the merge logs FAIL and does NOT replace
-- DW.FINAL_SALES_REPORT, so a bad branch can never publish final
-- data. On the sample data all three agree at $8,052.50.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_MERGE_FINAL_DATA()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    fact_revenue NUMBER(12, 2) DEFAULT 0;
    monthly_revenue NUMBER(12, 2) DEFAULT 0;
    category_revenue NUMBER(12, 2) DEFAULT 0;
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_MERGE_FINAL_DATA', 'STARTED', CURRENT_TIMESTAMP());

    SELECT COALESCE(SUM(revenue), 0) INTO :fact_revenue FROM DW.FACT_SALES;
    SELECT COALESCE(SUM(revenue), 0) INTO :monthly_revenue FROM DW.KPI_MONTHLY;
    SELECT COALESCE(SUM(revenue), 0) INTO :category_revenue FROM DW.KPI_CATEGORY;

    IF (:fact_revenue <> :monthly_revenue OR :fact_revenue <> :category_revenue) THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_MERGE_FINAL_DATA', 'FAIL',
                'Reconciliation failed: FACT revenue ' || :fact_revenue
                    || ', KPI_MONTHLY revenue ' || :monthly_revenue
                    || ', KPI_CATEGORY revenue ' || :category_revenue
                    || '. FINAL_SALES_REPORT was NOT replaced.',
                CURRENT_TIMESTAMP());
        RETURN 'FAIL: reconciliation mismatch — FACT ' || :fact_revenue
            || ', MONTHLY ' || :monthly_revenue
            || ', CATEGORY ' || :category_revenue
            || '. Final table not replaced. See DW.LOAD_LOG.';
    END IF;

    CREATE OR REPLACE TABLE DW.FINAL_SALES_REPORT AS
    SELECT
        f.sale_id,
        d.full_date AS sale_date,
        c.customer_name,
        c.segment,
        p.product_name,
        p.category,
        s.store_name,
        s.region,
        f.quantity,
        f.unit_price,
        f.discount_pct,
        f.revenue
    FROM DW.FACT_SALES f
    JOIN DW.DIM_DATE d ON d.date_key = f.date_key
    JOIN DW.DIM_CUSTOMER c ON c.customer_key = f.customer_key
    JOIN DW.DIM_PRODUCT p ON p.product_key = f.product_key
    JOIN DW.DIM_STORE s ON s.store_key = f.store_key;

    SELECT COUNT(*) INTO :n FROM DW.FINAL_SALES_REPORT;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_MERGE_FINAL_DATA', 'OK', :n,
            'Reconciled at revenue ' || :fact_revenue
                || ' across FACT, MONTHLY, and CATEGORY. FINAL_SALES_REPORT holds '
                || :n || ' rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: FINAL_SALES_REPORT built, ' || :n
        || ' rows, reconciled revenue ' || :fact_revenue || '.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_MERGE_FINAL_DATA', 'FAIL', 'Merge failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_MERGE_FINAL_DATA failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Step H — run the 9 DQ checks as a procedure, and log each result.
-- Returns FAIL if any check is above zero, so the Task DAG stops
-- the run from being treated as clean.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_RUN_DQ_CHECKS()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    total_failures INT DEFAULT 0;
    c INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'STARTED', CURRENT_TIMESTAMP());

    -- 1. Null keys in the fact table
    SELECT COUNT(*) INTO :c FROM DW.FACT_SALES
    WHERE sale_id IS NULL OR date_key IS NULL OR customer_key IS NULL
       OR product_key IS NULL OR store_key IS NULL;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'null_keys_in_fact', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 2. Duplicate fact keys
    SELECT COUNT(*) INTO :c FROM (
        SELECT sale_id, product_key FROM DW.FACT_SALES
        GROUP BY sale_id, product_key HAVING COUNT(*) > 1
    );
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'duplicate_fact_keys', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 3. Negative or zero quantity / price
    SELECT COUNT(*) INTO :c FROM DW.FACT_SALES WHERE quantity <= 0 OR unit_price <= 0;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'non_positive_quantity_or_price', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 4. Discount outside 0–100%
    SELECT COUNT(*) INTO :c FROM DW.FACT_SALES WHERE discount_pct < 0 OR discount_pct > 1;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'discount_out_of_range', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 5. Fact rows with no matching date row
    SELECT COUNT(*) INTO :c FROM DW.FACT_SALES f
    LEFT JOIN DW.DIM_DATE d ON d.date_key = f.date_key WHERE d.date_key IS NULL;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'fact_without_date', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 6a–6c. Staging sales with an unknown customer / product / store
    SELECT COUNT(*) INTO :c FROM STG.STG_SALES s
    LEFT JOIN DW.DIM_CUSTOMER cu ON cu.customer_code = s.customer_code
    WHERE cu.customer_code IS NULL;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'staging_unknown_customer', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    SELECT COUNT(*) INTO :c FROM STG.STG_SALES s
    LEFT JOIN DW.DIM_PRODUCT pr ON pr.product_code = s.product_code
    WHERE pr.product_code IS NULL;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'staging_unknown_product', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    SELECT COUNT(*) INTO :c FROM STG.STG_SALES s
    LEFT JOIN DW.DIM_STORE st ON st.store_code = s.store_code
    WHERE st.store_code IS NULL;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'staging_unknown_store', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    -- 7. Revenue mismatch
    SELECT COUNT(*) INTO :c FROM DW.FACT_SALES
    WHERE ABS(revenue - ROUND(quantity * unit_price * (1 - discount_pct), 2)) > 0.01;
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'CHECK', :c, 'revenue_mismatch', CURRENT_TIMESTAMP());
    total_failures := total_failures + :c;

    IF (:total_failures > 0) THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
        VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'FAIL', :total_failures,
                'DQ gate failed: ' || :total_failures || ' failing rows in total.',
                CURRENT_TIMESTAMP());
        RETURN 'FAIL: DQ gate failed with ' || :total_failures || ' failing rows. See DW.LOAD_LOG.';
    END IF;

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'OK', 0,
            'All 9 DQ checks returned 0 failing rows.', CURRENT_TIMESTAMP());
    RETURN 'OK: all 9 DQ checks passed (0 failing rows).';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_RUN_DQ_CHECKS', 'FAIL', 'DQ run failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_RUN_DQ_CHECKS failed. See DW.LOAD_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Manual run (DEV only, in order) — the same order the Task DAG uses:
-- ---------------------------------------------------------------------
-- CALL DW.SP_LOAD_DIM_CUSTOMER();
-- CALL DW.SP_LOAD_DIM_PRODUCT();
-- CALL DW.SP_LOAD_DIM_STORE();
-- -- (the three calls above are independent and may be run at the
-- --  same time, e.g. from separate Snowsight worksheets)
-- CALL DW.SP_LOAD_FACT_SALES();
-- CALL DW.SP_BUILD_KPI_MONTHLY();
-- CALL DW.SP_BUILD_KPI_CATEGORY();
-- -- (the two KPI calls above are independent and may run together)
-- CALL DW.SP_MERGE_FINAL_DATA();
-- CALL DW.SP_RUN_DQ_CHECKS();
--
-- -- Confirm the run:
-- SELECT step_name, status, rows_affected, message, finished_at
-- FROM DW.LOAD_LOG ORDER BY finished_at DESC LIMIT 30;
