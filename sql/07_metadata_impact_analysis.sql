-- Snowflake Data Warehouse — 07 Metadata-driven impact analysis
-- ================================================================
-- Purpose: turn impact analysis into scripted, evidence-based steps.
-- Instead of guessing what a change to a table, view, or procedure
-- will break, these queries inspect Snowflake's own metadata and
-- return the answer: what exists, what depends on what, and which
-- Tasks would be affected.
--
-- Sources of truth used here:
--   * INFORMATION_SCHEMA.TABLES / COLUMNS / VIEWS / PROCEDURES / TASKS
--     — current database, always up to date, no lag.
--   * SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES
--     — account-wide dependency graph (referenced object -> depending
--       object). ACCOUNT_USAGE views lag behind real time (typically
--       45 minutes to 3 hours), so treat them as the planning view and
--       confirm a planned change against INFORMATION_SCHEMA on the day.
--   * INFORMATION_SCHEMA.TASK_HISTORY()
--     — what a Task actually did, most recently.
--
-- Run after 01–02 (objects must exist before they can be inspected).
-- Nothing in this file changes data. The only write is to the log
-- table DW.OBJECT_IMPACT_LOG, which records what was inspected, when,
-- and what it found — so an operational decision leaves evidence.
-- Replace RETAIL_DW_DEV with the target database for the environment.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- 1. Log table: every impact analysis and every controlled action
--    taken on its evidence is recorded here.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS DW.OBJECT_IMPACT_LOG (
    log_id            INT AUTOINCREMENT,
    logged_at         TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    run_by            VARCHAR(100) DEFAULT CURRENT_USER(),
    object_type       VARCHAR(50),
    object_name       VARCHAR(200),
    action            VARCHAR(100),
    finding           VARCHAR(1000),
    detail            VARCHAR(4000)
);

-- ---------------------------------------------------------------------
-- 2. Object inventory: what exists in this database, right now.
--    Run this before any change, and keep the output with the change.
-- ---------------------------------------------------------------------
-- 2a. Tables and views, with row counts where Snowflake stores them.
SELECT
    table_schema,
    table_name,
    table_type,
    row_count,
    created AS created_at,
    last_altered AS last_altered_at
FROM INFORMATION_SCHEMA.TABLES
WHERE table_schema IN ('STG', 'DW')
ORDER BY table_schema, table_name;

-- 2b. Columns of one object, for example FACT_SALES.
--     Change the table name to inspect a different object.
SELECT
    table_schema,
    table_name,
    column_name,
    ordinal_position,
    data_type,
    is_nullable
FROM INFORMATION_SCHEMA.COLUMNS
WHERE table_schema = 'DW'
  AND table_name = 'FACT_SALES'
ORDER BY ordinal_position;

-- 2c. Procedures in the warehouse schema.
SELECT
    procedure_schema,
    procedure_name,
    argument_signature,
    created AS created_at
FROM INFORMATION_SCHEMA.PROCEDURES
WHERE procedure_schema = 'DW'
ORDER BY procedure_name;

-- 2d. Tasks in the warehouse schema, and their state.
SELECT
    name AS task_name,
    state,
    schedule,
    warehouse,
    created AS created_at
FROM INFORMATION_SCHEMA.TASKS
WHERE schema_name = 'DW'
ORDER BY name;

-- ---------------------------------------------------------------------
-- 3. Dependency map, from ACCOUNT_USAGE.OBJECT_DEPENDENCIES.
--    One row per dependency edge: REFERENCED_OBJECT_NAME is used by
--    DEPENDING_OBJECT_NAME. Read it in both directions:
--      * downstream of X = everything that would break if X changed
--      * upstream of Y   = everything Y needs to be correct
--    This view is the reusable form of the map; the queries in 3a/3b
--    are the two questions you actually ask before a change.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW DW.VW_OBJECT_DEPENDENCIES AS
SELECT
    referencing_database,
    referencing_schema,
    referencing_object_name,
    referencing_object_domain,
    referenced_database,
    referenced_schema,
    referenced_object_name,
    referenced_object_domain,
    referenced_object_id
FROM SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES
WHERE referencing_database = 'RETAIL_DW_DEV'
   OR referenced_database = 'RETAIL_DW_DEV';

-- 3a. Downstream impact: what depends on a given object?
--     Example: everything that would be affected by changing FACT_SALES.
--     Change the object name to analyse a different object.
SELECT
    referencing_object_domain AS depending_type,
    referencing_schema AS depending_schema,
    referencing_object_name AS depending_object
FROM DW.VW_OBJECT_DEPENDENCIES
WHERE referenced_schema = 'DW'
  AND referenced_object_name = 'FACT_SALES'
ORDER BY depending_type, depending_object;

-- 3b. Upstream dependencies: what does a given object need?
--     Example: everything FACT_SALES itself depends on.
SELECT
    referenced_object_domain AS referenced_type,
    referenced_schema AS referenced_schema,
    referenced_object_name AS referenced_object
FROM DW.VW_OBJECT_DEPENDENCIES
WHERE referencing_schema = 'DW'
  AND referencing_object_name = 'FACT_SALES'
ORDER BY referenced_type, referenced_object;

-- 3c. Tasks that depend on a given object, directly or through a
--     procedure. These are the Tasks to suspend before a change and
--     resume after it — see sql/08_metadata_controlled_actions.sql.
--     Example object: FACT_SALES.
SELECT DISTINCT
    t.name AS task_name,
    t.state AS task_state,
    t.schedule AS task_schedule
FROM INFORMATION_SCHEMA.TASKS t
WHERE t.schema_name = 'DW'
  AND (
      t.name IN (
          SELECT referencing_object_name
          FROM DW.VW_OBJECT_DEPENDENCIES
          WHERE referenced_object_name = 'FACT_SALES'
            AND referencing_object_domain = 'TASK'
      )
      OR UPPER(t.definition) LIKE '%FACT_SALES%'
  )
ORDER BY task_name;

-- 3d. Full downstream tree: every object that depends, directly
--     or indirectly, on a given object, with the depth of each edge.
--     Use this when a change is risky and the one-level list from
--     3a is not enough — it shows the whole blast radius, level by
--     level. Example object: FACT_SALES. Change the name in the
--     anchor query to analyse a different object.
WITH RECURSIVE downstream_tree AS (
    -- Level 1: direct dependents of the object.
    SELECT
        referencing_object_domain AS depending_type,
        referencing_schema AS depending_schema,
        referencing_object_name AS depending_object,
        1 AS depth
    FROM DW.VW_OBJECT_DEPENDENCIES
    WHERE referenced_schema = 'DW'
      AND referenced_object_name = 'FACT_SALES'
    UNION ALL
    -- Deeper levels: dependents of the dependents.
    SELECT
        d.referencing_object_domain,
        d.referencing_schema,
        d.referencing_object_name,
        t.depth + 1
    FROM DW.VW_OBJECT_DEPENDENCIES d
    JOIN downstream_tree t
      ON d.referenced_schema = t.depending_schema
     AND d.referenced_object_name = t.depending_object
    WHERE t.depth < 10
)
SELECT DISTINCT depending_type, depending_schema, depending_object, depth
FROM downstream_tree
ORDER BY depth, depending_type, depending_object;

-- 3e. Inspect a procedure's definition before relying on it.
--     INFORMATION_SCHEMA.PROCEDURES lists procedures but does not
--     return their body. GET_DDL does — use it to confirm what a
--     procedure actually does before a change that affects it.
--     Example: the fact-load procedure from sql/09.
SELECT GET_DDL('PROCEDURE', 'DW.SP_LOAD_FACT_SALES()') AS procedure_ddl;

-- ---------------------------------------------------------------------
-- 4. How to use this file before a change (the evidence-based steps)
-- ---------------------------------------------------------------------
--   Step 1: Run 2a–2d and save the inventory with the change request.
--   Step 2: Run 3a for the object you plan to change. If the list is
--           empty, the change is contained; if it is not, every item
--           on the list is in scope for testing.
--   Step 3: Run 3b for the object to confirm its inputs are the ones
--           you expect — a surprise upstream dependency is a reason
--           to stop and re-check the design.
--   Step 4: Run 3c. Suspend the Tasks it returns (scripted in
--           sql/08), make the change, re-run the DQ checks
--           (sql/05), and only then resume the Tasks.
--   Step 5: Log the analysis with SP_LOG_IMPACT_ANALYSIS
--           (sql/08) so the decision is on record.
--
-- 5. Review the log: what has been analysed and decided so far.
SELECT log_id, logged_at, run_by, object_name, action, finding
FROM DW.OBJECT_IMPACT_LOG
ORDER BY logged_at DESC
LIMIT 20;
