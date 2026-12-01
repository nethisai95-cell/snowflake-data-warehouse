# Snowflake Data Warehouse — Retail Sales Star Schema

## Research question

How can retail sales be modelled as a star schema in Snowflake so that
monthly revenue, product, store, and customer KPIs can be reported
reproducibly, with data quality checks that fail visibly when the source
data is incomplete?

## Data

All data is synthetic sample data created for this project. No real sales,
customer, or employer data is used.

- `data/sample_customers.csv` — 8 customers, with region and segment.
- `data/sample_products.csv` — 8 products, with category and list price.
- `data/sample_stores.csv` — 4 stores, with region.
- `data/sample_sales.csv` — 20 sales lines, with quantity, unit price,
  discount, and sale date. Sale dates are in January–February 2026.
- The SQL load scripts insert the same 20 rows, so the CSV files and the
  SQL inserts agree. Use either the CSV files or the SQL inserts, not both
  without first truncating the staging table.

Grain: one row in `FACT_SALES` is one product sold on one sale, in one
store, to one customer, on one date.

## Methods

1. **Staging** (`sql/01_create_staging.sql`): raw source tables in
   `STG`, with source-system columns kept as loaded and a load timestamp.
2. **Dimensions and facts** (`sql/02_create_dimensions_facts.sql`):
   `DIM_DATE`, `DIM_CUSTOMER`, `DIM_PRODUCT`, `DIM_STORE`, and
   `FACT_SALES`. Surrogate keys are generated in the load step.
   `DIM_DATE` covers 2026-01-01 to 2026-12-31.
3. **Load** (`sql/03_load_sample_data.sql`): deterministic inserts from
   staging into dimensions and facts. The load is idempotent for the
   sample: it deletes the sample date range before inserting, so a
   re-run does not duplicate the 20 fact rows.
4. **Orchestration** (`sql/04_tasks.sql`): two Snowflake Tasks —
   `TASK_LOAD_SALES` (staging to warehouse) and `TASK_DQ_SALES`
   (data quality, after the load). Both are created suspended; resume
   them only in a development database.
5. **Data quality** (`sql/05_data_quality_checks.sql`): checks for null
   keys, duplicate fact keys, negative quantity / price, unknown
   customers / products / stores, and fact rows with no date row.
   Each check returns a row count; a count above zero is a failure.
6. **KPIs** (`sql/06_kpi_queries.sql`): revenue, units, average order
   value, revenue by category, revenue by store, and revenue by month.

## Reproducibility — how to run

In Snowflake, in a development database:

```sql
-- 1. Create the database and schemas used in the scripts, or edit the
--    USE DATABASE / USE SCHEMA lines at the top of each script.
CREATE DATABASE IF NOT EXISTS RETAIL_DW_DEV;
USE DATABASE RETAIL_DW_DEV;

-- 2. Run the scripts in order:
--    sql/01_create_staging.sql
--    sql/02_create_dimensions_facts.sql
--    sql/03_load_sample_data.sql
--    sql/05_data_quality_checks.sql
--    sql/06_kpi_queries.sql
--    sql/04_tasks.sql   -- only if you want to test Tasks; leave suspended
--                        -- unless you are in a development warehouse.
```

To load from the CSV files instead of the SQL inserts, create a Snowflake
stage and use `COPY INTO STG_SALES` / `STG_CUSTOMER` / `STG_PRODUCT` /
`STG_STORE` with the matching column order in the CSV headers. The SQL
inserts are the reproducible default and do not need a stage.

## Results (on the sample data)

Running the KPI queries on the 20 sample sales lines gives:

- Fact rows: 20
- Total revenue (quantity x unit price x (1 - discount)): $8,052.50,
  computed from the 20 sample sales lines in
  `sql/06_kpi_queries.sql`, query 1. The value is computed from the
  sample data, not claimed as a real business result.
- Revenue is broken down by product category, store, and month in
  queries 3–5 of the same file, so any change to the sample data is
  visible in all three breakdowns.
- All data quality checks in `sql/05_data_quality_checks.sql` return
  zero failing rows on the sample data as supplied.

## Limitations

- Sample data is tiny (20 sales lines) and covers two months only, so
  no seasonal or trend claim can be made.
- No slowly changing dimensions are implemented; a customer or product
  change overwrites the current dimension row.
- Tasks are illustrative orchestration, not a production schedule.
  In production, staging, load, and quality checks would run in a
  tested pipeline (for example SSIS / Azure Data Factory), with
  alerting, not only a suspended Task.
- No real Snowflake warehouse size, cost, or performance claim is made.

## Future work

- Add Type 2 slowly changing dimensions for customer segment and
  product price.
- Add a second fact table for returns, and a net-revenue KPI.
- Add a staging-to-warehouse audit table recording row counts and
  check results per load.
- Add a Power BI / Tableau model on top of `FACT_SALES` — see Project 3
  for the KPI definitions that would be reused.

## Skills demonstrated

Snowflake SQL, star-schema modelling, staging, dimensions and facts,
Snowflake Tasks, data quality checks, KPI SQL.
