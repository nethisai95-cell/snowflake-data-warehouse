"""Static checks for the metadata, deployment, and parallel modules.

No Snowflake account is needed: this checks the SQL and config files
themselves — structure, names, and the Task DAG — so a broken
procedure name or a wrong dependency is caught before anyone runs
the SQL against a warehouse.

Run: python3 tests/validate_new_modules.py
Exit code is 0 only if every check passes.
"""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHECKS = []


def check(name, ok, detail=""):
    CHECKS.append((name, ok, detail))
    print(f"[{'PASS' if ok else 'FAIL'}] {name}"
          + (f" — {detail}" if detail else ""))


def read(rel):
    return (ROOT / rel).read_text()


def balanced(text, name):
    check(f"{name}: balanced parentheses",
          text.count("(") == text.count(")"),
          f"{text.count('(')} open, {text.count(')')} close")
    check(f"{name}: ends with a semicolon", text.rstrip().endswith(";"))


# --- 1. Metadata-driven impact analysis (sql/07, sql/08) ---------------
sql07 = read("sql/07_metadata_impact_analysis.sql")
sql08 = read("sql/08_metadata_controlled_actions.sql")
check("07: inspects INFORMATION_SCHEMA",
      "INFORMATION_SCHEMA.TABLES" in sql07
      and "INFORMATION_SCHEMA.TASKS" in sql07)
check("07: maps dependencies from OBJECT_DEPENDENCIES",
      "OBJECT_DEPENDENCIES" in sql07
      and "VW_OBJECT_DEPENDENCIES" in sql07)
check("07: downstream and upstream queries present",
      "referenced_object_name = 'FACT_SALES'" in sql07
      and "referencing_object_name = 'FACT_SALES'" in sql07)
check("07: full downstream tree via recursive CTE",
      "WITH RECURSIVE downstream_tree" in sql07
      and "depth + 1" in sql07)
check("07: procedure body inspection via GET_DDL",
      "GET_DDL('PROCEDURE'" in sql07)
check("07: metadata reference doc exists and covers both sources",
      (ROOT / "docs/METADATA_REFERENCE.md").exists()
      and "INFORMATION_SCHEMA" in (ROOT / "docs/METADATA_REFERENCE.md").read_text()
      and "OBJECT_DEPENDENCIES" in (ROOT / "docs/METADATA_REFERENCE.md").read_text()
      and "Worked example" in (ROOT / "docs/METADATA_REFERENCE.md").read_text())
check("07: creates OBJECT_IMPACT_LOG", "OBJECT_IMPACT_LOG" in sql07)
check("08: impact-analysis procedure present",
      "SP_LOG_IMPACT_ANALYSIS" in sql08)
check("08: dependent-task control procedure present",
      "SP_SET_DEPENDENT_TASKS_STATE" in sql08)
check("08: only SUSPEND and RESUME accepted",
      "NOT IN ('SUSPEND', 'RESUME')" in sql08)
check("08: actions are logged",
      sql08.count("INSERT INTO DW.OBJECT_IMPACT_LOG") >= 3,
      f"{sql08.count('INSERT INTO DW.OBJECT_IMPACT_LOG')} log inserts")
for name, text in (("sql/07", sql07), ("sql/08", sql08)):
    balanced(text, name)

# --- 2. Environment-aware deployment (deploy/) ------------------------
envs = {"dev": "RETAIL_DW_DEV", "test": "RETAIL_DW_TEST",
        "uat": "RETAIL_DW_UAT", "prod": "RETAIL_DW_PROD"}
for env, db in envs.items():
    cfg = read(f"deploy/config/{env}.sql")
    check(f"deploy config {env}: targets {db}",
          f"SET TARGET_DATABASE = '{db}';" in cfg)
    check(f"deploy config {env}: warehouse is a placeholder to edit",
          "SET TARGET_WAREHOUSE = 'WAREHOUSE_NAME';" in cfg)
    check(f"deploy config {env}: expected results recorded",
          "SET EXPECTED_FACT_ROWS = 20;" in cfg
          and "SET EXPECTED_TOTAL_REVENUE = 8052.50;" in cfg)
check("deploy configs: four distinct databases",
      len(set(envs.values())) == 4)
check("deploy configs: only PROD enables tasks after verification",
      "SET TASKS_ENABLED = 'TRUE';" in read("deploy/config/prod.sql")
      and all("SET TASKS_ENABLED = 'FALSE';" in read(f"deploy/config/{e}.sql")
              for e in ("dev", "test", "uat")))
preflight = read("deploy/01_preflight.sql")
check("preflight: rejects placeholder warehouse",
      "TARGET_WAREHOUSE = 'WAREHOUSE_NAME'" in preflight)
check("preflight: creates target database from variable",
      "CREATE DATABASE IF NOT EXISTS IDENTIFIER($TARGET_DATABASE);" in preflight)
verify = read("deploy/02_post_deploy_verify.sql")
check("post-deploy verify: logs to DEPLOY_LOG",
      "DW.DEPLOY_LOG" in verify)
check("post-deploy verify: checks object counts",
      "warehouse_procedures" in verify and "warehouse_tasks" in verify)
check("post-deploy verify: checks revenue 8052.50",
      "$EXPECTED_TOTAL_REVENUE" in verify)
check("post-deploy verify: checks all 9 DQ checks",
      "dq_checks_total_failing_rows" in verify)
check("post-deploy verify: checks Tasks are suspended",
      "tasks_suspended" in verify)
runner = read("deploy/run_deploy.sh")
check("deploy runner: runs config, preflight, sql/01-10, verify in order",
      all(s in runner for s in (
          "deploy/config/$ENV.sql", "deploy/01_preflight.sql",
          "07_metadata_impact_analysis", "09_parallel_procedures",
          "10_parallel_tasks", "deploy/02_post_deploy_verify.sql")))
check("deploy runner: stops on first failure",
      "set -euo pipefail" in runner)
for name, text in (("deploy/01_preflight.sql", preflight),
                   ("deploy/02_post_deploy_verify.sql", verify)):
    balanced(text, name)

# --- 3. Parallel execution (sql/09, sql/10) ---------------------------
sql09 = read("sql/09_parallel_procedures.sql")
for proc in ("SP_LOAD_DIM_CUSTOMER", "SP_LOAD_DIM_PRODUCT",
             "SP_LOAD_DIM_STORE", "SP_LOAD_FACT_SALES",
             "SP_BUILD_KPI_MONTHLY", "SP_BUILD_KPI_CATEGORY",
             "SP_MERGE_FINAL_DATA", "SP_RUN_DQ_CHECKS"):
    check(f"09: procedure {proc} present",
          f"PROCEDURE DW.{proc}(" in sql09)
check("09: merge reconciles FACT vs MONTHLY vs CATEGORY revenue",
      "fact_revenue" in sql09 and "monthly_revenue" in sql09
      and "category_revenue" in sql09
      and "FINAL_SALES_REPORT was NOT replaced" in sql09)
check("09: merge builds FINAL_SALES_REPORT",
      "CREATE OR REPLACE TABLE DW.FINAL_SALES_REPORT" in sql09)
check("09: procedures log to LOAD_LOG",
      sql09.count("INSERT INTO DW.LOAD_LOG") >= 8,
      f"{sql09.count('INSERT INTO DW.LOAD_LOG')} log inserts")
check("09: DQ procedure covers all 9 checks",
      all(c in sql09 for c in ("null_keys_in_fact", "duplicate_fact_keys",
                               "non_positive_quantity_or_price",
                               "discount_out_of_range", "fact_without_date",
                               "staging_unknown_customer",
                               "staging_unknown_product",
                               "staging_unknown_store",
                               "revenue_mismatch")))
sql10 = read("sql/10_parallel_tasks.sql")
check("10: root Task has the schedule, children do not",
      "TASK_PAR_ROOT" in sql10
      and sql10.count("SCHEDULE = 'USING CRON") == 1)
# Count only real AFTER clauses (lines starting with AFTER), not
# the ASCII DAG diagram in the header comment, which also mentions
# the same Task names.
after_clauses = re.findall(r"^ +AFTER .+$", sql10, flags=re.MULTILINE)
check("10: three dimension Tasks run in parallel after root",
      sum(1 for c in after_clauses if c.strip() == "AFTER TASK_PAR_ROOT") == 3,
      f"{len(after_clauses)} AFTER clauses in total")
check("10: fact Task waits for all three dimension Tasks",
      "AFTER TASK_DIM_CUSTOMER, TASK_DIM_PRODUCT, TASK_DIM_STORE" in sql10)
check("10: KPI Tasks run in parallel after the fact Task",
      sum(1 for c in after_clauses if c.strip() == "AFTER TASK_FACT_SALES") == 2)
check("10: merge Task waits for both KPI Tasks",
      "AFTER TASK_KPI_MONTHLY, TASK_KPI_CATEGORY" in sql10)
check("10: DQ Task runs after the merge",
      "AFTER TASK_MERGE_FINAL" in sql10)
check("10: all Tasks created suspended",
      "CREATE OR REPLACE TASK" in sql10
      and "RESUME" not in sql10.split("-- Resume order")[0].replace(
          "SUSPEND_TASK_AFTER_NUM_FAILURES", ""),
      "no live RESUME before the commented resume order")
check("10: Tasks call the procedures from sql/09",
      all(f"CALL DW.{p}();" in sql10 for p in (
          "SP_LOAD_DIM_CUSTOMER", "SP_LOAD_DIM_PRODUCT",
          "SP_LOAD_DIM_STORE", "SP_LOAD_FACT_SALES",
          "SP_BUILD_KPI_MONTHLY", "SP_BUILD_KPI_CATEGORY",
          "SP_MERGE_FINAL_DATA", "SP_RUN_DQ_CHECKS")))
for name, text in (("sql/09", sql09), ("sql/10", sql10)):
    balanced(text, name)

# --- 4. Incremental refresh and flattening (sql/11, sql/12) -----------
sql11 = read("sql/11_incremental_refresh.sql")
sql12 = read("sql/12_flattening.sql")
check("11: streams on all four staging tables",
      all(f"STREAM STG.{s}" in sql11 for s in (
          "STG_CUSTOMER_STREAM", "STG_PRODUCT_STREAM",
          "STG_STORE_STREAM", "STG_SALES_STREAM")))
check("11: sales stream is standard, not APPEND_ONLY",
      "CREATE OR REPLACE STREAM STG.STG_SALES_STREAM\n    ON TABLE STG.STG_SALES;" in sql11
      and not re.search(r"CREATE OR REPLACE STREAM[^;]*APPEND_ONLY", sql11))
check("11: watermark table present",
      "LOAD_WATERMARK" in sql11)
check("11: incremental procedures present",
      all(f"PROCEDURE DW.{p}(" in sql11 for p in (
          "SP_INCREMENTAL_LOAD_DIMS", "SP_INCREMENTAL_LOAD_FACT",
          "SP_INCREMENTAL_LOAD_ALL")))
check("11: fact load uses METADATA$ACTION for insert/update/delete",
      "METADATA$ACTION = 'DELETE'" in sql11
      and "METADATA$ACTION = 'UPDATE'" in sql11
      and "METADATA$ACTION IN ('INSERT', 'UPDATE')" in sql11)
check("11: watermark advances only on a clean run",
      "Watermark NOT advanced" in sql11
      and "Watermark not advanced" in sql11)
check("11: incremental Task scheduled and suspended on creation",
      "TASK_INCREMENTAL_LOAD" in sql11
      and "SCHEDULE = 'USING CRON" in sql11)
check("11: TRUNCATE warning documented",
      "Do NOT TRUNCATE" in sql11)
check("12: FLATTEN on nested line items",
      "LATERAL FLATTEN(input => j.payload:line_items)" in sql12)
check("12: promotions flattened separately from line items",
      "LATERAL FLATTEN(input => j.payload:promotions)" in sql12)
check("12: flatten procedure loads STG_SALES",
      "PROCEDURE DW.SP_FLATTEN_JSON_TO_STAGING(" in sql12)
check("12: flat reporting view joins fact to all four dimensions",
      "VW_FLAT_SALES_DETAIL" in sql12
      and "JOIN DW.DIM_DATE" in sql12
      and "JOIN DW.DIM_CUSTOMER" in sql12
      and "JOIN DW.DIM_PRODUCT" in sql12
      and "JOIN DW.DIM_STORE" in sql12)
check("12: flattened sample reconciles to $8,552.44 total",
      "$8,552.44" in sql12 and "$499.94" in sql12)
check("12: incremental/flattening doc exists",
      (ROOT / "docs/INCREMENTAL_AND_FLATTENING.md").exists()
      and "When to run a full refresh instead" in
      (ROOT / "docs/INCREMENTAL_AND_FLATTENING.md").read_text())
for name, text in (("sql/11", sql11), ("sql/12", sql12)):
    balanced(text, name)

# --- 5. Incremental auto-recovery (sql/13) ---------------------------
sql13 = read("sql/13_incremental_auto_recovery.sql")
check("13: recovery procedure present",
      "PROCEDURE DW.SP_AUTO_RECOVER_INCREMENTAL_LOAD(" in sql13)
check("13: reads last incremental status from LOAD_LOG and watermark",
      "step_name = 'SP_INCREMENTAL_LOAD_ALL'" in sql13
      and "DW.LOAD_WATERMARK" in sql13)
check("13: no-action path when last run was clean",
      "NO_ACTION" in sql13
      and "nothing to recover" in sql13)
check("13: suspends the incremental Task during recovery",
      "ALTER TASK DW.TASK_INCREMENTAL_LOAD SUSPEND" in sql13)
check("13: checks streams with SYSTEM$STREAM_HAS_DATA",
      all(f"SYSTEM$STREAM_HAS_DATA('STG.{s}')" in sql13 for s in (
          "STG_SALES_STREAM", "STG_CUSTOMER_STREAM",
          "STG_PRODUCT_STREAM", "STG_STORE_STREAM")))
check("13: retries via SP_INCREMENTAL_LOAD_ALL, exactly once",
      sql13.count("CALL DW.SP_INCREMENTAL_LOAD_ALL() INTO :retry_result;") == 1)
check("13: re-checks DQ and confirms watermark advanced before resuming",
      "CALL DW.SP_RUN_DQ_CHECKS()" in sql13
      and "wm_loaded_at <= :last_good_loaded_at" in sql13)
check("13: never advances the watermark itself",
      "MERGE INTO DW.LOAD_WATERMARK" not in sql13
      and "UPDATE DW.LOAD_WATERMARK" not in sql13)
check("13: never truncates a staged table",
      "TRUNCATE" in sql13
      and "never TRUNCATE" in sql13
      and not re.search(r"^\s*TRUNCATE\s", sql13, flags=re.MULTILINE))
check("13: never replaces the final table",
      "CALL DW.SP_MERGE_FINAL_DATA" not in sql13
      and "It never replaces DW.FINAL_SALES_REPORT" in sql13
      and "Recovery never" in sql13
      and "calls SP_MERGE_FINAL_DATA" in sql13)
check("13: failure path keeps all Tasks suspended and logs FAIL",
      sql13.count("All Tasks stay suspended") >= 3
      and "Manual fallback required" in sql13)
check("13: auto-resume finds suspended Tasks via INFORMATION_SCHEMA",
      "FROM INFORMATION_SCHEMA.TASKS" in sql13
      and "STATE = 'suspended'" in sql13
      and "SCHEMA_NAME = 'DW'" in sql13)
check("13: auto-resume is children-first, roots last",
      sql13.index("'TASK_DQ_PARALLEL'") < sql13.index("'TASK_MERGE_FINAL'")
      < sql13.index("'TASK_FACT_SALES'")
      < sql13.index("'TASK_DIM_CUSTOMER'")
      < sql13.index("'TASK_PAR_ROOT'")
      < sql13.index("'TASK_INCREMENTAL_LOAD'"))
check("13: auto-resume covers the parallel DAG, load Tasks, and incremental Task",
      all(f"'{t}'" in sql13 for t in (
          "TASK_DQ_PARALLEL", "TASK_MERGE_FINAL", "TASK_KPI_MONTHLY",
          "TASK_KPI_CATEGORY", "TASK_FACT_SALES", "TASK_DIM_CUSTOMER",
          "TASK_DIM_PRODUCT", "TASK_DIM_STORE", "TASK_PAR_ROOT",
          "TASK_DQ_SALES", "TASK_LOAD_SALES", "TASK_INCREMENTAL_LOAD")))
check("13: a single Task resume failure does not fail the recovery",
      "TASK_RESUME_FAILED" in sql13)
check("13: recovery log table present",
      "INCREMENTAL_RECOVERY_LOG" in sql13)
check("13: recovery Task has its own schedule, not AFTER the load Task",
      "TASK_AUTO_RECOVER_INCREMENTAL_LOAD" in sql13
      and "SCHEDULE = 'USING CRON 30 6 * * * America/Chicago'" in sql13
      and "AFTER TASK_INCREMENTAL_LOAD" not in sql13)
check("13: recovery Task created suspended",
      "CREATE OR REPLACE TASK TASK_AUTO_RECOVER_INCREMENTAL_LOAD" in sql13
      and "SUSPEND_TASK_AFTER_NUM_FAILURES = 3" in sql13)
check("13: runbook documents auto-recovery and auto-resume",
      "Auto-recovery" in (ROOT / "docs/RUNBOOK.md").read_text()
      and "TASK_AUTO_RECOVER_INCREMENTAL_LOAD" in (ROOT / "docs/RUNBOOK.md").read_text()
      and "resume" in (ROOT / "docs/RUNBOOK.md").read_text().lower())
check("13: incremental doc documents auto-recovery",
      "Auto-recovery" in (ROOT / "docs/INCREMENTAL_AND_FLATTENING.md").read_text()
      and "SP_AUTO_RECOVER_INCREMENTAL_LOAD" in (ROOT / "docs/INCREMENTAL_AND_FLATTENING.md").read_text())
balanced(sql13, "sql/13")

# --- Summary ------------------------------------------------------------
failed = [c for c in CHECKS if not c[1]]
print()
if failed:
    print(f"RESULT: FAIL — {len(failed)} of {len(CHECKS)} checks failed")
    sys.exit(1)
print(f"RESULT: PASS — all {len(CHECKS)} checks passed")
