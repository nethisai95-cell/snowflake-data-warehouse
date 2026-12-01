-- Deployment config — PROD
-- ==========================
-- Source this file first in a deployment run (see deploy/run_deploy.sh
-- or deploy/README.md). It sets the session variables every later
-- script in the run reads, so the same scripts deploy the same way
-- in every environment — only this file changes.
--
-- Edit WAREHOUSE_NAME to your production warehouse before running.
-- No passwords, keys, or account URLs belong in this file.
--
-- PROD is deployed only after DEV, TEST, and UAT have each passed
-- post-deployment verification (deploy/02_post_deploy_verify.sql).
-- Do not deploy to PROD from a config file you have not just run
-- through TEST and UAT.

SET DEPLOY_ENV = 'PROD';
SET TARGET_DATABASE = 'RETAIL_DW_PROD';
SET TARGET_WAREHOUSE = 'WAREHOUSE_NAME';
SET TASK_SCHEDULE = 'USING CRON 0 6 * * * America/Chicago';
SET TASKS_ENABLED = 'TRUE';
-- PROD: Tasks may be resumed after post-deployment verification
-- passes, in the resume order in sql/10_parallel_tasks.sql.
-- They are still created suspended; resuming is a separate,
-- deliberate step, never part of the deploy itself.
SET EXPECTED_FACT_ROWS = 20;
SET EXPECTED_TOTAL_REVENUE = 8052.50;
