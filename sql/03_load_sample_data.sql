-- Snowflake Data Warehouse — 03 Load sample data (staging -> dimensions -> fact)
-- Deterministic and idempotent for the sample: the fact load deletes
-- the sample sale IDs first, so a re-run does not duplicate rows.
-- Sample data: 8 customers, 8 products, 4 stores, 20 sales lines.

USE DATABASE RETAIL_DW_DEV;
USE SCHEMA STG;

-- Staging: customers
INSERT INTO STG_CUSTOMER (customer_code, customer_name, region, segment) VALUES
('C001', 'Alpha Retail Group', 'South', 'Enterprise'),
('C002', 'Beta Home Goods', 'South', 'Mid-Market'),
('C003', 'Gamma Office Supply', 'West', 'Mid-Market'),
('C004', 'Delta Sports Co', 'Midwest', 'Small Business'),
('C005', 'Epsilon Foods', 'Northeast', 'Enterprise'),
('C006', 'Zeta Electronics', 'West', 'Enterprise'),
('C007', 'Eta Clothing', 'South', 'Small Business'),
('C008', 'Theta Garden Centre', 'Midwest', 'Mid-Market');

-- Staging: products
INSERT INTO STG_PRODUCT (product_code, product_name, category, list_price) VALUES
('P001', 'Wireless Headphones', 'Electronics', 79.99),
('P002', 'Laptop Stand', 'Electronics', 49.99),
('P003', 'Office Chair', 'Furniture', 199.99),
('P004', 'Standing Desk', 'Furniture', 349.99),
('P005', 'Coffee Maker', 'Home Goods', 89.99),
('P006', 'Blender', 'Home Goods', 59.99),
('P007', 'Running Shoes', 'Sports', 119.99),
('P008', 'Yoga Mat', 'Sports', 29.99);

-- Staging: stores
INSERT INTO STG_STORE (store_code, store_name, region) VALUES
('S01', 'Austin Central', 'South'),
('S02', 'Dallas North', 'South'),
('S03', 'Denver West', 'West'),
('S04', 'Chicago Loop', 'Midwest');

-- Staging: sales (sale_id, sale_date, customer, product, store, qty, price, discount)
INSERT INTO STG_SALES (sale_id, sale_date, customer_code, product_code, store_code, quantity, unit_price, discount_pct) VALUES
('SA001', '2026-01-05', 'C001', 'P001', 'S01', 10, 79.99, 0.0000),
('SA002', '2026-01-05', 'C002', 'P003', 'S01', 2, 199.99, 0.0500),
('SA003', '2026-01-06', 'C001', 'P002', 'S02', 5, 49.99, 0.0000),
('SA004', '2026-01-07', 'C003', 'P004', 'S03', 1, 349.99, 0.1000),
('SA005', '2026-01-08', 'C004', 'P007', 'S04', 4, 119.99, 0.0000),
('SA006', '2026-01-12', 'C005', 'P005', 'S01', 6, 89.99, 0.0500),
('SA007', '2026-01-12', 'C006', 'P001', 'S03', 8, 79.99, 0.0000),
('SA008', '2026-01-15', 'C002', 'P006', 'S02', 3, 59.99, 0.0000),
('SA009', '2026-01-18', 'C007', 'P008', 'S01', 12, 29.99, 0.1000),
('SA010', '2026-01-20', 'C001', 'P003', 'S02', 3, 199.99, 0.0000),
('SA011', '2026-01-22', 'C003', 'P002', 'S03', 7, 49.99, 0.0500),
('SA012', '2026-01-25', 'C008', 'P007', 'S04', 2, 119.99, 0.0000),
('SA013', '2026-02-02', 'C005', 'P005', 'S01', 4, 89.99, 0.0000),
('SA014', '2026-02-03', 'C006', 'P002', 'S03', 6, 49.99, 0.0000),
('SA015', '2026-02-05', 'C001', 'P001', 'S02', 9, 79.99, 0.0500),
('SA016', '2026-02-08', 'C004', 'P008', 'S04', 10, 29.99, 0.0000),
('SA017', '2026-02-10', 'C002', 'P004', 'S01', 1, 349.99, 0.1000),
('SA018', '2026-02-12', 'C007', 'P006', 'S02', 5, 59.99, 0.0000),
('SA019', '2026-02-15', 'C003', 'P003', 'S03', 2, 199.99, 0.0500),
('SA020', '2026-02-18', 'C008', 'P007', 'S04', 3, 119.99, 0.0000);

-- Dimensions: surrogate keys are assigned in code order for the sample.
-- In production, use a sequence or a hash of the business key.
USE SCHEMA DW;

INSERT INTO DIM_CUSTOMER (customer_key, customer_code, customer_name, region, segment)
SELECT ROW_NUMBER() OVER (ORDER BY customer_code), customer_code, customer_name, region, segment
FROM STG.STG_CUSTOMER
WHERE customer_code NOT IN (SELECT customer_code FROM DIM_CUSTOMER);

INSERT INTO DIM_PRODUCT (product_key, product_code, product_name, category, list_price)
SELECT ROW_NUMBER() OVER (ORDER BY product_code), product_code, product_name, category, list_price
FROM STG.STG_PRODUCT
WHERE product_code NOT IN (SELECT product_code FROM DIM_PRODUCT);

INSERT INTO DIM_STORE (store_key, store_code, store_name, region)
SELECT ROW_NUMBER() OVER (ORDER BY store_code), store_code, store_name, region
FROM STG.STG_STORE
WHERE store_code NOT IN (SELECT store_code FROM DIM_STORE);

-- Fact: delete the sample sale IDs first, then insert.
DELETE FROM FACT_SALES
WHERE sale_id IN (SELECT sale_id FROM STG.STG_SALES);

INSERT INTO FACT_SALES (
    sale_id, date_key, customer_key, product_key, store_key,
    quantity, unit_price, discount_pct, revenue
)
SELECT
    s.sale_id,
    TO_NUMBER(TO_CHAR(s.sale_date, 'YYYYMMDD')) AS date_key,
    c.customer_key,
    p.product_key,
    st.store_key,
    s.quantity,
    s.unit_price,
    s.discount_pct,
    ROUND(s.quantity * s.unit_price * (1 - s.discount_pct), 2) AS revenue
FROM STG.STG_SALES s
JOIN DIM_CUSTOMER c ON c.customer_code = s.customer_code
JOIN DIM_PRODUCT p ON p.product_code = s.product_code
JOIN DIM_STORE st ON st.store_code = s.store_code;
