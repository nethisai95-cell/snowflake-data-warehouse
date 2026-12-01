-- Deployment config — DEV
-- =========================
-- Source this file first in a deployment run (see deploy/run_deploy.sh
-- or deploy/README.md). It sets the session variables every later
-- script in the run reads, so the same scripts deploy the same way
-- in every environment — only this file changes.
--
-- Edit WAREHOUSE_NAME to your development warehouse before running.
-- No passwords, keys, or account URLs belong in this file.

SET DEPLOY_ENV = 'DEV';
SET TARGET_DATABASE = 'RETAIL_DW_DEV';
SET TARGET_WAREHOUSE = 'WAREHOUSE_NAME';
SET TASK_SCHEDULE = 'USING CRON 0 6 * * * America/Chicago';
SET TASKS_ENABLED = 'FALSE';
-- DEV: Tasks stay suspended after deployment. Resume them manually
-- only after a manual run has been checked (see docs/RUNBOOK.md).
SET EXPECTED_FACT_ROWS = 20;
SET EXPECTED_TOTAL_REVENUE = 8052.50;
