-- Deployment config — UAT
-- =========================
-- Source this file first in a deployment run (see deploy/run_deploy.sh
-- or deploy/README.md). It sets the session variables every later
-- script in the run reads, so the same scripts deploy the same way
-- in every environment — only this file changes.
--
-- Edit WAREHOUSE_NAME to your UAT warehouse before running.
-- No passwords, keys, or account URLs belong in this file.

SET DEPLOY_ENV = 'UAT';
SET TARGET_DATABASE = 'RETAIL_DW_UAT';
SET TARGET_WAREHOUSE = 'WAREHOUSE_NAME';
SET TASK_SCHEDULE = 'USING CRON 0 6 * * * America/Chicago';
SET TASKS_ENABLED = 'FALSE';
-- UAT: Tasks stay suspended after deployment. UAT is the
-- business-acceptance copy; it is promoted to PROD only after
-- UAT verification passes and is signed off.
SET EXPECTED_FACT_ROWS = 20;
SET EXPECTED_TOTAL_REVENUE = 8052.50;
