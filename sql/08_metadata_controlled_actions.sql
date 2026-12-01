-- Snowflake Data Warehouse — 08 Metadata-driven controlled actions
-- ================================================================
-- Purpose: act on the evidence from sql/07, in scripted steps, and
-- log every action. Two procedures:
--
--   SP_LOG_IMPACT_ANALYSIS(object_type, object_name)
--       Records a dependency analysis in DW.OBJECT_IMPACT_LOG:
--       how many downstream dependents the object has, and which
--       Tasks depend on it. Run this before a change so the decision
--       to proceed (or stop) is on record.
--
--   SP_SET_DEPENDENT_TASKS_STATE(object_name, desired_state)
--       Suspends or resumes every Task that depends on the named
--       object, using the dependency map from sql/07. Only
--       'SUSPEND' and 'RESUME' are accepted; anything else is
--       rejected and logged. Each Task changed is logged, so a
--       suspended Task can always be traced back to the change
--       that suspended it.
--
-- Both procedures are written in Snowflake Scripting (LANGUAGE SQL).
-- They use EXECUTE IMMEDIATE only for ALTER TASK statements, and
-- only for Task names returned by the metadata queries — no Task
-- name is ever typed by hand into an operational step.
--
-- Run after sql/07 (the log table and the view must exist).
-- Replace RETAIL_DW_DEV with the target database for the environment.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- SP_LOG_IMPACT_ANALYSIS
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_LOG_IMPACT_ANALYSIS(
    OBJECT_TYPE VARCHAR,
    OBJECT_NAME VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    downstream_count INT DEFAULT 0;
    task_count INT DEFAULT 0;
    dep RECORD;
BEGIN
    -- Count downstream dependents from the dependency map.
    SELECT COUNT(*) INTO :downstream_count
    FROM DW.VW_OBJECT_DEPENDENCIES
    WHERE REFERENCED_OBJECT_NAME = :OBJECT_NAME;

    -- Count Tasks that depend on this object.
    SELECT COUNT(DISTINCT NAME) INTO :task_count
    FROM INFORMATION_SCHEMA.TASKS
    WHERE SCHEMA_NAME = 'DW'
      AND (
          NAME IN (
              SELECT REFERENCING_OBJECT_NAME
              FROM DW.VW_OBJECT_DEPENDENCIES
              WHERE REFERENCED_OBJECT_NAME = :OBJECT_NAME
                AND REFERENCING_OBJECT_DOMAIN = 'TASK'
          )
          OR UPPER(DEFINITION) LIKE '%' || UPPER(:OBJECT_NAME) || '%'
      );

    -- Log one row per dependent, so the full list is on record.
    FOR dep IN
        SELECT
            REFERENCING_OBJECT_DOMAIN AS depending_type,
            REFERENCING_OBJECT_NAME AS depending_object
        FROM DW.VW_OBJECT_DEPENDENCIES
        WHERE REFERENCED_OBJECT_NAME = :OBJECT_NAME
    DO
        INSERT INTO DW.OBJECT_IMPACT_LOG
            (object_type, object_name, action, finding, detail)
        VALUES (
            :OBJECT_TYPE,
            :OBJECT_NAME,
            'IMPACT_ANALYSIS',
            'downstream dependent: ' || :dep.depending_type,
            :dep.depending_object
        );
    END FOR;

    INSERT INTO DW.OBJECT_IMPACT_LOG
        (object_type, object_name, action, finding, detail)
    VALUES (
        :OBJECT_TYPE,
        :OBJECT_NAME,
        'IMPACT_ANALYSIS_SUMMARY',
        'downstream dependents: ' || :downstream_count
            || ', dependent tasks: ' || :task_count,
        'Review DW.VW_OBJECT_DEPENDENCIES before changing this object.'
    );

    RETURN 'OK: ' || :OBJECT_NAME || ' has ' || :downstream_count
        || ' downstream dependents and ' || :task_count
        || ' dependent tasks. See DW.OBJECT_IMPACT_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- SP_SET_DEPENDENT_TASKS_STATE
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE DW.SP_SET_DEPENDENT_TASKS_STATE(
    OBJECT_NAME VARCHAR,
    DESIRED_STATE VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    task_rec RECORD;
    changed_count INT DEFAULT 0;
    alter_sql VARCHAR;
BEGIN
    -- Guard: only SUSPEND and RESUME are valid. Anything else is
    -- rejected before any Task is touched.
    IF (UPPER(:DESIRED_STATE) NOT IN ('SUSPEND', 'RESUME')) THEN
        INSERT INTO DW.OBJECT_IMPACT_LOG
            (object_type, object_name, action, finding, detail)
        VALUES (
            'TASK', :OBJECT_NAME, 'REJECTED_STATE_CHANGE',
            'invalid desired state: ' || :DESIRED_STATE,
            'Only SUSPEND and RESUME are accepted.'
        );
        RETURN 'FAIL: invalid desired state "' || :DESIRED_STATE
            || '". Only SUSPEND and RESUME are accepted.';
    END IF;

    -- For every Task that depends on the object, change its state
    -- and log the change. Task names come from the metadata queries
    -- in sql/07, never from a hand-typed list.
    FOR task_rec IN
        SELECT DISTINCT NAME AS task_name
        FROM INFORMATION_SCHEMA.TASKS
        WHERE SCHEMA_NAME = 'DW'
          AND (
              NAME IN (
                  SELECT REFERENCING_OBJECT_NAME
                  FROM DW.VW_OBJECT_DEPENDENCIES
                  WHERE REFERENCED_OBJECT_NAME = :OBJECT_NAME
                    AND REFERENCING_OBJECT_DOMAIN = 'TASK'
              )
              OR UPPER(DEFINITION) LIKE '%' || UPPER(:OBJECT_NAME) || '%'
          )
        ORDER BY task_name
    DO
        alter_sql := 'ALTER TASK DW.' || :task_rec.task_name
            || ' ' || UPPER(:DESIRED_STATE);
        EXECUTE IMMEDIATE :alter_sql;
        changed_count := changed_count + 1;

        INSERT INTO DW.OBJECT_IMPACT_LOG
            (object_type, object_name, action, finding, detail)
        VALUES (
            'TASK', :OBJECT_NAME,
            'TASK_' || UPPER(:DESIRED_STATE),
            'task ' || UPPER(:DESIRED_STATE) || 'D: ' || :task_rec.task_name,
            'Changed by SP_SET_DEPENDENT_TASKS_STATE for object '
                || :OBJECT_NAME
        );
    END DO;

    RETURN 'OK: ' || changed_count || ' dependent task(s) '
        || LOWER(:DESIRED_STATE) || 'D for object ' || :OBJECT_NAME
        || '. See DW.OBJECT_IMPACT_LOG.';
END;
$$;

-- ---------------------------------------------------------------------
-- Example usage (run manually, in DEV first)
-- ---------------------------------------------------------------------
-- -- 1. Analyse the impact of changing FACT_SALES, and log it:
-- CALL DW.SP_LOG_IMPACT_ANALYSIS('TABLE', 'FACT_SALES');
--
-- -- 2. Suspend every Task that depends on FACT_SALES:
-- CALL DW.SP_SET_DEPENDENT_TASKS_STATE('FACT_SALES', 'SUSPEND');
--
-- -- 3. Make the change, then re-run the DQ checks (sql/05).
-- --    Only if every check returns 0, resume the Tasks:
-- CALL DW.SP_SET_DEPENDENT_TASKS_STATE('FACT_SALES', 'RESUME');
--
-- -- 4. Confirm what happened:
-- SELECT logged_at, run_by, object_name, action, finding, detail
-- FROM DW.OBJECT_IMPACT_LOG
-- WHERE object_name = 'FACT_SALES'
-- ORDER BY logged_at DESC;
