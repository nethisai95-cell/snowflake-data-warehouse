#!/usr/bin/env bash
# Deploy the Snowflake retail warehouse to one environment.
#
# Usage:
#   ./deploy/run_deploy.sh dev|test|uat|prod
#
# What it does, in order:
#   1. Sources the environment config (deploy/config/<env>.sql),
#      which sets DEPLOY_ENV, TARGET_DATABASE, TARGET_WAREHOUSE,
#      TASK_SCHEDULE, TASKS_ENABLED, and the expected results.
#   2. Runs pre-flight checks (deploy/01_preflight.sql) — fails fast
#      if the config is unedited or the warehouse/role is wrong.
#   3. Runs the warehouse scripts in order (sql/01–13), so the
#      release promotes the same way in every environment.
#   4. Runs post-deployment verification
#      (deploy/02_post_deploy_verify.sql) and logs the result to
#      DW.DEPLOY_LOG.
#
# Requirements:
#   * SnowSQL installed and a connection configured (edit
#     SNOWSQL_CONNECTION below, or pass --connection on the
#     command line). The connection must use a role that can
#     create databases, schemas, tables, procedures, and tasks.
#   * Run from the repository root.
#
# The script stops on the first failure (set -euo pipefail). A
# failed deploy is never promoted: fix the cause, then re-run the
# whole script for that environment. The load is idempotent for
# the sample data, so a re-run is safe.
# Deployment logs are written to deploy/logs/<env>-<timestamp>.log.

set -euo pipefail

ENV="${1:-}"
case "$ENV" in
    dev|test|uat|prod) ;;
    *)
        echo "Usage: $0 dev|test|uat|prod" >&2
        exit 1
        ;;
esac

# Edit this to your SnowSQL connection name, or set SNOWSQL_CONNECTION.
SNOWSQL_CONNECTION="${SNOWSQL_CONNECTION:-retail_dw}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$REPO_ROOT/deploy/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/$ENV-$(date +%Y%m%d-%H%M%S).log"

run_sql() {
    local file="$1"
    echo "--- running: $file" | tee -a "$LOG_FILE"
    snowsql -c "$SNOWSQL_CONNECTION" -f "$file" 2>&1 | tee -a "$LOG_FILE"
}

echo "Deploying to environment: $ENV (log: $LOG_FILE)" | tee "$LOG_FILE"

run_sql "$REPO_ROOT/deploy/config/$ENV.sql"
run_sql "$REPO_ROOT/deploy/01_preflight.sql"
for step in 01_create_staging 02_create_dimensions_facts 03_load_sample_data \
            05_data_quality_checks 06_kpi_queries 04_tasks \
            07_metadata_impact_analysis 08_metadata_controlled_actions \
            09_parallel_procedures 10_parallel_tasks \
            11_incremental_refresh 12_flattening \
            13_incremental_auto_recovery; do
    run_sql "$REPO_ROOT/sql/$step.sql"
done
run_sql "$REPO_ROOT/deploy/02_post_deploy_verify.sql"

echo "Deploy to $ENV finished. Check DW.DEPLOY_LOG for the PASS/FAIL summary:" | tee -a "$LOG_FILE"
echo "  snowsql -c $SNOWSQL_CONNECTION -q \"SELECT check_name, status, expected_value, actual_value FROM ${ENV^^}.DW.DEPLOY_LOG ORDER BY log_id DESC LIMIT 20;\"" | tee -a "$LOG_FILE"
echo "Promotion rule: promote only if every check shows PASS." | tee -a "$LOG_FILE"
