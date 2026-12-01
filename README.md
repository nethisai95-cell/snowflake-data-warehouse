# Snowflake Data Warehouse — Retail Sales Star Schema

A retail sales warehouse in Snowflake: source data staged, modelled as a
star schema, loaded with an idempotent load, gated by data quality checks,
and reported through KPI queries. Built on synthetic sample data, with a
runbook, tests, and CI so the whole thing can be re-run and verified.

## Problem

Retail sales data arrives as flat files — customers, products, stores,
and individual sales lines — and reporting on it directly means every
analyst re-derives revenue, re-joins the same tables, and re-invents the
same checks. The warehouse fixes that by giving sales one grain, one
definition of revenue, and one set of quality gates that every report
shares.

## Research question

How can retail sales be modelled as a star schema in Snowflake so that
monthly revenue, product, store, and customer KPIs can be reported
reproducibly, with data quality checks that fail visibly when the source
data is incomplete?

## Real-world use case

The pattern here is the one a retailer uses every morning: overnight
sales land in staging, the load builds dimensions and the fact table,
quality checks run before anyone sees the numbers, and only then do the
dashboards refresh. The same shape scales from this 20-row sample to a
real feed — the grain, the revenue definition, and the gate-before-report
rule do not change. Tasks in `sql/04_tasks.sql` sketch that nightly
orchestration; in a real deployment they would be a tested pipeline with
alerting, not only a suspended Task.

## Architecture

```mermaid
flowchart LR
    CSV["Source CSVs<br/>customers · products<br/>stores · sales"]
    STG["STG schema<br/>staging tables<br/>as-loaded values"]
    DW["DW schema<br/>DIM_DATE · DIM_CUSTOMER<br/>DIM_PRODUCT · DIM_STORE<br/>FACT_SALES"]
    DQ["Data quality gates<br/>9 checks — any failure<br/>stops the pipeline"]
    KPI["KPI queries<br/>revenue · units · AOV<br/>by category / store / month"]

    CSV --> STG --> DW --> DQ --> KPI
    TASK["Snowflake Tasks<br/>TASK_LOAD_SALES → TASK_DQ_SALES<br/>created suspended"] -. orchestrates .-> STG
    TASK -. orchestrates .-> DQ
    META["Metadata<br/>INFORMATION_SCHEMA +<br/>OBJECT_DEPENDENCIES"] -. maps .-> DW
    PAR["Parallel DAG<br/>dim branches → fact →<br/>KPI branches → merge"] -. loads .-> DW
    DEP["Deploy<br/>DEV → TEST → UAT → PROD<br/>config + verify"] -. promotes .-> DW
```

- **Staging** (`STG`): source values kept as loaded, no business rules.
- **Warehouse** (`DW`): a star schema. Grain of `FACT_SALES` is one
  product sold on one sale, in one store, to one customer, on one date.
  `DIM_DATE` covers 2026-01-01 to 2026-12-31. Surrogate keys are
  generated in the load step.
- **Quality gates**: nine checks in `sql/05_data_quality_checks.sql`.
  Each returns a count of failing rows; any count above zero stops the
  pipeline — no KPIs, no promotion.
- **KPIs**: revenue, units, average order value, and revenue by
  category, store, and month.
- **Orchestration**: two Snowflake Tasks, created suspended, with the
  DQ task running after the load task — plus a parallel Task DAG in
  `sql/10_parallel_tasks.sql` (see below).
- **Metadata-driven automation**: `sql/07` inspects
  `INFORMATION_SCHEMA` and the `OBJECT_DEPENDENCIES` metadata to map
  what depends on what before a change; `sql/08` turns that evidence
  into scripted actions (log the analysis, suspend/resume the
  dependent Tasks), with every action recorded in
  `DW.OBJECT_IMPACT_LOG`.
- **Environment-aware deployment**: `deploy/` promotes the same
  scripts through DEV, TEST, UAT, and PROD with parameterized
  config files, pre-flight checks, execution logging, and
  post-deployment verification in `DW.DEPLOY_LOG`.
- **Parallel execution**: `sql/09` splits the load into independent
  stored procedures that run in parallel and merge their results
  into `DW.FINAL_SALES_REPORT` only after reconciling them.

## Tech stack

- **Snowflake SQL** — DDL, DML, and Snowflake Tasks
- **Python 3 (standard library only)** — sample-data test harness in
  `tests/`; no third-party dependencies
- **GitHub Actions** — CI that lints the SQL, scans for secrets, and
  validates the sample data
- **CSV** — synthetic sample data (8 customers, 8 products, 4 stores,
  20 sales lines)

## How to run end to end

Full instructions, including failure and recovery, are in
[`docs/RUNBOOK.md`](docs/RUNBOOK.md). Summary:

**1. Validate the sample data first** (no Snowflake account needed):

```bash
python3 tests/validate_sample_data.py
# 11 checks — row counts, grain, referential integrity, ranges, revenue
```

**2. In Snowflake, in a development database:**

```sql
CREATE DATABASE IF NOT EXISTS RETAIL_DW_DEV;
USE DATABASE RETAIL_DW_DEV;

-- Run the scripts in order:
--   sql/01_create_staging.sql
--   sql/02_create_dimensions_facts.sql
--   sql/03_load_sample_data.sql
--   sql/05_data_quality_checks.sql   -- all checks must return 0
--   sql/06_kpi_queries.sql
--   sql/04_tasks.sql   -- only if testing Tasks; leave suspended
--                        -- unless you are in a development warehouse
--   sql/07_metadata_impact_analysis.sql
--   sql/08_metadata_controlled_actions.sql
--   sql/09_parallel_procedures.sql
--   sql/10_parallel_tasks.sql  -- parallel DAG; leave suspended
--                               -- unless you are in a development warehouse
--   sql/11_incremental_refresh.sql  -- streams + watermark; Task suspended
--   sql/12_flattening.sql           -- FLATTEN JSON in, flat view out
--   sql/13_incremental_auto_recovery.sql  -- auto-recovery + auto-resume;
--                                          Task suspended
```

For a repeatable release instead of a manual run, use the
deployment package (`deploy/`): `./deploy/run_deploy.sh dev`
runs the config, pre-flight checks, all thirteen scripts, and
post-deployment verification in order. See
[Deployment](#environment-aware-deployment) below.

Edit the `USE DATABASE RETAIL_DW_DEV;` line at the top of each script
for other environments, and replace the `WAREHOUSE_NAME` placeholder in
`sql/04_tasks.sql` with your warehouse — the file will not run as
written until you do.

To load from the CSV files instead of the SQL inserts, create a
Snowflake stage and `COPY INTO STG_SALES` / `STG_CUSTOMER` /
`STG_PRODUCT` / `STG_STORE` with the matching CSV header column order.
Use either the CSV files or the SQL inserts, not both, without first
truncating the staging tables.

> **Note:** the Snowflake SQL has not been executed against a live
> warehouse. It is written for Snowflake and validated statically in
> CI; running it requires a real Snowflake account.

## Environments

| Environment | Database | Purpose |
|---|---|---|
| DEV | `RETAIL_DW_DEV` | First run, experimentation, Task testing |
| TEST | `RETAIL_DW_TEST` | Clean re-run of the full sequence before promotion |
| UAT | `RETAIL_DW_UAT` | Acceptance copy, promoted only after TEST is clean |
| PROD | `RETAIL_DW_PROD` | Promoted copy, once DEV, TEST, and UAT are clean |

Four separate databases — never run the sample load against a database
shared with real data. Tasks are resumed only in DEV, and in PROD
only after post-deployment verification passes.

## Metadata-driven automation

Before changing any object, inspect Snowflake's own metadata
instead of guessing what the change will break.

- **`sql/07_metadata_impact_analysis.sql`** — object inventory
  from `INFORMATION_SCHEMA` (tables, columns, procedures,
  Tasks), and a dependency map built on
  `SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES` as the view
  `DW.VW_OBJECT_DEPENDENCIES`. It answers: what depends on X
  (downstream), what X needs (upstream), which Tasks depend on
  X, and the full downstream tree via a recursive query, level
  by level. `GET_DDL` is used to read a procedure's actual body.
  Every analysis is recorded in `DW.OBJECT_IMPACT_LOG`.
- **`sql/08_metadata_controlled_actions.sql`** — two stored
  procedures that act on that evidence:
  `SP_LOG_IMPACT_ANALYSIS` logs how many downstream dependents
  and dependent Tasks an object has, and
  `SP_SET_DEPENDENT_TASKS_STATE` suspends or resumes every Task
  that depends on the object (only `SUSPEND` and `RESUME` are
  accepted). Task names come from the metadata queries, never
  from a hand-typed list, and every change is logged.
- **`docs/METADATA_REFERENCE.md`** — what each
  `INFORMATION_SCHEMA` view and the `OBJECT_DEPENDENCIES` view
  returns, when to use it, and a worked example for changing
  `FACT_SALES`. Note the one limit to remember:
  `ACCOUNT_USAGE` lags real time, so the dependency map is the
  planning view and `INFORMATION_SCHEMA` is the same-day
  confirmation.

Workflow: analyse (07) → log it (08) → suspend dependent Tasks
(08) → make the change → re-run the DQ checks → resume Tasks (08).

## Environment-aware deployment

`deploy/` promotes the same scripts through DEV, TEST, UAT, and
PROD. One config file per environment
(`deploy/config/<env>.sql`) sets the database, warehouse,
schedule, and expected results; the scripts themselves are never
edited per environment. `deploy/01_preflight.sql` fails fast if
the config is unedited or the role lacks grants;
`deploy/02_post_deploy_verify.sql` checks object counts, fact
row count (20), total revenue ($8,052.50), all 9 DQ checks, and
Task states, and logs every check to `DW.DEPLOY_LOG`.
`deploy/run_deploy.sh <env>` runs the whole sequence. Full
details, the promotion rule (promote only on all PASS), and
rollback are in [`deploy/README.md`](deploy/README.md).

## Parallel execution

`sql/09_parallel_procedures.sql` splits the load into
independent stored procedures — three dimension branches, a fact
load, two KPI branches — each logging to `DW.LOAD_LOG`.
`sql/10_parallel_tasks.sql` schedules them as a Task DAG: the
dimension branches run in parallel after the root Task, the fact
load waits for all three, the KPI branches run in parallel after
the fact load, and the merge runs after both. The merge,
`SP_MERGE_FINAL_DATA`, builds `DW.FINAL_SALES_REPORT` only after
reconciling total revenue across `FACT_SALES`, `KPI_MONTHLY`,
and `KPI_CATEGORY` (all $8,052.50 on the sample data); on a
mismatch it logs FAIL and does not replace the final table.
`SP_RUN_DQ_CHECKS` runs all 9 DQ checks as the last step.
All Tasks are created suspended; resume only in DEV after a
manual run has been checked.

## Incremental refresh

`sql/11_incremental_refresh.sql` refreshes only what changed,
using Snowflake Streams on the four staging tables plus a
watermark table, `DW.LOAD_WATERMARK`. `SP_INCREMENTAL_LOAD_ALL`
MERGEs dimension changes, re-derives changed fact rows from the
sales stream (inserts, updates, and deletes), runs the DQ
checks, and advances the watermark only on a clean run — so a
failed run reprocesses the same changes next time instead of
skipping them. `TASK_INCREMENTAL_LOAD` schedules it daily,
created suspended. Full refresh (`sql/03` or `sql/09`) is still
the right call on the first load, after a stream is dropped, if
staging was truncated, on a schema change, or if reconciliation
fails. Full rules, including the "do not TRUNCATE a streamed
table" rule, are in
[`docs/INCREMENTAL_AND_FLATTENING.md`](docs/INCREMENTAL_AND_FLATTENING.md).

## Incremental auto-recovery

`sql/13_incremental_auto_recovery.sql` recovers a failed
incremental run: it suspends `TASK_INCREMENTAL_LOAD`, checks
the streams with `SYSTEM$STREAM_HAS_DATA`, retries once
through `SP_INCREMENTAL_LOAD_ALL`, re-runs the DQ checks,
and confirms the watermark advanced. **Only on a clean
recovery does it automatically resume ALL suspended Tasks in
the project** — found from `INFORMATION_SCHEMA.TASKS`
(schema `DW`, state `suspended`) and resumed in dependency
order, children first and roots last. If DQ still fails, no
Task is resumed and every Task stays suspended. It never
TRUNCATEs a staged table, never advances the watermark
itself, and never replaces `DW.FINAL_SALES_REPORT`.
`TASK_AUTO_RECOVER_INCREMENTAL_LOAD` runs daily at 06:30 on
its own schedule (not `AFTER` the load Task, which would
never run after a failure), created suspended. Full rules
are in [`docs/RUNBOOK.md`](docs/RUNBOOK.md) and
[`docs/INCREMENTAL_AND_FLATTENING.md`](docs/INCREMENTAL_AND_FLATTENING.md).

## Flattening data

`sql/12_flattening.sql` flattens in both directions. In:
`LATERAL FLATTEN` explodes nested JSON order payloads
(`STG_SALES_JSON`) into one row per line item and
`SP_FLATTEN_JSON_TO_STAGING` loads them into the same
`STG_SALES` the CSV feed uses, so nested and flat sources share
the load, the DQ checks, and the fact table. Out:
`DW.VW_FLAT_SALES_DETAIL` joins the fact table to all four
dimensions into one wide table for Power BI / Tableau and
ad-hoc analysis, with the same grain and the same revenue
definition. On the sample payloads, flattening adds 3 sale
lines worth $499.94, taking the fact total from $8,052.50 to
$8,552.44.

## Results from sample data

The KPI queries on the 20 sample sales lines (January–February 2026)
give:

- **Fact rows: 20**
- **Total revenue: $8,052.50** — `quantity × unit_price × (1 − discount)`,
  computed by query 1 of `sql/06_kpi_queries.sql`. The value is computed
  from the sample data, not claimed as a real business result.
- Revenue is broken down by product category, store, and month in
  queries 3–5 of the same file, so any change to the sample data is
  visible in all three breakdowns.
- **All data quality checks return zero failing rows** on the sample
  data as supplied, and the local test harness passes all 11 checks.

## Data quality gates

`sql/05_data_quality_checks.sql` runs nine checks; each returns
`check_name` and `failing_rows`, and a count above zero is a failure:

| Check | What it catches |
|---|---|
| `null_keys_in_fact` | Null keys in `FACT_SALES` |
| `duplicate_fact_keys` | Duplicate `(sale_id, product_key)` pairs |
| `non_positive_quantity_or_price` | Quantity or unit price ≤ 0 |
| `discount_out_of_range` | Discount outside 0–100% |
| `fact_without_date` | Fact rows with no `DIM_DATE` row |
| `staging_unknown_customer` / `staging_unknown_product` / `staging_unknown_store` | Staging sales referencing an unknown code |
| `revenue_mismatch` | Stored revenue ≠ `quantity × unit_price × (1 − discount_pct)` |

**Gate rule: stop on any failure.** Do not run the KPI queries, do not
promote the load, and do not resume any Task until every check returns
0. The load is idempotent for the sample — it deletes the sample sale
IDs before inserting — so a fixed load can simply be re-run.

## Project structure

```
├── LICENSE
├── CONTRIBUTING.md
├── README.md
├── .github/workflows/ci.yml   # SQL lint, secret scan, CSV validation
├── .gitignore
├── data/
│   ├── sample_customers.csv  # 8
│   ├── sample_products.csv   # 8
│   ├── sample_stores.csv     # 4
│   └── sample_sales.csv      # 20 lines
├── deploy/
│   ├── README.md             # promotion path, gates, rollback
│   ├── run_deploy.sh         # ./deploy/run_deploy.sh dev|test|uat|prod
│   ├── 01_preflight.sql
│   ├── 02_post_deploy_verify.sql
│   └── config/
│       ├── dev.sql           # RETAIL_DW_DEV
│       ├── test.sql          # RETAIL_DW_TEST
│       ├── uat.sql           # RETAIL_DW_UAT
│       └── prod.sql          # RETAIL_DW_PROD
├── docs/
│   ├── RUNBOOK.md            # setup, environments, execution, recovery
│   ├── METADATA_REFERENCE.md # INFORMATION_SCHEMA / OBJECT_DEPENDENCIES
│   └── INCREMENTAL_AND_FLATTENING.md  # streams, watermark, FLATTEN
├── sql/
│   ├── 01_create_staging.sql
│   ├── 02_create_dimensions_facts.sql
│   ├── 03_load_sample_data.sql
│   ├── 04_tasks.sql
│   ├── 05_data_quality_checks.sql
│   ├── 06_kpi_queries.sql
│   ├── 07_metadata_impact_analysis.sql
│   ├── 08_metadata_controlled_actions.sql
│   ├── 09_parallel_procedures.sql
│   ├── 10_parallel_tasks.sql
│   ├── 11_incremental_refresh.sql
│   └── 12_flattening.sql
│   └── 13_incremental_auto_recovery.sql
└── tests/
    ├── validate_sample_data.py   # stdlib-only; python3 tests/validate_sample_data.py
    └── validate_new_modules.py   # metadata, deploy, and parallel checks
```

## Limitations

- Sample data is tiny (20 sales lines) and covers two months only, so
  no seasonal or trend claim can be made.
- No slowly changing dimensions are implemented; a customer or product
  change overwrites the current dimension row.
- Tasks are illustrative orchestration, not a production schedule. In
  production, staging, load, and quality checks would run in a tested
  pipeline (for example SSIS / Azure Data Factory), with alerting, not
  only a suspended Task.
- No real Snowflake warehouse size, cost, or performance claim is made.
- This project was not deployed to a production warehouse.

## Future work

- Add Type 2 slowly changing dimensions for customer segment and
  product price.
- Add a second fact table for returns, and a net-revenue KPI.
- Add alerting on data quality failure instead of relying on a manual stop.
  (Load and deployment logging already exist: `DW.LOAD_LOG`,
  `DW.OBJECT_IMPACT_LOG`, and `DW.DEPLOY_LOG`.)
- Add a Power BI / Tableau model on top of `FACT_SALES` — see Project 3
  for the KPI definitions that would be reused.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). In short: propose changes on a
feature branch, keep the sample data and the SQL inserts in agreement,
run `python3 tests/validate_sample_data.py`, and never commit real data
or secrets.

## Skills demonstrated

Snowflake SQL, star-schema modelling, staging, dimensions and facts,
Snowflake Tasks, data quality checks, KPI SQL, CI for SQL projects.
