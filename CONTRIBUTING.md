# Contributing

Thanks for your interest in improving this project. It is a portfolio project
built on synthetic sample data, so contributions are kept small, reviewable,
and safe to run in a development Snowflake account.

## How to propose a change

1. Open an issue describing the change first if it is more than a typo or a
   small fix — for example a new dimension, a new data quality check, or a
   new KPI. That keeps the design (grain, naming, check style) consistent.
2. Fork the repository and create a branch from `main`:
   `feature/<short-description>` for new work, `fix/<short-description>`
   for bug fixes, `docs/<short-description>` for documentation only.
3. Keep each pull request to one logical change. A PR that changes the
   sample data must also update the verified numbers in the README and the
   expected values in `tests/validate_sample_data.py` and
   `.github/workflows/ci.yml`.
4. Run the checks locally before opening the PR:
   - `python3 tests/validate_sample_data.py` (must exit 0)
   - Run the SQL scripts in order in a development database
     (`RETAIL_DW_DEV`) and confirm the data quality checks in
     `sql/05_data_quality_checks.sql` all return zero failing rows.
5. In the PR description, state what you changed, why, and what you ran to
   verify it. Link the issue if there is one.

## SQL style

- One statement per block, terminated with a semicolon, with a comment
  naming the step above each statement.
- Uppercase SQL keywords; lowercase identifiers; `snake_case` table and
  column names.
- Keep the file numbering (`01_` … `06_`) as the execution order. Do not
  renumber files without updating `docs/RUNBOOK.md` and the README.
- New checks in `sql/05_data_quality_checks.sql` follow the existing
  pattern: one `SELECT` returning `check_name` and `failing_rows`, where a
  count above zero is a failure.
- KPI definitions live in `sql/06_kpi_queries.sql` only. Do not redefine
  revenue elsewhere: `revenue = quantity * unit_price * (1 - discount_pct)`.

## Tests

- `tests/validate_sample_data.py` uses only the Python standard library
  (no third-party dependencies). Keep it that way so the test runs
  anywhere with `python3`.
- Any change to the sample CSVs must keep the test's expected values
  accurate: 8 customers, 8 products, 4 stores, 20 sales lines, total
  revenue $8,052.50. Update the expectations in the same PR, never
  silently.

## What not to contribute

- **No real data.** Only synthetic sample data may be committed. Never add
  real customer, sales, employee, or employer data, even anonymised.
- **No secrets or credentials.** Never commit passwords, account names,
  private keys, tokens, or connection strings. Snowflake account, user,
  and warehouse names are placeholders in this repo
  (`WAREHOUSE_NAME`, `RETAIL_DW_DEV`) and must stay that way.
- **No claims about production use.** This project was not run against a
  production warehouse. Do not add wording that implies a production
  deployment, a real employer, or measured performance or cost.

## Review

All PRs need a review before merging. Reviewers check that the sample data
and the SQL inserts still agree, the test still passes, and no real data or
secret slipped in.
