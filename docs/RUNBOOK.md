# Runbook — Snowflake Retail Data Warehouse

How to set up, run, check, and recover this warehouse. The Snowflake SQL
in `sql/` is run manually against a real Snowflake account; nothing in
this repository connects to Snowflake on its own, and CI only validates
the files and the sample CSVs.

## Prerequisites

- A Snowflake account with a user that can create databases, schemas,
  tables, and tasks (for example `SYSADMIN`, or a role with those grants).
- Snowflake SQL access: Snowsight (the web UI) or SnowSQL.
- Python 3.10+ on your machine, only to run the sample-data test
  (`tests/validate_sample_data.py`, standard library only).
- No other software is required. There are no Python dependencies and
  no third-party packages.

## Environment setup

Three separate databases, one per environment. Never run the sample
load against a database shared with real data.

| Environment | Database | Purpose |
|---|---|---|
| DEV | `RETAIL_DW_DEV` | First run, experimentation, Task testing |
| TEST | `RETAIL_DW_TEST` | A clean re-run of the full sequence before any promotion |
| UAT | `RETAIL_DW_UAT` | Acceptance copy, promoted only after TEST is clean |
| PROD | `RETAIL_DW_PROD` | The promoted copy, once DEV, TEST, and UAT are clean |

For a repeatable release, use the deployment package instead of
editing scripts by hand: `./deploy/run_deploy.sh <env>` sources
the config for that environment and runs pre-flight, all thirteen
scripts, and post-deployment verification in order. See
[Deployment](#deployment) below and `deploy/README.md`.

Setup steps, per environment (manual run):

1. Create the database:
   ```sql
   CREATE DATABASE IF NOT EXISTS RETAIL_DW_DEV;  -- TEST / UAT / PROD likewise
   ```
2. Edit the `USE DATABASE RETAIL_DW_DEV;` line at the top of each
   `sql/*.sql` file to the database for that environment. The scripts
   default to `RETAIL_DW_DEV`.
3. Edit `WAREHOUSE_NAME` in `sql/04_tasks.sql` to the warehouse you
   want the Tasks to use. The file will not run as written until you do
   — the placeholder is intentional, so a Task cannot start on a
   warehouse you did not choose.
4. Confirm roles: the role running the scripts must own (or be granted)
   `CREATE SCHEMA`, `CREATE TABLE`, and `CREATE TASK` in that database.
   Tasks additionally need `EXECUTE TASK` on the task's database and
   `USAGE` on the warehouse.
5. Sanity-check the sample data before touching Snowflake:
   ```bash
   python3 tests/validate_sample_data.py
   ```
   It must exit 0 (11 checks, all PASS).

## Execution order

Run the scripts in this order, in the target database, and check the
result of each step before moving on.

| Step | Script | What it does |
|---|---|---|
| 1 | `sql/01_create_staging.sql` | Creates schema `STG` and the four staging tables |
| 2 | `sql/02_create_dimensions_facts.sql` | Creates schema `DW`, `DIM_DATE` (2026-01-01 to 2026-12-31), `DIM_CUSTOMER`, `DIM_PRODUCT`, `DIM_STORE`, `FACT_SALES` |
| 3 | `sql/03_load_sample_data.sql` | Loads the 8 / 8 / 4 sample rows into staging, then into dimensions and facts (20 fact rows). Idempotent for the sample: it deletes the sample sale IDs before inserting, so a re-run does not duplicate rows |
| 4 | `sql/05_data_quality_checks.sql` | Data quality gates — see below |
| 5 | `sql/06_kpi_queries.sql` | KPI queries (revenue, units, average order value, by category / store / month) |
| 6 | `sql/04_tasks.sql` | Creates `TASK_LOAD_SALES` and `TASK_DQ_SALES`, suspended. Only after steps 1–5 are clean, and only in DEV unless you have tested the same sequence in TEST |
| 7 | `sql/07_metadata_impact_analysis.sql` | Creates `DW.VW_OBJECT_DEPENDENCIES` and `DW.OBJECT_IMPACT_LOG`; inventory and dependency queries |
| 8 | `sql/08_metadata_controlled_actions.sql` | Creates `SP_LOG_IMPACT_ANALYSIS` and `SP_SET_DEPENDENT_TASKS_STATE` |
| 9 | `sql/09_parallel_procedures.sql` | Creates `DW.LOAD_LOG` and the 8 parallel/merge/DQ procedures |
| 10 | `sql/10_parallel_tasks.sql` | Creates the parallel Task DAG (root, 3 dim branches, fact, 2 KPI branches, merge, DQ), all suspended |
| 11 | `sql/11_incremental_refresh.sql` | Creates the 4 staging streams, `DW.LOAD_WATERMARK`, the 3 incremental procedures, and `TASK_INCREMENTAL_LOAD` (suspended) |
| 12 | `sql/12_flattening.sql` | Creates `STG_SALES_JSON` with sample nested payloads, `SP_FLATTEN_JSON_TO_STAGING`, and `DW.VW_FLAT_SALES_DETAIL` |
| 13 | `sql/13_incremental_auto_recovery.sql` | Creates `DW.INCREMENTAL_RECOVERY_LOG`, `SP_AUTO_RECOVER_INCREMENTAL_LOAD`, and `TASK_AUTO_RECOVER_INCREMENTAL_LOAD` (daily 06:30, suspended) — see Auto-recovery below |

Loading from the CSV files instead of the SQL inserts: create a
Snowflake stage and `COPY INTO STG_SALES` / `STG_CUSTOMER` /
`STG_PRODUCT` / `STG_STORE` using the CSV header column order. The SQL
inserts are the reproducible default and need no stage. Use either the
CSV files or the SQL inserts, not both, without first truncating the
staging tables.

## Data quality gates

`sql/05_data_quality_checks.sql` runs nine checks. Each returns
`check_name` and `failing_rows`. **A count above zero is a failure.**

- `null_keys_in_fact` — null keys in `FACT_SALES`
- `duplicate_fact_keys` — duplicate `(sale_id, product_key)` pairs
- `non_positive_quantity_or_price` — quantity or unit price ≤ 0
- `discount_out_of_range` — discount outside 0–100%
- `fact_without_date` — fact rows with no `DIM_DATE` row
- `staging_unknown_customer` / `staging_unknown_product` /
  `staging_unknown_store` — staging sales referencing a code with no
  dimension row
- `revenue_mismatch` — stored revenue does not match
  `quantity × unit_price × (1 − discount_pct)`

**Gate rule: stop on any DQ failure.** Do not run the KPI queries, do
not promote the load to TEST or PROD, and do not resume any Task until
every check returns 0. On the sample data as supplied, all checks
return 0.

Expected results after a clean load:

- Fact rows: 20
- Total revenue (`quantity × unit_price × (1 − discount)`): **$8,052.50**
- All data quality checks: 0 failing rows

## Failure and recovery

| Symptom | Action |
|---|---|
| A DQ check returns a count > 0 | Stop. Do not run KPIs or promote. Inspect the failing rows with the check's `WHERE` clause, fix the source (staging row or load logic), then re-run the load. The load is idempotent for the sample, so re-running `sql/03_load_sample_data.sql` is safe — it deletes the sample sale IDs first. Re-run the DQ checks after. |
| A load fails part-way through | Check which statement failed, fix the cause, and re-run `sql/03_load_sample_data.sql` from the top. The delete-then-insert pattern means a partial load does not leave duplicate fact rows for the sample. |
| Wrong database or schema | Confirm the `USE DATABASE` line at the top of the script matches the environment you intended. If a load landed in the wrong database, drop the affected objects there and re-run in the right one. Do not copy rows between environments by hand. |
| A Task failed | Query the history before touching anything: `SELECT * FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY()) ORDER BY SCHEDULED_TIME DESC LIMIT 20;` — this shows scheduled time, state, and error. Fix the underlying cause (usually a warehouse name, a permission, or a failed load step), then resume the Task. |
| A Task keeps failing | It suspends itself after 3 failures (`SUSPEND_TASK_AFTER_NUM_FAILURES = 3`). Fix the cause, then resume it manually. Do not lower the failure limit or remove the suspension to force it through. |
| An incremental load failed | Do not resume Tasks by hand. Run `CALL DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD();` (or let `TASK_AUTO_RECOVER_INCREMENTAL_LOAD` run at 06:30) — see Auto-recovery below. If recovery returns FAIL, fix the source data first, then re-run the incremental load; resume Tasks only after the DQ checks are clean. If the stream offset is lost or staging was truncated, run a full refresh (`sql/03` or `sql/09`) instead, then re-create the streams with `sql/11`. |

**Tasks are resumed only in DEV.** The Tasks in `sql/04_tasks.sql` are
created suspended and are illustrative orchestration. In TEST and PROD
they stay suspended unless the full sequence has been run and checked
manually in that environment first.

## Metadata-driven impact analysis

Before changing any object, run the analysis in
`sql/07_metadata_impact_analysis.sql` — see
`docs/METADATA_REFERENCE.md` for what each query returns and when
to use it.

1. Run the inventory queries (§2) and save the output with the
   change request.
2. Run the downstream query (§3a) for the object you plan to
   change; run the full downstream tree (§3d) if the change is
   risky. Every object listed is in scope for testing.
3. Run the upstream query (§3b) to confirm the object's inputs
   are the ones you expect.
4. Run the dependent-Tasks query (§3c), then suspend those Tasks
   with `CALL DW.SP_SET_DEPENDENT_TASKS_STATE('<object>',
   'SUSPEND');` (`sql/08`). Make the change, re-run the DQ
   checks, and only then resume with `'RESUME'`.
5. Log the analysis first:
   `CALL DW.SP_LOG_IMPACT_ANALYSIS('<type>', '<object>');`
   Every analysis and every Task change is recorded in
   `DW.OBJECT_IMPACT_LOG`.

Remember the lag: `OBJECT_DEPENDENCIES` is the planning view;
confirm a same-day change against `INFORMATION_SCHEMA` and
`GET_DDL` as well.

## Deployment

Use `deploy/run_deploy.sh <env>` for a release
(`dev`, `test`, `uat`, or `prod`). It sources the environment
config, runs pre-flight, all thirteen SQL scripts, and post-deployment
verification, and stops on the first failure. After a deploy, read
`DW.DEPLOY_LOG` — promote to the next environment only if every
check shows PASS. Tasks are created suspended in every
environment; resuming is a separate step after verification
passes, in the order in `sql/10_parallel_tasks.sql`. Full details
in `deploy/README.md`.

## Parallel execution

The parallel load (`sql/09`, scheduled by `sql/10`) runs the
three dimension procedures in parallel, then the fact load, then
the two KPI procedures in parallel, then the merge, then the DQ
checks. Run it manually in DEV first, in this order:

```sql
CALL DW.SP_LOAD_DIM_CUSTOMER();
CALL DW.SP_LOAD_DIM_PRODUCT();
CALL DW.SP_LOAD_DIM_STORE();
-- (the three calls above are independent and may run at the same time)
CALL DW.SP_LOAD_FACT_SALES();
CALL DW.SP_BUILD_KPI_MONTHLY();
CALL DW.SP_BUILD_KPI_CATEGORY();
-- (the two KPI calls above are independent and may run together)
CALL DW.SP_MERGE_FINAL_DATA();
CALL DW.SP_RUN_DQ_CHECKS();
```

Check the run in `DW.LOAD_LOG`. If `SP_MERGE_FINAL_DATA`
returns FAIL, the three revenue totals disagreed and
`DW.FINAL_SALES_REPORT` was not replaced — investigate the
branch that differs before re-running. If a Task in the DAG
fails, check `INFORMATION_SCHEMA.TASK_HISTORY()` first (see
Failure and recovery), then `DW.LOAD_LOG` for the procedure
that failed.

## Incremental refresh and flattening

After a clean full load, use the incremental run instead of
reloading everything: `CALL DW.SP_INCREMENTAL_LOAD_ALL();`
(`sql/11`). It applies only the stream changes, runs the DQ
checks, and advances `DW.LOAD_WATERMARK` only on a clean run.
Run a full refresh instead on the first load, after a stream
is dropped, if staging was truncated, on a schema change, if
the watermark is missing, or if reconciliation fails. Never
TRUNCATE a staging table that a stream watches.

To load nested JSON orders, run `CALL
DW.SP_FLATTEN_JSON_TO_STAGING();` (`sql/12`), then the normal
load path for the new rows (`SP_LOAD_FACT_SALES` or the
incremental load) and the DQ checks. On the sample payloads
this adds 3 sale lines worth $499.94, taking the fact total to
$8,552.44. Full explanation, the decision table, and the
flattening rules are in
`docs/INCREMENTAL_AND_FLATTENING.md`.

## Auto-recovery — incremental refresh failures

`sql/13_incremental_auto_recovery.sql` recovers a failed
incremental run and, on a clean recovery only, puts the whole
schedule back to work.

**When it runs.** `TASK_AUTO_RECOVER_INCREMENTAL_LOAD` runs
daily at 06:30 America/Chicago, 30 minutes after the
incremental load. It is created suspended; resume only in DEV
after a manual recovery run has been checked. It has its own
schedule, not an `AFTER` link to `TASK_INCREMENTAL_LOAD` —
a child Task only runs when its predecessor succeeds, so a
child of a failed load would never run, exactly when recovery
is needed. Manual run: `CALL DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD();`

**What it does, step by step.**
1. Reads the last incremental run from `DW.LOAD_LOG` and the
   last good watermark from `DW.LOAD_WATERMARK`. If the last
   run was clean, it logs `NO_ACTION` and does nothing.
2. Suspends `TASK_INCREMENTAL_LOAD` so no second run starts
   mid-recovery.
3. Checks the four streams with `SYSTEM$STREAM_HAS_DATA`
   and logs whether unprocessed changes are still waiting.
4. Retries once through `SP_INCREMENTAL_LOAD_ALL` — the
   dimension MERGEs and fact delete-then-insert are
   idempotent, so already-applied changes do not duplicate.
5. Re-runs the DQ checks and confirms the watermark actually
   advanced past the last good one.
6. Only on a clean recovery: **automatically resumes ALL
   suspended Tasks in the project.** The procedure finds
   them from `INFORMATION_SCHEMA.TASKS` (schema `DW`,
   state `suspended`) and resumes them in dependency order,
   children first and roots last: DQ, merge, KPIs, fact,
   dimensions, parallel root, load/DQ Tasks, incremental
   Task, recovery Task. Each resume is logged in
   `DW.INCREMENTAL_RECOVERY_LOG`; a single Task that fails
   to resume is logged and skipped, not treated as a
   recovery failure.

**What it will NOT do.**
- Never TRUNCATE a staging table (that would destroy the
  stream offset the retry depends on).
- Never advance the watermark itself — the watermark is
  advanced only inside `SP_INCREMENTAL_LOAD_ALL`, on a
  clean run.
- Never replace `DW.FINAL_SALES_REPORT` — recovery never
  calls the merge procedure.
- Never retry in a loop. One retry, then a decision.

**If DQ still fails.** No Task is resumed. Every Task stays
suspended, the failure is logged as `FAIL` in
`DW.INCREMENTAL_RECOVERY_LOG`, and the manual fallback
applies: fix the source data, re-run the incremental load,
and resume Tasks only after the DQ checks are clean. If the
stream offset is lost or staging was truncated, run a full
refresh instead, then re-create the streams with `sql/11`.

Check a recovery in `DW.INCREMENTAL_RECOVERY_LOG`:
```sql
SELECT step_name, status, detail, logged_at
FROM DW.INCREMENTAL_RECOVERY_LOG ORDER BY logged_at DESC LIMIT 20;
```

## Logging expectations

For every load, record:

- Environment and database name, date/time, and who ran it.
- Row counts per table after the load: staging (8 / 8 / 4 / 20),
  dimensions, and `FACT_SALES` (20 rows).
- The result of every data quality check (all must be 0).
- The total revenue from KPI query 1 ($8,052.50 on the sample data) as
  a reconciliation figure.
- Any failure, what was fixed, and the re-run result.

Logging is now written by the procedures themselves:
`DW.LOAD_LOG` (load and merge runs), `DW.OBJECT_IMPACT_LOG`
(impact analyses and Task changes), and `DW.DEPLOY_LOG`
(deployment verification). Keep the ticket or run record
alongside these tables.

## Future work

- Alerting on DQ failure instead of relying on a manual stop.
- Type 2 slowly changing dimensions and a returns fact table.
