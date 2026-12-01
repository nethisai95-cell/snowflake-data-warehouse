-- Snowflake Data Warehouse — 10 Parallel Task DAG (orchestration)
-- ================================================================
-- Purpose: schedule the parallel procedures from
-- sql/09_parallel_procedures.sql as a Snowflake Task DAG, so the
-- independent branches genuinely run in parallel and the merge
-- step only runs after every branch it needs has finished.
--
-- How Snowflake Tasks express parallelism:
--   * Only the root Task has a SCHEDULE. Child Tasks run when their
--     predecessors finish — a Task with several predecessors runs
--     only after ALL of them succeed.
--   * Tasks that share the same predecessor, and do not depend on
--     each other, run in parallel. That is how Branches A/B/C (and
--     E/F) are parallel here: they all list the same AFTER Task and
--     nothing else.
--
-- DAG (all Tasks created SUSPENDED — resume only in DEV, after a
-- manual run of sql/09 has been checked):
--
--   TASK_PAR_ROOT                (schedule: daily 06:00 America/Chicago)
--     |-- TASK_DIM_CUSTOMER      (Branch A, parallel)
--     |-- TASK_DIM_PRODUCT       (Branch B, parallel)
--     |-- TASK_DIM_STORE         (Branch C, parallel)
--     |     (all three AFTER TASK_PAR_ROOT)
--     v
--   TASK_FACT_SALES              (Step D, AFTER all three dim Tasks)
--     |-- TASK_KPI_MONTHLY       (Branch E, parallel)
--     |-- TASK_KPI_CATEGORY      (Branch F, parallel)
--     |     (both AFTER TASK_FACT_SALES)
--     v
--   TASK_MERGE_FINAL             (Step G, AFTER both KPI Tasks)
--     v
--   TASK_DQ_PARALLEL             (Step H, AFTER TASK_MERGE_FINAL)
--
-- Replace WAREHOUSE_NAME with a development warehouse. The file
-- will not run as written until you do — the placeholder is
-- intentional, so a Task cannot start on a warehouse you did not
-- choose. Replace RETAIL_DW_DEV with the target database.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA DW;

-- Root: the only Task with a schedule. It marks the run start; the
-- real work starts in its children. It calls no load procedure
-- itself, so no branch runs twice.
CREATE OR REPLACE TASK TASK_PAR_ROOT
    WAREHOUSE = WAREHOUSE_NAME
    SCHEDULE = 'USING CRON 0 6 * * * America/Chicago'
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
    VALUES (UUID_STRING(), 'TASK_PAR_ROOT', 'STARTED',
            'Parallel DAG run started by schedule.', CURRENT_TIMESTAMP());

-- Branch A — dimension: customer (parallel with B and C)
CREATE OR REPLACE TASK TASK_DIM_CUSTOMER
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_PAR_ROOT
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_LOAD_DIM_CUSTOMER();

-- Branch B — dimension: product (parallel with A and C)
CREATE OR REPLACE TASK TASK_DIM_PRODUCT
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_PAR_ROOT
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_LOAD_DIM_PRODUCT();

-- Branch C — dimension: store (parallel with A and B)
CREATE OR REPLACE TASK TASK_DIM_STORE
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_PAR_ROOT
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_LOAD_DIM_STORE();

-- Step D — fact load. AFTER all three dimension Tasks, so it runs
-- only once every dimension branch has succeeded.
CREATE OR REPLACE TASK TASK_FACT_SALES
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_DIM_CUSTOMER, TASK_DIM_PRODUCT, TASK_DIM_STORE
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_LOAD_FACT_SALES();

-- Branch E — monthly KPI summary (parallel with F)
CREATE OR REPLACE TASK TASK_KPI_MONTHLY
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_FACT_SALES
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_BUILD_KPI_MONTHLY();

-- Branch F — category KPI summary (parallel with E)
CREATE OR REPLACE TASK TASK_KPI_CATEGORY
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_FACT_SALES
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_BUILD_KPI_CATEGORY();

-- Step G — merge. AFTER both KPI Tasks, so the merge only runs once
-- both parallel summaries exist. The merge procedure itself
-- reconciles the three revenue totals before replacing the final
-- table (see sql/09).
CREATE OR REPLACE TASK TASK_MERGE_FINAL
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_KPI_MONTHLY, TASK_KPI_CATEGORY
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_MERGE_FINAL_DATA();

-- Step H — data quality. AFTER the merge, so the gate checks the
-- final data, not an intermediate state. A failure here is logged
-- in DW.LOAD_LOG and the run must be investigated before the next
-- scheduled run.
CREATE OR REPLACE TASK TASK_DQ_PARALLEL
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_MERGE_FINAL
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_RUN_DQ_CHECKS();

-- ---------------------------------------------------------------------
-- Resume order (DEV only, after a manual run has been checked):
-- resume children first, root last — a Task cannot be resumed
-- before its predecessors are resumed.
-- ---------------------------------------------------------------------
-- ALTER TASK TASK_DQ_PARALLEL RESUME;
-- ALTER TASK TASK_MERGE_FINAL RESUME;
-- ALTER TASK TASK_KPI_MONTHLY RESUME;
-- ALTER TASK TASK_KPI_CATEGORY RESUME;
-- ALTER TASK TASK_FACT_SALES RESUME;
-- ALTER TASK TASK_DIM_CUSTOMER RESUME;
-- ALTER TASK TASK_DIM_PRODUCT RESUME;
-- ALTER TASK TASK_DIM_STORE RESUME;
-- ALTER TASK TASK_PAR_ROOT RESUME;
--
-- Suspend in the reverse order (root first, then children).
--
-- ---------------------------------------------------------------------
-- Monitor a run (no Snowflake account needed to read this):
-- ---------------------------------------------------------------------
-- -- Task run history, most recent first:
-- SELECT name, scheduled_time, state, error_code, error_message
-- FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY())
-- ORDER BY scheduled_time DESC LIMIT 20;
--
-- -- What each procedure logged:
-- SELECT step_name, status, rows_affected, message, finished_at
-- FROM DW.LOAD_LOG ORDER BY finished_at DESC LIMIT 30;
--
-- -- Which Tasks are suspended vs resumed:
-- SELECT name, state FROM INFORMATION_SCHEMA.TASKS
-- WHERE schema_name = 'DW' AND name LIKE 'TASK\_%'
-- ORDER BY name;
