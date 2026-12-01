-- Snowflake Data Warehouse — 12 Flattening data
-- ====================================================
-- Purpose: turn nested, semi-structured data into the flat rows
-- the star schema needs, and turn the star schema back into one
-- flat table for reporting.
--
-- Two directions, both called "flattening" in data work:
--
--   A. FLATTEN nested data IN: a JSON (VARIANT) payload — the shape
--      an order API, an event feed, or a file of nested records
--      actually arrives in — is exploded with Snowflake's FLATTEN
--      table function into one row per line item, then loaded into
--      the same STG_SALES staging table the CSV/SQL load uses.
--      After this step, a nested order and a flat CSV row are
--      indistinguishable downstream: same staging table, same
--      dimensions, same fact table, same DQ checks.
--
--   B. FLATTEN the star schema OUT: VW_FLAT_SALES_DETAIL joins the
--      fact table back to its dimensions into one wide, flat,
--      denormalised table — one row per sale line with customer,
--      product, store, and date attributes already attached.
--      That is the shape Power BI / Tableau and ad-hoc analysts
--      actually query: no joins to write, one grain, one revenue
--      definition.
--
-- How FLATTEN works (the one idea to remember):
--   LATERAL FLATTEN(input => <variant column>:<array field>)
--   produces one output row per element of the array, with
--   VALUE holding the element, INDEX its position, and KEY the
--   field name for objects. Scalar values are pulled out of VALUE
--   with colon syntax (VALUE:product_code::VARCHAR) and cast to
--   the target type — a cast failure on a bad element fails
--   visibly instead of silently loading a wrong value.
--
-- Run after sql/01–03 (staging and warehouse tables must exist).
-- Replace RETAIL_DW_DEV with the target database for the environment.
-- This SQL has not been executed against a live warehouse.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

-- ---------------------------------------------------------------------
-- A. FLATTEN nested data IN
-- ---------------------------------------------------------------------
-- Raw nested payloads, as they arrive: one row per order, with the
-- customer as a nested object and the line items as an array.
CREATE TABLE IF NOT EXISTS STG.STG_SALES_JSON (
    order_id     VARCHAR(20) NOT NULL,
    payload      VARIANT NOT NULL,
    received_at  TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Sample nested payloads. They use the same domain as the CSV
-- sample (customers C001/C002, products P001/P003, stores S01/S02)
-- so the flattened rows reconcile with the existing sample data
-- shape. These are new order IDs (SJ001, SJ002) so they do not
-- collide with the SA001–SA020 sample sales.
INSERT INTO STG.STG_SALES_JSON (order_id, payload) VALUES
('SJ001', PARSE_JSON('{
    "order_id": "SJ001",
    "sale_date": "2026-02-21",
    "customer": {"customer_code": "C001", "customer_name": "Alpha Retail Group"},
    "store_code": "S01",
    "line_items": [
        {"product_code": "P001", "quantity": 2, "unit_price": 79.99, "discount_pct": 0.0000},
        {"product_code": "P003", "quantity": 1, "unit_price": 199.99, "discount_pct": 0.0500}
    ],
    "promotions": ["WELCOME10", "FREESHIP"]
}')),
('SJ002', PARSE_JSON('{
    "order_id": "SJ002",
    "sale_date": "2026-02-22",
    "customer": {"customer_code": "C002", "customer_name": "Beta Home Goods"},
    "store_code": "S02",
    "line_items": [
        {"product_code": "P002", "quantity": 3, "unit_price": 49.99, "discount_pct": 0.0000}
    ],
    "promotions": []
}'));

-- A1. See the flattened shape before loading it: one row per line
--     item, with the order-level fields repeated on each row.
--     SJ001 produces 2 rows, SJ002 produces 1 row — 3 rows total.
SELECT
    j.order_id AS sale_id,
    j.payload:sale_date::DATE AS sale_date,
    j.payload:customer:customer_code::VARCHAR AS customer_code,
    j.payload:store_code::VARCHAR AS store_code,
    item.value:product_code::VARCHAR AS product_code,
    item.value:quantity::NUMBER AS quantity,
    item.value:unit_price::NUMBER(10, 2) AS unit_price,
    item.value:discount_pct::NUMBER(5, 4) AS discount_pct,
    item.index AS line_index
FROM STG.STG_SALES_JSON j,
     LATERAL FLATTEN(input => j.payload:line_items) item
ORDER BY sale_id, line_index;

-- A2. Flatten the promotions array too: one row per promotion per
--     order. An order with no promotions (SJ002) produces no rows
--     here — that is expected, and it is why the promotions
--     flatten is a separate query from the line-item flatten, not
--     joined to it (joining the two FLATTENs would multiply rows).
SELECT
    j.order_id AS sale_id,
    promo.value::VARCHAR AS promotion_code,
    promo.index AS promotion_index
FROM STG.STG_SALES_JSON j,
     LATERAL FLATTEN(input => j.payload:promotions) promo
ORDER BY sale_id, promotion_index;

-- A3. Procedure: flatten the JSON payloads into STG_SALES, so the
--     nested feed joins the same load path as the CSV/SQL feed.
--     Idempotent: the sample order IDs are deleted from staging
--     first, so a re-run does not duplicate rows. Unknown customer
--     / product / store codes are rejected by the join in the fact
--     load and caught by the DQ checks — a bad nested element
--     cannot silently become a fact row.
CREATE OR REPLACE PROCEDURE DW.SP_FLATTEN_JSON_TO_STAGING()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    run_id VARCHAR DEFAULT UUID_STRING();
    n INT DEFAULT 0;
BEGIN
    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, started_at)
    VALUES (:run_id, 'SP_FLATTEN_JSON_TO_STAGING', 'STARTED', CURRENT_TIMESTAMP());

    DELETE FROM STG.STG_SALES
    WHERE sale_id IN (SELECT order_id FROM STG.STG_SALES_JSON);

    INSERT INTO STG.STG_SALES (
        sale_id, sale_date, customer_code, product_code, store_code,
        quantity, unit_price, discount_pct
    )
    SELECT
        j.order_id,
        j.payload:sale_date::DATE,
        j.payload:customer:customer_code::VARCHAR,
        item.value:product_code::VARCHAR,
        j.payload:store_code::VARCHAR,
        item.value:quantity::NUMBER,
        item.value:unit_price::NUMBER(10, 2),
        item.value:discount_pct::NUMBER(5, 4)
    FROM STG.STG_SALES_JSON j,
         LATERAL FLATTEN(input => j.payload:line_items) item;

    SELECT COUNT(*) INTO :n FROM STG.STG_SALES
    WHERE sale_id IN (SELECT order_id FROM STG.STG_SALES_JSON);

    INSERT INTO DW.LOAD_LOG (run_id, step_name, status, rows_affected, message, started_at)
    VALUES (:run_id, 'SP_FLATTEN_JSON_TO_STAGING', 'OK', :n,
            'Flattened ' || :n || ' sale lines from JSON payloads into STG_SALES.',
            CURRENT_TIMESTAMP());
    RETURN 'OK: flattened ' || :n || ' sale lines into STG_SALES.';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DW.LOAD_LOG (run_id, step_name, status, message, started_at)
        VALUES (:run_id, 'SP_FLATTEN_JSON_TO_STAGING', 'FAIL', 'Flatten failed; see Snowflake error.', CURRENT_TIMESTAMP());
        RETURN 'FAIL: SP_FLATTEN_JSON_TO_STAGING failed. See DW.LOAD_LOG.';
END;
$$;

-- After flattening, run the normal load path for the new rows:
--   CALL DW.SP_LOAD_DIM_CUSTOMER();  -- only if new codes arrived
--   CALL DW.SP_LOAD_DIM_PRODUCT();
--   CALL DW.SP_LOAD_DIM_STORE();
--   CALL DW.SP_LOAD_FACT_SALES();    -- or CALL DW.SP_INCREMENTAL_LOAD_ALL();
--   CALL DW.SP_RUN_DQ_CHECKS();      -- must return OK before the rows are trusted
-- On the sample payloads this adds 3 sale lines (SJ001 x2, SJ002 x1)
-- to the 20 CSV sample lines. The revenue of the flattened rows is
-- 2 x 79.99 + 1 x 199.99 x 0.95 + 3 x 49.99 = $499.94, so after
-- loading them the fact total becomes $8,052.50 + $499.94 =
-- $8,552.44. If your total is different, a flattened row is wrong —
-- do not promote the load.

-- ---------------------------------------------------------------------
-- B. FLATTEN the star schema OUT — one wide table for reporting
-- ---------------------------------------------------------------------
-- VW_FLAT_SALES_DETAIL: the fact table joined to every dimension,
-- one row per sale line, with the reporting attributes already
-- attached. Grain is unchanged (one row per sale line); this is a
-- presentation shape, not a new grain. Power BI / Tableau read
-- this view (or DW.FINAL_SALES_REPORT, built by the merge in
-- sql/09) instead of writing the joins themselves.
CREATE OR REPLACE VIEW DW.VW_FLAT_SALES_DETAIL AS
SELECT
    f.sale_id,
    d.full_date AS sale_date,
    d.year_num,
    d.month_num,
    d.month_name,
    d.quarter_num,
    c.customer_code,
    c.customer_name,
    c.region AS customer_region,
    c.segment AS customer_segment,
    p.product_code,
    p.product_name,
    p.category,
    p.list_price,
    s.store_code,
    s.store_name,
    s.region AS store_region,
    f.quantity,
    f.unit_price,
    f.discount_pct,
    f.revenue
FROM DW.FACT_SALES f
JOIN DW.DIM_DATE d ON d.date_key = f.date_key
JOIN DW.DIM_CUSTOMER c ON c.customer_key = f.customer_key
JOIN DW.DIM_PRODUCT p ON p.product_key = f.product_key
JOIN DW.DIM_STORE s ON s.store_key = f.store_key;

-- Check the flat view: 20 rows on the CSV sample (23 after the
-- JSON sample payloads are flattened and loaded), and its revenue
-- must equal the fact total — a flat view that disagrees with the
-- fact table is a broken view, not a second opinion.
SELECT
    COUNT(*) AS flat_rows,
    ROUND(SUM(revenue), 2) AS flat_total_revenue
FROM DW.VW_FLAT_SALES_DETAIL;
