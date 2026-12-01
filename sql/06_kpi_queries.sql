-- Snowflake Data Warehouse — 06 KPI queries
-- Definitions:
--   revenue = quantity * unit_price * (1 - discount_pct)
--   average order value = total revenue / distinct sale_id
-- Run after 03_load_sample_data.sql.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA DW;

-- 1. Total revenue, units, and average order value
SELECT
    COUNT(*) AS fact_rows,
    COUNT(DISTINCT sale_id) AS orders,
    SUM(quantity) AS total_units,
    ROUND(SUM(revenue), 2) AS total_revenue,
    ROUND(SUM(revenue) / NULLIF(COUNT(DISTINCT sale_id), 0), 2) AS avg_order_value
FROM FACT_SALES;

-- 2. Revenue by month
SELECT
    d.year_num,
    d.month_num,
    d.month_name,
    COUNT(DISTINCT f.sale_id) AS orders,
    SUM(f.quantity) AS units,
    ROUND(SUM(f.revenue), 2) AS revenue
FROM FACT_SALES f
JOIN DIM_DATE d ON d.date_key = f.date_key
GROUP BY d.year_num, d.month_num, d.month_name
ORDER BY d.year_num, d.month_num;

-- 3. Revenue by product category
SELECT
    p.category,
    COUNT(DISTINCT f.sale_id) AS orders,
    SUM(f.quantity) AS units,
    ROUND(SUM(f.revenue), 2) AS revenue
FROM FACT_SALES f
JOIN DIM_PRODUCT p ON p.product_key = f.product_key
GROUP BY p.category
ORDER BY revenue DESC;

-- 4. Revenue by store
SELECT
    s.store_name,
    s.region,
    COUNT(DISTINCT f.sale_id) AS orders,
    SUM(f.quantity) AS units,
    ROUND(SUM(f.revenue), 2) AS revenue
FROM FACT_SALES f
JOIN DIM_STORE s ON s.store_key = f.store_key
GROUP BY s.store_name, s.region
ORDER BY revenue DESC;

-- 5. Top products by revenue
SELECT
    p.product_name,
    p.category,
    SUM(f.quantity) AS units,
    ROUND(SUM(f.revenue), 2) AS revenue
FROM FACT_SALES f
JOIN DIM_PRODUCT p ON p.product_key = f.product_key
GROUP BY p.product_name, p.category
ORDER BY revenue DESC;

-- 6. Revenue by customer segment
SELECT
    c.segment,
    COUNT(DISTINCT f.sale_id) AS orders,
    ROUND(SUM(f.revenue), 2) AS revenue
FROM FACT_SALES f
JOIN DIM_CUSTOMER c ON c.customer_key = f.customer_key
GROUP BY c.segment
ORDER BY revenue DESC;
