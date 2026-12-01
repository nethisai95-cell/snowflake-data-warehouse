-- Snowflake Data Warehouse — 04 Snowflake Tasks (orchestration)
-- Created SUSPENDED. Resume only in a development warehouse, and only
-- after scripts 01–03 have been run and checked manually.
-- These Tasks are illustrative: they call the load and quality-check
-- logic in order. In production, the same steps would run in a tested
-- pipeline with alerting.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA DW;

-- Task 1: load staging into the warehouse.
-- Replace WAREHOUSE_NAME with a development warehouse.
CREATE OR REPLACE TASK TASK_LOAD_SALES
    WAREHOUSE = WAREHOUSE_NAME
    SCHEDULE = 'USING CRON 0 6 * * * America/Chicago'
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    -- In a real deployment this would call a stored procedure that runs
    -- the statements in 03_load_sample_data.sql.
    -- Kept as a comment here so the Task cannot run an unreviewed load.
    SELECT 'TASK_LOAD_SALES: run 03_load_sample_data.sql in a procedure' AS note;

-- Task 2: data quality, after the load Task.
CREATE OR REPLACE TASK TASK_DQ_SALES
    WAREHOUSE = WAREHOUSE_NAME
    AFTER TASK_LOAD_SALES
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    -- Run the checks in 05_data_quality_checks.sql and log any count > 0.
    SELECT 'TASK_DQ_SALES: run 05_data_quality_checks.sql and log failures' AS note;

-- To test in development only:
-- ALTER TASK TASK_LOAD_SALES RESUME;
-- ALTER TASK TASK_DQ_SALES RESUME;
-- To stop: ALTER TASK TASK_DQ_SALES SUSPEND; ALTER TASK TASK_LOAD_SALES SUSPEND;
