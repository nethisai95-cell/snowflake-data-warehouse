-- Deployment — 02 Post-deployment verification
-- ==============================================
-- Run last in every deployment, after sql/01–13 have run in the
-- target database. It answers one question: did this release land
-- correctly in this environment, and can it be trusted?
--
-- Checks, in order:
--   1. Object validation — every expected table, view, procedure,
--      and Task exists in the right schema.
--   2. Data validation — FACT_SALES has the expected row count and
--      total revenue for the sample data.
--   3. Data quality — all 9 DQ checks return 0 failing rows.
--   4. Task state — Tasks are suspended, as deployed. (Resuming
--      is a separate step, per environment — see deploy/README.md.)
--   5. Execution logging — the result is written to DW.DEPLOY_LOG,
--      with one row per check and a PASS/FAIL summary, so a release
--      can be checked after it lands without re-running anything.
--
-- Gate rule: if any check fails, the deployment is NOT clean. Do
-- not promote to the next environment, do not resume Tasks, and
-- record the failure in DW.DEPLOY_LOG before investigating.
-- Session variables from deploy/config/<env>.sql: $DEPLOY_ENV,
-- $TARGET_DATABASE, $EXPECTED_FACT_ROWS, $EXPECTED_TOTAL_REVENUE.
-- This SQL has not been executed against a live warehouse.

USE DATABASE IDENTIFIER($TARGET_DATABASE);
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- Log table: one row per verification check, per deployment.
CREATE TABLE IF NOT EXISTS DW.DEPLOY_LOG (
    log_id         INT AUTOINCREMENT,
    deployed_at    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    deployed_by    VARCHAR(100) DEFAULT CURRENT_USER(),
    deploy_env     VARCHAR(20),
    check_name     VARCHAR(200),
    status         VARCHAR(20),
    expected_value VARCHAR(200),
    actual_value   VARCHAR(200),
    detail         VARCHAR(1000)
);

-- ---------------------------------------------------------------------
-- 1. Object validation — expected objects exist.
--    Each query returns the objects found; compare the count with
--    the expected count in the comment. Missing objects are logged
--    as FAIL rows in DW.DEPLOY_LOG by the checks below.
-- ---------------------------------------------------------------------
-- Expected: 5 staging tables in STG (the 4 from sql/01 plus
-- STG_SALES_JSON from sql/12).
SELECT 'staging_tables' AS check_name, COUNT(*) AS actual_count
FROM INFORMATION_SCHEMA.TABLES
WHERE table_schema = 'STG' AND table_type = 'BASE TABLE';

-- Expected: 5 warehouse tables (DIM_DATE, DIM_CUSTOMER, DIM_PRODUCT,
-- DIM_STORE, FACT_SALES) plus DW.LOAD_LOG, DW.OBJECT_IMPACT_LOG,
-- DW.DEPLOY_LOG, DW.LOAD_WATERMARK and DW.INCREMENTAL_RECOVERY_LOG
-- — 10 tables in DW, plus views/procedures below.
SELECT 'warehouse_tables' AS check_name, COUNT(*) AS actual_count
FROM INFORMATION_SCHEMA.TABLES
WHERE table_schema = 'DW' AND table_type = 'BASE TABLE';

-- Expected: 2 views in DW (VW_OBJECT_DEPENDENCIES, VW_FLAT_SALES_DETAIL).
SELECT 'warehouse_views' AS check_name, COUNT(*) AS actual_count
FROM INFORMATION_SCHEMA.VIEWS
WHERE table_schema = 'DW';

-- Expected procedures in DW: SP_LOG_IMPACT_ANALYSIS,
-- SP_SET_DEPENDENT_TASKS_STATE, SP_LOAD_DIM_CUSTOMER,
-- SP_LOAD_DIM_PRODUCT, SP_LOAD_DIM_STORE, SP_LOAD_FACT_SALES,
-- SP_BUILD_KPI_MONTHLY, SP_BUILD_KPI_CATEGORY, SP_MERGE_FINAL_DATA,
-- SP_RUN_DQ_CHECKS, SP_INCREMENTAL_LOAD_DIMS,
-- SP_INCREMENTAL_LOAD_FACT, SP_INCREMENTAL_LOAD_ALL,
-- SP_FLATTEN_JSON_TO_STAGING, SP_AUTO_RECOVER_INCREMENTAL_LOAD
-- — 15 procedures.
SELECT 'warehouse_procedures' AS check_name, COUNT(*) AS actual_count
FROM INFORMATION_SCHEMA.PROCEDURES
WHERE procedure_schema = 'DW';

-- Expected Tasks in DW: TASK_LOAD_SALES, TASK_DQ_SALES (sql/04),
-- TASK_PAR_ROOT, TASK_DIM_CUSTOMER, TASK_DIM_PRODUCT, TASK_DIM_STORE,
-- TASK_FACT_SALES, TASK_KPI_MONTHLY, TASK_KPI_CATEGORY,
-- TASK_MERGE_FINAL, TASK_DQ_PARALLEL (sql/10), and
-- TASK_INCREMENTAL_LOAD (sql/11) and
-- TASK_AUTO_RECOVER_INCREMENTAL_LOAD (sql/13) — 13 Tasks.
SELECT 'warehouse_tasks' AS check_name, COUNT(*) AS actual_count
FROM INFORMATION_SCHEMA.TASKS
WHERE schema_name = 'DW';

-- Log the object-validation results.
INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'staging_tables', CASE WHEN COUNT(*) = 5 THEN 'PASS' ELSE 'FAIL' END,
       '5', TO_VARCHAR(COUNT(*)), 'STG tables present after deploy.'
FROM INFORMATION_SCHEMA.TABLES
WHERE table_schema = 'STG' AND table_type = 'BASE TABLE';

INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'warehouse_procedures', CASE WHEN COUNT(*) = 15 THEN 'PASS' ELSE 'FAIL' END,
       '15', TO_VARCHAR(COUNT(*)), 'DW procedures present after deploy.'
FROM INFORMATION_SCHEMA.PROCEDURES
WHERE procedure_schema = 'DW';

INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'warehouse_tasks', CASE WHEN COUNT(*) = 13 THEN 'PASS' ELSE 'FAIL' END,
       '13', TO_VARCHAR(COUNT(*)), 'DW Tasks present after deploy.'
FROM INFORMATION_SCHEMA.TASKS
WHERE schema_name = 'DW';

-- ---------------------------------------------------------------------
-- 2. Data validation — fact row count and total revenue.
-- ---------------------------------------------------------------------
INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'fact_row_count',
       CASE WHEN COUNT(*) = $EXPECTED_FACT_ROWS THEN 'PASS' ELSE 'FAIL' END,
       TO_VARCHAR($EXPECTED_FACT_ROWS), TO_VARCHAR(COUNT(*)),
       'FACT_SALES row count after deploy.'
FROM DW.FACT_SALES;

INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'total_revenue',
       CASE WHEN ROUND(COALESCE(SUM(revenue), 0), 2) = $EXPECTED_TOTAL_REVENUE THEN 'PASS' ELSE 'FAIL' END,
       TO_VARCHAR($EXPECTED_TOTAL_REVENUE),
       TO_VARCHAR(ROUND(COALESCE(SUM(revenue), 0), 2)),
       'FACT_SALES total revenue after deploy.'
FROM DW.FACT_SALES;

-- ---------------------------------------------------------------------
-- 3. Data quality — all 9 checks must return 0.
--    (Same checks as sql/05, written as a single logged total so
--    the deploy record has one unambiguous DQ result.)
-- ---------------------------------------------------------------------
INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'dq_checks_total_failing_rows',
       CASE WHEN total_failing = 0 THEN 'PASS' ELSE 'FAIL' END,
       '0', TO_VARCHAR(total_failing),
       'Sum of failing rows across all 9 DQ checks. Any value above 0 fails the deploy.'
FROM (
    SELECT
        (SELECT COUNT(*) FROM DW.FACT_SALES
          WHERE sale_id IS NULL OR date_key IS NULL OR customer_key IS NULL
             OR product_key IS NULL OR store_key IS NULL)
        + (SELECT COUNT(*) FROM (
            SELECT sale_id, product_key FROM DW.FACT_SALES
            GROUP BY sale_id, product_key HAVING COUNT(*) > 1))
        + (SELECT COUNT(*) FROM DW.FACT_SALES WHERE quantity <= 0 OR unit_price <= 0)
        + (SELECT COUNT(*) FROM DW.FACT_SALES WHERE discount_pct < 0 OR discount_pct > 1)
        + (SELECT COUNT(*) FROM DW.FACT_SALES f
           LEFT JOIN DW.DIM_DATE d ON d.date_key = f.date_key WHERE d.date_key IS NULL)
        + (SELECT COUNT(*) FROM STG.STG_SALES s
           LEFT JOIN DW.DIM_CUSTOMER c ON c.customer_code = s.customer_code
           WHERE c.customer_code IS NULL)
        + (SELECT COUNT(*) FROM STG.STG_SALES s
           LEFT JOIN DW.DIM_PRODUCT p ON p.product_code = s.product_code
           WHERE p.product_code IS NULL)
        + (SELECT COUNT(*) FROM STG.STG_SALES s
           LEFT JOIN DW.DIM_STORE st ON st.store_code = s.store_code
           WHERE st.store_code IS NULL)
        + (SELECT COUNT(*) FROM DW.FACT_SALES
           WHERE ABS(revenue - ROUND(quantity * unit_price * (1 - discount_pct), 2)) > 0.01)
        AS total_failing
);

-- ---------------------------------------------------------------------
-- 4. Task state — every Task must be suspended as deployed.
-- ---------------------------------------------------------------------
INSERT INTO DW.DEPLOY_LOG (deploy_env, check_name, status, expected_value, actual_value, detail)
SELECT $DEPLOY_ENV, 'tasks_suspended',
       CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
       '0 started tasks', TO_VARCHAR(COUNT(*)),
       'Tasks found in started state after deploy. Tasks are created suspended; resuming is a separate step.'
FROM INFORMATION_SCHEMA.TASKS
WHERE schema_name = 'DW' AND state = 'started';

-- ---------------------------------------------------------------------
-- 5. Deployment summary — read this first after a deploy.
--    If every row shows PASS, the release is verified in this
--    environment and may be promoted to the next one (DEV -> TEST ->
--    UAT -> PROD). If any row shows FAIL, stop: do not promote, do
--    not resume Tasks, and investigate before re-running the deploy.
-- ---------------------------------------------------------------------
SELECT deploy_env, check_name, status, expected_value, actual_value, detail
FROM DW.DEPLOY_LOG
WHERE deployed_at >= (SELECT MAX(deployed_at) FROM DW.DEPLOY_LOG)
ORDER BY log_id;
