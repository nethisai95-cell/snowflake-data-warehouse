# Metadata Reference — INFORMATION_SCHEMA and OBJECT_DEPENDENCIES

How this project inspects Snowflake's own metadata to answer
questions before a change is made. Every query in
`sql/07_metadata_impact_analysis.sql` is listed here with what it
returns and when to use it. No query in this file changes data.

## Two sources, two jobs

| Source | What it is | Freshness | Scope |
|---|---|---|---|
| `INFORMATION_SCHEMA` views | The current database's catalog: tables, columns, views, procedures, Tasks, and Task history | Always up to date | One database at a time |
| `SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES` | The account-wide dependency graph: which object uses which | Lags real time (typically 45 minutes to 3 hours) | Whole account |

Rule of thumb: use `OBJECT_DEPENDENCIES` to **plan** a change
(the full dependency map), and confirm the plan against
`INFORMATION_SCHEMA` on the day of the change (the current state).
Never treat the lagging view as proof that an object has no
dependents — confirm with `INFORMATION_SCHEMA.TASKS` and a text
search of procedure definitions (`GET_DDL`) as well.

## INFORMATION_SCHEMA views used

### `INFORMATION_SCHEMA.TABLES`
- **Returns:** one row per table or view — schema, name, type
  (`BASE TABLE` / `VIEW`), row count, created and last-altered
  timestamps.
- **Used in:** `sql/07` §2a (object inventory), and
  `deploy/02_post_deploy_verify.sql` (object validation after a
  deploy).
- **When to use it:** before any change, to record what exists;
  after a deploy, to prove the expected objects landed.

### `INFORMATION_SCHEMA.COLUMNS`
- **Returns:** one row per column — schema, table, column name,
  position, data type, nullability.
- **Used in:** `sql/07` §2b, for one object at a time
  (example: `FACT_SALES`).
- **When to use it:** when a change alters a column (rename, type
  change, drop) — check the column list first, then check the
  dependency map for anything reading that column.

### `INFORMATION_SCHEMA.VIEWS`
- **Returns:** one row per view — schema, name, and definition.
- **Used in:** `deploy/02_post_deploy_verify.sql` (expects
  `VW_OBJECT_DEPENDENCIES` in `DW` after a deploy).
- **When to use it:** after a deploy, or before changing a table a
  view reads — a view's definition shows exactly which columns it
  depends on.

### `INFORMATION_SCHEMA.PROCEDURES`
- **Returns:** one row per stored procedure — schema, name,
  argument signature, created timestamp. It does **not** return
  the procedure body.
- **Used in:** `sql/07` §2c (procedure inventory).
- **When to use it:** to list the procedures that exist before a
  change. To see what a procedure actually does, use `GET_DDL`
  (below) — the inventory alone does not prove a procedure is
  unaffected.

### `INFORMATION_SCHEMA.TASKS`
- **Returns:** one row per Task — name, state (`started` /
  `suspended`), schedule, warehouse, and the Task definition
  (the SQL it runs).
- **Used in:** `sql/07` §2d and §3c, `sql/08`
  (`SP_SET_DEPENDENT_TASKS_STATE`), and
  `deploy/02_post_deploy_verify.sql` (Tasks must be suspended
  after a deploy).
- **When to use it:** before suspending or resuming anything;
  after a deploy, to prove no Task was left started; and in
  §3c, where the Task definition is searched for the object name
  to find Tasks that depend on an object even when the
  dependency view has not caught up yet.

### `INFORMATION_SCHEMA.TASK_HISTORY()`
- **Returns:** one row per scheduled Task run — Task name,
  scheduled time, state (`SUCCEEDED` / `FAILED` / `SKIPPED`),
  error code and message.
- **Used in:** `docs/RUNBOOK.md` (failure and recovery) and
  `sql/10_parallel_tasks.sql` (monitoring queries).
- **When to use it:** first thing when a Task fails — it shows
  whether the failure was the schedule, the warehouse, or the
  procedure it called, before anything is touched.

### `GET_DDL('PROCEDURE', ...)`
- **Returns:** the full `CREATE PROCEDURE` statement for one
  procedure, including its body.
- **Used in:** `sql/07` §3e (example: `SP_LOAD_FACT_SALES`).
- **When to use it:** when the dependency map says a procedure
  depends on an object you plan to change — read the body to
  confirm how it uses the object, rather than guessing from the
  name alone.

## OBJECT_DEPENDENCIES (ACCOUNT_USAGE)

### `SNOWFLAKE.ACCOUNT_USAGE.OBJECT_DEPENDENCIES`
- **Returns:** one row per dependency edge — the referencing
  object (the dependent: its database, schema, name, and domain
  such as `TABLE`, `VIEW`, `PROCEDURE`, `TASK`) and the referenced
  object it uses.
- **Used in:** `DW.VW_OBJECT_DEPENDENCIES` (`sql/07` §3), which
  filters it to this database, and every query built on that view.
- **When to use it:** for impact analysis, in both directions
  (see below). Remember the lag: an object created minutes ago
  may not appear yet. For same-day confirmation, cross-check
  with `INFORMATION_SCHEMA.TASKS` and `GET_DDL`.

### `DW.VW_OBJECT_DEPENDENCIES`
- **Returns:** the same edges as `OBJECT_DEPENDENCIES`, filtered
  to objects in or referencing `RETAIL_DW_DEV`.
- **Used in:** `sql/07` §3a–3d and `sql/08`
  (`SP_LOG_IMPACT_ANALYSIS`, `SP_SET_DEPENDENT_TASKS_STATE`).
- **When to use it:** whenever a dependency question is asked —
  it is the single reusable form of the map, so a new analysis
  query should read the view, not re-query `ACCOUNT_USAGE`.

## The questions, and which query answers each

| Question | Query | What it returns |
|---|---|---|
| What exists in this database? | `sql/07` §2a–2d | Tables/views, columns of one object, procedures, Tasks and their state |
| What would break if I change X? | `sql/07` §3a | Every object that directly depends on X |
| What does Y need to be correct? | `sql/07` §3b | Every object Y itself depends on |
| Which Tasks would be affected by changing X? | `sql/07` §3c | Tasks depending on X, from the dependency map plus a definition search |
| What is the full blast radius of changing X? | `sql/07` §3d | All direct and indirect dependents, with depth (1 = direct, 2 = dependent of a dependent, …) |
| What does this procedure actually do? | `sql/07` §3e (`GET_DDL`) | The procedure's full definition |
| What did the last Task run do? | `INFORMATION_SCHEMA.TASK_HISTORY()` | Scheduled time, state, error code/message per run |
| Did this release land correctly? | `deploy/02_post_deploy_verify.sql` | Object counts, row counts, revenue, DQ totals, Task states, logged to `DW.DEPLOY_LOG` |

## Worked example — changing FACT_SALES

1. **Inventory:** run `sql/07` §2a–2d and save the output with
   the change request.
2. **Direct impact:** run §3a with `FACT_SALES` — the direct
   dependents (KPI procedures, the final-report merge, the DQ
   procedure).
3. **Full blast radius:** run §3d — the same list, extended to
   indirect dependents (for example, a Task that calls a procedure
   that reads the fact table).
4. **Inputs:** run §3b — confirm the fact table's own inputs are
   the three dimensions and the staging table, nothing unexpected.
5. **Tasks:** run §3c — the Tasks to suspend before the change.
6. **Log it:** `CALL DW.SP_LOG_IMPACT_ANALYSIS('TABLE',
   'FACT_SALES');` — the analysis is recorded in
   `DW.OBJECT_IMPACT_LOG` (`sql/08`).
7. **Act:** `CALL DW.SP_SET_DEPENDENT_TASKS_STATE('FACT_SALES',
   'SUSPEND');`, make the change, re-run the DQ checks
   (`sql/05`), and only then resume the Tasks with the same
   procedure and `'RESUME'`.
8. **Confirm:** `SELECT ... FROM DW.OBJECT_IMPACT_LOG WHERE
   object_name = 'FACT_SALES' ORDER BY logged_at DESC;`

## Limits

- `ACCOUNT_USAGE` views lag real time; a dependency created in
  the last hour may be missing from the map.
- `OBJECT_DEPENDENCIES` records object-level edges, not
  column-level ones: it can say a view depends on a table, but
  not which column. Confirm column-level impact with
  `INFORMATION_SCHEMA.COLUMNS` and `GET_DDL`.
- `INFORMATION_SCHEMA` is scoped to one database; dependencies
  on objects in another database do not appear in it — that is
  what the account-wide `OBJECT_DEPENDENCIES` view is for.
- Reading metadata requires the right role: a role that cannot
  see an object cannot see its dependencies either. Run these
  queries with the same role that owns the warehouse objects.
