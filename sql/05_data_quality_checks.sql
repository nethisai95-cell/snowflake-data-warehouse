-- Snowflake Data Warehouse — 05 Data quality checks
-- Each query returns a count. A count above zero is a failure.
-- Run after 03_load_sample_data.sql. All checks return 0 on the sample data.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA DW;

-- 1. Null keys in the fact table
SELECT 'null_keys_in_fact' AS check_name, COUNT(*) AS failing_rows
FROM FACT_SALES
WHERE sale_id IS NULL OR date_key IS NULL OR customer_key IS NULL
   OR product_key IS NULL OR store_key IS NULL;

-- 2. Duplicate fact keys (sale_id, product_key)
SELECT 'duplicate_fact_keys' AS check_name, COUNT(*) AS failing_rows
FROM (
    SELECT sale_id, product_key, COUNT(*) AS n
    FROM FACT_SALES
    GROUP BY sale_id, product_key
    HAVING COUNT(*) > 1
);

-- 3. Negative or zero quantity / price
SELECT 'non_positive_quantity_or_price' AS check_name, COUNT(*) AS failing_rows
FROM FACT_SALES
WHERE quantity <= 0 OR unit_price <= 0;

-- 4. Discount outside 0–100%
SELECT 'discount_out_of_range' AS check_name, COUNT(*) AS failing_rows
FROM FACT_SALES
WHERE discount_pct < 0 OR discount_pct > 1;

-- 5. Fact rows with no matching date row
SELECT 'fact_without_date' AS check_name, COUNT(*) AS failing_rows
FROM FACT_SALES f
LEFT JOIN DIM_DATE d ON d.date_key = f.date_key
WHERE d.date_key IS NULL;

-- 6. Staging sales with an unknown customer, product, or store
SELECT 'staging_unknown_customer' AS check_name, COUNT(*) AS failing_rows
FROM STG.STG_SALES s
LEFT JOIN DIM_CUSTOMER c ON c.customer_code = s.customer_code
WHERE c.customer_code IS NULL;

SELECT 'staging_unknown_product' AS check_name, COUNT(*) AS failing_rows
FROM STG.STG_SALES s
LEFT JOIN DIM_PRODUCT p ON p.product_code = s.product_code
WHERE p.product_code IS NULL;

SELECT 'staging_unknown_store' AS check_name, COUNT(*) AS failing_rows
FROM STG.STG_SALES s
LEFT JOIN DIM_STORE st ON st.store_code = s.store_code
WHERE st.store_code IS NULL;

-- 7. Revenue does not match quantity x price x (1 - discount)
SELECT 'revenue_mismatch' AS check_name, COUNT(*) AS failing_rows
FROM FACT_SALES
WHERE ABS(revenue - ROUND(quantity * unit_price * (1 - discount_pct), 2)) > 0.01;
