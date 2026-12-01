-- Deployment — 01 Pre-flight checks
-- ==================================
-- Run first in every deployment, after sourcing the environment
-- config (deploy/config/<env>.sql). Pre-flight fails fast: if any
-- check here fails, stop the deployment and fix the cause — do not
-- run the DDL, do not load data, do not promote.
--
-- What it checks:
--   1. The config was sourced: TARGET_DATABASE and TARGET_WAREHOUSE
--      are set, and the warehouse is not still the placeholder.
--   2. The target database exists (created if missing).
--   3. The warehouse exists and the current role can use it.
--   4. The current role can create schemas, tables, procedures,
--      and tasks in the target database.
-- Session variables set by the config file: $DEPLOY_ENV,
-- $TARGET_DATABASE, $TARGET_WAREHOUSE.
-- This SQL has not been executed against a live warehouse.

-- 1. Config check — fail visibly if a variable is missing or still
--    a placeholder. Snowflake raises an error on an unset variable
--    reference, which stops the script; the explicit checks below
--    make the reason readable in the log.
SELECT
    $DEPLOY_ENV AS deploy_env,
    $TARGET_DATABASE AS target_database,
    $TARGET_WAREHOUSE AS target_warehouse;

-- Reject the placeholder warehouse name before anything runs.
-- (Snowflake has no ASSERT in plain SQL, so this query is the
-- gate: it returns a row only when the config is still unedited,
-- and the deploy runner must stop if it returns anything.)
SELECT 'PREFLIGHT FAIL: TARGET_WAREHOUSE is still WAREHOUSE_NAME. Edit deploy/config/<env>.sql first.' AS preflight_error
WHERE $TARGET_WAREHOUSE = 'WAREHOUSE_NAME';

-- 2. Target database — create if missing, then use it.
CREATE DATABASE IF NOT EXISTS IDENTIFIER($TARGET_DATABASE);
USE DATABASE IDENTIFIER($TARGET_DATABASE);

-- 3. Warehouse exists and is usable by the current role.
SHOW WAREHOUSES LIKE $TARGET_WAREHOUSE;

-- 4. Grants the deploy role needs in the target database.
--    Review the output before proceeding: the role must hold
--    CREATE SCHEMA, CREATE TABLE, CREATE PROCEDURE, CREATE TASK,
--    and USAGE on the warehouse. If a grant is missing, stop and
--    have it granted — do not work around it by deploying as a
--    different role mid-run.
SHOW GRANTS TO ROLE CURRENT_ROLE();
