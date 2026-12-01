# Incremental Refresh and Flattening

How the warehouse is refreshed without reloading everything, and
how nested data becomes flat rows the star schema can use. The
SQL is in `sql/11_incremental_refresh.sql` (incremental) and
`sql/12_flattening.sql` (flattening).

## Incremental refresh

### The idea

A full load rebuilds every dimension and fact row. An incremental
load applies only what changed since the last clean load: new rows
are inserted, changed rows are re-derived, deleted rows are
removed. On a feed where 1% of rows change a day, the incremental
run does roughly 1% of the work — and, more importantly, it does
not disturb the 99% that was already correct and already checked.

### The two mechanisms

**Streams (primary).** A stream on a staging table records every
INSERT, UPDATE, and DELETE since the stream was last consumed,
with `METADATA$ACTION` (`INSERT` / `UPDATE` / `DELETE`) and
`METADATA$ISUPDATE` on each row. The incremental procedures read
the stream in a DML statement, which advances the stream's offset
— so the next run sees only newer changes. Streams are exact:
they do not depend on a timestamp column existing on the source,
and they catch deletes, which a timestamp watermark cannot.

**Watermark (fallback and audit).** `DW.LOAD_WATERMARK` records
the high-water mark of the last clean load: the latest
`loaded_at` in staging, the latest `sale_date` loaded, the fact
row count, and the total revenue. It answers "up to where is the
data current?" without re-reading the streams, and it is the
comparison point if a stream is ever unavailable.

### The run

`SP_INCREMENTAL_LOAD_ALL` runs, in order:

1. `SP_INCREMENTAL_LOAD_DIMS` — MERGEs the three dimension
   streams into the dimensions. New codes are inserted, changed
   rows are updated. Deletes in a dimension stream are logged
   but **not** applied: a dimension row is never deleted by an
   incremental run, because fact rows may still reference it.
2. `SP_INCREMENTAL_LOAD_FACT` — deletes fact rows for sale_ids
   deleted or updated in the stream, then re-inserts the
   inserted/updated sale_ids, re-derived from staging and the
   dimensions (so the revenue formula is applied exactly once).
3. `SP_RUN_DQ_CHECKS` — all 9 checks. If any fails, the run
   returns FAIL.
4. **Watermark advance — only on a clean run.** If the DQ gate
   fails, the watermark is not advanced, so the next run
   reprocesses the same stream changes instead of silently
   skipping them.

`TASK_INCREMENTAL_LOAD` schedules this daily at 06:00
America/Chicago. It is created suspended; resume only in DEV
after a manual incremental run has been checked.

### When to run a full refresh instead

| Situation | Action | Why |
|---|---|---|
| First ever load | Full refresh (`sql/03` or `sql/09`) | There is no "since last time" yet; streams start empty |
| A stream was dropped and recreated | Full refresh, then re-run `sql/11` to recreate the streams | The new stream has no offset history |
| Staging was truncated and reloaded | Full refresh | TRUNCATE is DDL, not DML — see below |
| Schema change (new/renamed column) | Full refresh | The incremental procedures were written against the old shape |
| Watermark is missing | Full refresh | There is no high-water mark to trust |
| Reconciliation fails (revenue or row counts disagree after an incremental run) | Full refresh, then investigate | The incremental state and the source disagree; rebuilding from source is the only way to know which is right |
| DQ gate fails after an incremental run | Fix the source, re-run the incremental load (watermark was not advanced) | The failed changes are reprocessed; a full refresh is not needed unless the failure was caused by one of the rows above |

### The TRUNCATE rule

Do **not** TRUNCATE a staging table that a stream watches.
TRUNCATE is DDL, not DML: it does not write the change records a
stream reads, and it can leave the stream believing there is
nothing new while the table is actually different. Load staging
with INSERT (or delete-then-insert by key, as `sql/03` does for
the fact table), never with TRUNCATE, when streams are in use. If
a table was truncated, treat it as the "staging was truncated"
row in the table above: full refresh.

### How to check an incremental run

```sql
SELECT step_name, status, message, finished_at
FROM DW.LOAD_LOG ORDER BY finished_at DESC LIMIT 20;

SELECT * FROM DW.LOAD_WATERMARK;
```

A clean run shows the incremental procedures OK, the DQ checks
OK, and the watermark advanced to the latest sale date. A run
that processed no changes is still a clean run — it logs OK with
the same row counts, which is how you tell "nothing changed"
apart from "the run did not happen".

## Flattening

### The idea

Data arrives in two shapes: flat (CSV rows, one row per sale
line) and nested (a JSON order with a customer object and an
array of line items). The warehouse only understands flat rows,
so nested data must be flattened before it can be loaded — and,
in the other direction, the star schema is flattened back into
one wide table for reporting, because analysts should not have
to write four joins for every question.

### Flattening nested data in — FLATTEN

`sql/12_flattening.sql` works through a sample nested payload
(`STG_SALES_JSON`, two orders, three line items):

```sql
SELECT
    j.order_id AS sale_id,
    j.payload:sale_date::DATE AS sale_date,
    j.payload:customer:customer_code::VARCHAR AS customer_code,
    item.value:product_code::VARCHAR AS product_code,
    item.value:quantity::NUMBER AS quantity
FROM STG.STG_SALES_JSON j,
     LATERAL FLATTEN(input => j.payload:line_items) item;
```

- `LATERAL FLATTEN(input => j.payload:line_items)` produces one
  output row per element of the `line_items` array. `item.value`
  is the element, `item.index` its position.
- Values are pulled out of `item.value` with colon syntax and
  cast to the target type (`::DATE`, `::VARCHAR`, `::NUMBER`).
  A cast failure on a bad element fails visibly instead of
  silently loading a wrong value.
- `SP_FLATTEN_JSON_TO_STAGING` runs this flatten into
  `STG_SALES`, idempotently (the sample order IDs are deleted
  first). After that step, a nested order and a flat CSV row are
  indistinguishable downstream: same staging table, same
  dimensions, same fact table, same DQ checks.

Two rules from the sample that apply generally:

1. **Flatten each array separately.** The line items and the
   promotions array are flattened in separate queries. Joining
   two FLATTENs in one query multiplies the rows (every line
   item × every promotion), which is almost never what is wanted.
2. **An empty array produces no rows.** The order with no
   promotions produces no promotion rows — that is correct, and
   it is why a flatten that returns nothing is not by itself a
   failure. Check the row count against the source instead.

On the sample payloads, flattening adds 3 sale lines (SJ001 × 2,
SJ002 × 1) worth $499.94, taking the fact total from $8,052.50
to $8,552.44. If your total after loading them is different, a
flattened row is wrong — do not promote the load.

### Flattening the star schema out — the flat reporting view

`DW.VW_FLAT_SALES_DETAIL` (`sql/12`) joins the fact table to all
four dimensions into one wide, denormalised table: one row per
sale line, with customer, product, store, and date attributes
already attached. The grain is unchanged — this is a
presentation shape, not a new grain.

Use the flat view (or `DW.FINAL_SALES_REPORT`, built by the
merge in `sql/09`) for Power BI / Tableau and ad-hoc analysis,
and use the star schema for loads, DQ checks, and anything that
needs to know where a number came from. The reconciliation rule
is the same either way: the flat view's revenue must equal the
fact total. A flat view that disagrees with the fact table is a
broken view, not a second opinion.

### How flattening fits the load

```
Nested JSON payloads ──┐
                       ├─ FLATTEN ──> STG_SALES ──> dimensions ──> FACT_SALES
Flat CSV / SQL rows ───┘                                  │
                                                          ├─ DQ checks (must be 0)
                                                          ├─ KPI summaries
                                                          └─ FINAL_SALES_REPORT / VW_FLAT_SALES_DETAIL
```

Flattening is a staging step, not a reporting step: it happens
before the dimensions and the fact table, so everything
downstream — DQ checks, the merge reconciliation, the flat
reporting view — applies to nested-source rows exactly as it
applies to CSV-source rows.
