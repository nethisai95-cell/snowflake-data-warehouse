-- Snowflake Data Warehouse — 13 Incremental auto-recovery
-- ================================================================
-- Purpose: when an incremental refresh fails, recover it without
-- an operator having to rebuild anything by hand — and, once the
-- recovery run is clean, put the whole schedule back to work by
-- resuming every suspended Task in the project.
--
-- What counts as a failure
--   The last SP_INCREMENTAL_LOAD_ALL run in DW.LOAD_LOG returned
--   FAIL (a load exception, or the DQ gate failing). The watermark
--   in DW.LOAD_WATERMARK was NOT advanced by that run, so the
--   last good watermark is still the one to recover from.
--
-- What SP_AUTO_RECOVER_INCREMENTAL_LOAD does, in order
--   1. Reads the last incremental run from DW.LOAD_LOG and the
--      last good watermark from DW.LOAD_WATERMARK. If the last
--      run was clean (or there is no failed run), it logs
--      NO_ACTION and returns OK — recovery never runs a load
--      that is not needed.
--   2. Suspends TASK_INCREMENTAL_LOAD, so the scheduled load
--      cannot start a second run while recovery is in progress.
--      The suspend is done with EXECUTE IMMEDIATE, the same
--      pattern sql/08 uses for ALTER TASK.
--   3. Checks whether the streams still hold unprocessed
--      changes, with SYSTEM$STREAM_HAS_DATA on the four staging
--      streams, and logs the result. This tells the operator
--      whether the failed changes are still waiting to be
--      applied, or were already consumed and the failure is in
--      the data itself.
--   4. Retries the incremental load from the last good
--      watermark: CALL DW.SP_INCREMENTAL_LOAD_ALL(). That
--      procedure is safe to re-run — the dimension MERGEs and
--      the fact delete-then-insert are idempotent for the same
--      sale_ids, so already-applied changes do not duplicate,
--      and changes the failed run never reached are applied
--      now. If the streams were already consumed, the retry is
--      a no-op load followed by the DQ gate and the watermark
--      advance, which is exactly what a clean run would do.
--   5. Re-runs the DQ checks (SP_RUN_DQ_CHECKS) and confirms
--      the watermark actually advanced past the last good one.
--      Only if the retry is OK, the DQ checks are clean, AND
--      the watermark advanced does recovery count as clean.
--   6. On a clean recovery ONLY: automatically resumes ALL
--      suspended Tasks in the project (see "Auto-resume" below).
--   7. On a still-failing recovery: logs FAIL, keeps every Task
--      suspended, and returns FAIL. No further load is attempted.
--
-- What recovery will NOT do
--   * It never TRUNCATEs a staging table. A TRUNCATE would
--     destroy the stream offset the retry depends on — see
--     sql/11 and docs/INCREMENTAL_AND_FLATTENING.md.
--   * It never advances the watermark itself. The watermark is
--     advanced only inside SP_INCREMENTAL_LOAD_ALL, and only on
--     a clean run. This file contains no MERGE into
--     DW.LOAD_WATERMARK, by design: if recovery advanced the
--     watermark, a failed batch would be skipped silently.
--   * It never replaces DW.FINAL_SALES_REPORT. Recovery never
--     calls SP_MERGE_FINAL_DATA; the final table is only
--     rebuilt by the parallel load (sql/09) after its own
--     reconciliation passes.
--   * It never retries in a loop. One retry, then a decision:
--     clean (resume everything) or still failing (stay
--     suspended, manual fallback). A loop would keep re-running
--     a load whose source data is wrong.
--
-- Auto-resume — all suspended Tasks, in dependency order
--   After a clean recovery, the procedure finds every suspended
--   Task in this database from INFORMATION_SCHEMA.TASKS
--   (schema DW, state 'suspended') and resumes it — not just
--   TASK_INCREMENTAL_LOAD. A failed incremental load leaves
--   the whole schedule stopped (the parallel DAG, the
--   incremental Task, and the original load/DQ Tasks), and
--   resuming only the incremental Task would leave the rest
--   of the pipeline dark.
--   Resuming is done in dependency order, children first and
--   roots last — a Task cannot be resumed before its
--   predecessors are resumed:
--     TASK_DQ_PARALLEL, TASK_MERGE_FINAL, TASK_KPI_MONTHLY,
--     TASK_KPI_CATEGORY, TASK_FACT_SALES, TASK_DIM_CUSTOMER,
--     TASK_DIM_PRODUCT, TASK_DIM_STORE, TASK_PAR_ROOT,
--     TASK_DQ_SALES, TASK_LOAD_SALES, TASK_INCREMENTAL_LOAD,
--     TASK_AUTO_RECOVER_INCREMENTAL_LOAD
--   The suspended set comes from the metadata query; the
--   order comes from the DAG in sql/10 (plus sql/04 and
--   sql/11). A Task that is not suspended is simply not in
--   the set, so it is never touched. Each resume is logged
--   in DW.INCREMENTAL_RECOVERY_LOG, and a Task that fails to
--   resume is logged as a single-task FAIL without failing
--   the whole recovery — except the recovery Task itself:
--   resuming it while it is running may fail, and that is
--   logged, not treated as a recovery failure.
--   If DQ still fails, NO Task is resumed. Every Task stays
--   suspended and the failure is logged as FAIL.
--
-- Why the recovery Task has its own schedule
--   TASK_AUTO_RECOVER_INCREMENTAL_LOAD is NOT an AFTER child
--   of TASK_INCREMENTAL_LOAD. A child Task in Snowflake only
--   runs when its predecessor succeeds, so a child of a failed
--   load would never run — exactly when recovery is needed.
--   Instead it runs on its own schedule, 30 minutes after the
--   incremental load (06:30 America/Chicago), and decides
--   from DW.LOAD_LOG whether there is anything to recover.
--
-- Run after sql/11 (streams, watermark, and the incremental
-- procedures must exist) and sql/09 (SP_RUN_DQ_CHECKS must
-- exist). Replace RETAIL_DW_DEV with the target database for
-- the environment. This SQL has not been executed against a
-- live warehouse.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- Recovery log: one row per recovery step and per Task resumed.
-- Separate from DW.LOAD_LOG so a recovery can be audited without
-- mixing it into the load history it is recovering.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS DW.INCREMENTAL_RECOVERY_LOG (
    recovery_id INT AUTOINCREMENT,
    run_id      VARCHAR(50),
    step_name   VARCHAR(100),
    status      VARCHAR(20),
    detail      VARCHAR(1000),
    logged_at   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- ---------------------------------------------------------------------
-- SP_AUTO_RECOVER_INCREMENTAL_LOAD — recover a failed incremental
-- run, then resume all suspended Tasks, but only on a clean run.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    last_status VARCHAR DEFAULT '';
    last_good_loaded_at TIMESTAMP_NTZ;
    last_good_sale_date DATE;
    last_good_rows INT DEFAULT 0;
    last_good_revenue NUMBER(12, 2) DEFAULT 0;
    wm_loaded_at TIMESTAMP_NTZ;
    wm_sale_date DATE;
    sales_stream_has_data BOOLEAN DEFAULT FALSE;
    cust_stream_has_data BOOLEAN DEFAULT FALSE;
    prod_stream_has_data BOOLEAN DEFAULT FALSE;
    store_stream_has_data BOOLEAN DEFAULT FALSE;
    retry_result VARCHAR DEFAULT '';
    dq_result VARCHAR DEFAULT '';
    resumed_count INT DEFAULT 0;
    task_rec RECORD;
BEGIN
    INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
    VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'STARTED',
            'Auto-recovery check started.');

    -- 1. Last good watermark — the point recovery must get back to.
    SELECT last_loaded_at, last_sale_date, last_fact_rows, last_total_revenue
      INTO :last_good_loaded_at, :last_good_sale_date, :last_good_rows, :last_good_revenue
    FROM DW.LOAD_WATERMARK
    WHERE watermark_key = 'SALES';

    -- Last incremental run: the most recent SP_INCREMENTAL_LOAD_ALL
    -- row in DW.LOAD_LOG. A row with status OK means the last run
    -- was clean; FAIL means there is something to recover.
    SELECT status INTO :last_status
    FROM DW.LOAD_LOG
    WHERE step_name = 'SP_INCREMENTAL_LOAD_ALL'
      AND status IN ('OK', 'FAIL')
    ORDER BY finished_at DESC
    LIMIT 1;

    IF (:last_status IS NULL OR :last_status = 'OK') THEN
        INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
        VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'NO_ACTION',
                'Last incremental run was clean or has not run yet; nothing to recover.');
        RETURN 'OK: no failed incremental run to recover. Last status: '
            || COALESCE(:last_status, 'none') || '.';
    END IF;

    INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
    VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'FAIL_DETECTED',
            'Last incremental run failed. Last good watermark: sale_date '
                || COALESCE(TO_VARCHAR(:last_good_sale_date), 'unknown')
                || ', ' || COALESCE(:last_good_rows, 0)
                || ' fact rows, revenue ' || COALESCE(:last_good_revenue, 0)
                || '. Recovery starting from that watermark.');

    -- 2. Suspend the scheduled incremental load so it cannot start
    -- a second run while recovery is in progress.
    EXECUTE IMMEDIATE 'ALTER TASK DW.TASK_INCREMENTAL_LOAD SUSPEND';
    INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
    VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'TASK_SUSPENDED',
            'TASK_INCREMENTAL_LOAD suspended for recovery.');

    -- 3. Do the streams still hold unprocessed changes? Log it, so
    -- the operator knows whether the retry will apply changes or
    -- re-check data that was already applied.
    SELECT SYSTEM$STREAM_HAS_DATA('STG.STG_SALES_STREAM') INTO :sales_stream_has_data;
    SELECT SYSTEM$STREAM_HAS_DATA('STG.STG_CUSTOMER_STREAM') INTO :cust_stream_has_data;
    SELECT SYSTEM$STREAM_HAS_DATA('STG.STG_PRODUCT_STREAM') INTO :prod_stream_has_data;
    SELECT SYSTEM$STREAM_HAS_DATA('STG.STG_STORE_STREAM') INTO :store_stream_has_data;
    INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
    VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'STREAMS_CHECKED',
            'Streams with unprocessed changes: sales ' || :sales_stream_has_data
                || ', customer ' || :cust_stream_has_data
                || ', product ' || :prod_stream_has_data
                || ', store ' || :store_stream_has_data || '.');

    -- 4. One retry, from the last good watermark, through the
    -- normal incremental load. Its own DQ gate and watermark
    -- rule apply: the watermark advances only on a clean run.
    CALL DW.SP_INCREMENTAL_LOAD_ALL() INTO :retry_result;

    IF (LEFT(:retry_result, 4) = 'FAIL') THEN
        INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
        VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'FAIL',
                'Retry failed: ' || :retry_result
                    || ' Watermark NOT advanced. All Tasks stay suspended. '
                    || 'Manual fallback required — see docs/RUNBOOK.md.');
        RETURN 'FAIL: incremental retry failed. Watermark not advanced. '
            || 'All Tasks stay suspended. See DW.INCREMENTAL_RECOVERY_LOG.';
    END IF;

    -- 5. Confirm the recovery independently: DQ checks clean, and
    -- the watermark actually moved past the last good one.
    CALL DW.SP_RUN_DQ_CHECKS() INTO :dq_result;
    SELECT last_loaded_at, last_sale_date INTO :wm_loaded_at, :wm_sale_date
    FROM DW.LOAD_WATERMARK
    WHERE watermark_key = 'SALES';

    IF (LEFT(:dq_result, 4) = 'FAIL'
        OR :wm_loaded_at IS NULL
        OR (:last_good_loaded_at IS NOT NULL AND :wm_loaded_at <= :last_good_loaded_at)) THEN
        INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
        VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'FAIL',
                'Retry load returned OK but the recovery is not clean: DQ result '
                    || :dq_result || ', watermark loaded_at '
                    || COALESCE(TO_VARCHAR(:wm_loaded_at), 'null')
                    || ' vs last good '
                    || COALESCE(TO_VARCHAR(:last_good_loaded_at), 'null')
                    || '. All Tasks stay suspended. Manual fallback required.');
        RETURN 'FAIL: recovery not clean (DQ or watermark). All Tasks stay suspended. '
            || 'See DW.INCREMENTAL_RECOVERY_LOG.';
    END IF;

    -- 6. Clean recovery: resume ALL suspended Tasks in the
    -- project, in dependency order (children first, roots last).
    -- The suspended set comes from INFORMATION_SCHEMA.TASKS;
    -- the order comes from the Task DAGs in sql/04, sql/10,
    -- and sql/11. A Task that is not suspended is not in the
    -- set and is never touched. A single Task that fails to
    -- resume is logged and skipped, so one bad Task cannot
    -- block the rest of the schedule.
    FOR task_rec IN
        SELECT t.NAME AS task_name
        FROM INFORMATION_SCHEMA.TASKS t
        JOIN (
            SELECT 'TASK_DQ_PARALLEL' AS task_name, 1 AS resume_order
            UNION ALL SELECT 'TASK_MERGE_FINAL', 2
            UNION ALL SELECT 'TASK_KPI_MONTHLY', 3
            UNION ALL SELECT 'TASK_KPI_CATEGORY', 4
            UNION ALL SELECT 'TASK_FACT_SALES', 5
            UNION ALL SELECT 'TASK_DIM_CUSTOMER', 6
            UNION ALL SELECT 'TASK_DIM_PRODUCT', 7
            UNION ALL SELECT 'TASK_DIM_STORE', 8
            UNION ALL SELECT 'TASK_PAR_ROOT', 9
            UNION ALL SELECT 'TASK_DQ_SALES', 10
            UNION ALL SELECT 'TASK_LOAD_SALES', 11
            UNION ALL SELECT 'TASK_INCREMENTAL_LOAD', 12
            UNION ALL SELECT 'TASK_AUTO_RECOVER_INCREMENTAL_LOAD', 13
        ) o ON o.task_name = t.NAME
        WHERE t.SCHEMA_NAME = 'DW' AND t.STATE = 'suspended'
        ORDER BY o.resume_order
    DO
        BEGIN
            EXECUTE IMMEDIATE 'ALTER TASK DW.' || :task_rec.task_name || ' RESUME';
            resumed_count := resumed_count + 1;
            INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
            VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'TASK_RESUMED',
                    'Resumed suspended Task: ' || :task_rec.task_name || '.');
        EXCEPTION
            WHEN OTHER THEN
                INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
                VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'TASK_RESUME_FAILED',
                        'Could not resume Task: ' || :task_rec.task_name
                            || '. Other Tasks were still resumed; resume this one manually.');
        END;
    END FOR;

    INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
    VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'OK',
            'Recovery clean. Watermark advanced to sale_date '
                || COALESCE(TO_VARCHAR(:wm_sale_date), 'unknown')
                || '. Resumed ' || :resumed_count || ' suspended Task(s).');
    RETURN 'OK: incremental load recovered and watermark advanced. Resumed '
        || :resumed_count || ' suspended Task(s). See DW.INCREMENTAL_RECOVERY_LOG.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.INCREMENTAL_RECOVERY_LOG (run_id, step_name, status, detail)
        VALUES (:run_id, 'SP_AUTO_RECOVER_INCREMENTAL_LOAD', 'FAIL',
                'Recovery procedure failed with an exception. '
                    || 'Watermark NOT advanced. All Tasks stay suspended. '
                    || 'Manual fallback required — see docs/RUNBOOK.md.');
        RETURN 'FAIL: SP_AUTO_RECOVER_INCREMENTAL_LOAD failed. See DW.INCREMENTAL_RECOVERY_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Recovery Task: runs on its own schedule, 30 minutes after the
-- incremental load (06:00), so it can check DW.LOAD_LOG and
-- recover a failed run. It is NOT an AFTER child of
-- TASK_INCREMENTAL_LOAD — a child Task only runs when its
-- predecessor succeeds, so a child of a failed load would never
-- run, exactly when recovery is needed.
-- Created SUSPENDED — resume only in DEV, after a manual
-- recovery run has been checked.
-- Replace WAREHOUSE_NAME with a development warehouse.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TASK TASK_AUTO_RECOVER_INCREMENTAL_LOAD
    WAREHOUSE = WAREHOUSE_NAME
    SCHEDULE = 'USING CRON 30 6 * * * America/Chicago'
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    CALL DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD();

-- ---------------------------------------------------------------------
-- Manual run (DEV only):
-- ---------------------------------------------------------------------
-- -- 1. Check whether there is a failed incremental run to recover:
-- SELECT step_name, status, message, finished_at
-- FROM DW.LOAD_LOG WHERE step_name = 'SP_INCREMENTAL_LOAD_ALL'
-- ORDER BY finished_at DESC LIMIT 5;
-- SELECT * FROM DW.LOAD_WATERMARK;
-- -- 2. Run recovery:
-- CALL DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD();
-- -- 3. Confirm: recovery log, watermark, and Task states:
-- SELECT step_name, status, detail, logged_at
-- FROM DW.INCREMENTAL_RECOVERY_LOG ORDER BY logged_at DESC LIMIT 20;
-- SELECT * FROM DW.LOAD_WATERMARK;
-- SELECT name, state FROM INFORMATION_SCHEMA.TASKS
-- WHERE schema_name = 'DW' AND name LIKE 'TASK\_%' ORDER BY name;
--
-- -- If recovery returns FAIL, do NOT resume Tasks by hand until
-- -- the cause is fixed. Manual fallback is in docs/RUNBOOK.md:
-- -- fix the source, re-run the incremental load, and only
-- -- resume Tasks after the DQ checks are clean. If the stream
-- -- offset is lost or staging was truncated, run a FULL refresh
-- -- (sql/03 or sql/09) instead, then re-create the streams by
-- -- re-running sql/11.
--
-- Review the recovery log:
SELECT step_name, status, detail, logged_at
FROM DW.INCREMENTAL_RECOVERY_LOG
ORDER BY logged_at DESC
LIMIT 20;
