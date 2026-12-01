# Deployment — Snowflake Retail Data Warehouse

How a release of this warehouse is promoted from DEV to PROD, the
same way every time, with a check after it lands.

## Idea

One set of SQL scripts, four parameter files. Nothing in `sql/` is
edited per environment: the environment is chosen by sourcing one
config file, and every later script reads the variables it sets.
That is what makes a release promote the same way in every
environment — the code is identical, only the parameters change.

## Promotion path

```
DEV -> TEST -> UAT -> PROD
```

| Environment | Database | Tasks after deploy | Promote when |
|---|---|---|---|
| DEV | `RETAIL_DW_DEV` | Suspended | Manual run checked, DQ checks 0 |
| TEST | `RETAIL_DW_TEST` | Suspended | Full clean re-run, post-deploy verification PASS |
| UAT | `RETAIL_DW_UAT` | Suspended | Verification PASS and acceptance sign-off |
| PROD | `RETAIL_DW_PROD` | Suspended, then resumed deliberately | DEV, TEST, and UAT have each passed |

Never skip an environment. Never deploy to PROD from a config file
that has not just passed through TEST and UAT.

## Files

| File | Purpose |
|---|---|
| `config/dev.sql` | Parameters for DEV |
| `config/test.sql` | Parameters for TEST |
| `config/uat.sql` | Parameters for UAT |
| `config/prod.sql` | Parameters for PROD |
| `01_preflight.sql` | Pre-flight checks: config set, warehouse exists, role grants |
| `02_post_deploy_verify.sql` | Post-deployment verification and logging to `DW.DEPLOY_LOG` |
| `run_deploy.sh` | Runner: config, pre-flight, `sql/01`–`sql/10`, verification |

Each config file sets: `DEPLOY_ENV`, `TARGET_DATABASE`,
`TARGET_WAREHOUSE`, `TASK_SCHEDULE`, `TASKS_ENABLED`, and the
expected results (`EXPECTED_FACT_ROWS = 20`,
`EXPECTED_TOTAL_REVENUE = 8052.50` for the sample data).
Edit `TARGET_WAREHOUSE` in the config before running — the
placeholder `WAREHOUSE_NAME` is rejected by pre-flight on purpose.

## How to deploy

```bash
# From the repository root. Requires SnowSQL and a configured
# connection (see run_deploy.sh for SNOWSQL_CONNECTION).
./deploy/run_deploy.sh dev
./deploy/run_deploy.sh test
./deploy/run_deploy.sh uat
./deploy/run_deploy.sh prod
```

Without SnowSQL, run the same files in order in Snowsight:
`config/<env>.sql`, `01_preflight.sql`, then `sql/01`–`sql/10`
in the order listed in `run_deploy.sh`, then
`02_post_deploy_verify.sql`.

## Post-deployment verification

`02_post_deploy_verify.sql` checks, in the deployed database:

1. **Object validation** — 4 staging tables, 10 procedures,
   11 Tasks, and the expected views are present.
2. **Data validation** — `FACT_SALES` has 20 rows and total
   revenue $8,052.50 on the sample data.
3. **Data quality** — all 9 DQ checks return 0 failing rows.
4. **Task state** — every Task is suspended, as deployed.
5. **Execution logging** — every check is written to
   `DW.DEPLOY_LOG` with expected vs. actual values.

Read the summary first:

```sql
SELECT check_name, status, expected_value, actual_value
FROM DW.DEPLOY_LOG
ORDER BY log_id DESC LIMIT 20;
```

**Gate rule: promote only if every check shows PASS.** If any
check shows FAIL, stop — do not promote, do not resume Tasks.
Fix the cause and re-run the whole deploy for that environment.
The load is idempotent for the sample data, so a re-run is safe.

## Rollback

There is no automatic rollback. The safe recovery is:

1. Keep the previous release's scripts (this repository's history).
2. Re-run the previous release's deploy for the affected
   environment — the load deletes the sample sale IDs before
   inserting, so it does not duplicate rows.
3. Re-run post-deployment verification and confirm PASS.
4. If Tasks were resumed, suspend them first
   (`sql/10_parallel_tasks.sql` lists the suspend order) and
   only resume after verification passes.

## What deployment does not do

- It does not create Snowflake accounts, users, or roles, and it
  does not store any credential. The role running the deploy must
  already have `CREATE SCHEMA`, `CREATE TABLE`, `CREATE
  PROCEDURE`, `CREATE TASK`, and `USAGE` on the warehouse.
- It does not resume Tasks. Tasks are created suspended in every
  environment; resuming is a separate, deliberate step after
  verification passes, in the order in `sql/10_parallel_tasks.sql`.
- It has not been executed against a live warehouse. The scripts
  are written for Snowflake and validated statically in CI.
