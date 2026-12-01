-- Snowflake Data Warehouse — 02 Dimensions and fact table
-- Grain of FACT_SALES: one product sold on one sale, in one store,
-- to one customer, on one date.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS DW;
USE SCHEMA DW;

CREATE OR REPLACE TABLE DIM_DATE (
    date_key INT NOT NULL PRIMARY KEY,
    full_date DATE NOT NULL,
    year_num INT NOT NULL,
    month_num INT NOT NULL,
    month_name VARCHAR(20) NOT NULL,
    day_num INT NOT NULL,
    quarter_num INT NOT NULL
);

CREATE OR REPLACE TABLE DIM_CUSTOMER (
    customer_key INT NOT NULL PRIMARY KEY,
    customer_code VARCHAR(20) NOT NULL UNIQUE,
    customer_name VARCHAR(100) NOT NULL,
    region VARCHAR(50),
    segment VARCHAR(50)
);

CREATE OR REPLACE TABLE DIM_PRODUCT (
    product_key INT NOT NULL PRIMARY KEY,
    product_code VARCHAR(20) NOT NULL UNIQUE,
    product_name VARCHAR(100) NOT NULL,
    category VARCHAR(50),
    list_price NUMBER(10, 2)
);

CREATE OR REPLACE TABLE DIM_STORE (
    store_key INT NOT NULL PRIMARY KEY,
    store_code VARCHAR(20) NOT NULL UNIQUE,
    store_name VARCHAR(100) NOT NULL,
    region VARCHAR(50)
);

CREATE OR REPLACE TABLE FACT_SALES (
    sale_id VARCHAR(20) NOT NULL,
    date_key INT NOT NULL,
    customer_key INT NOT NULL,
    product_key INT NOT NULL,
    store_key INT NOT NULL,
    quantity NUMBER(10, 0) NOT NULL,
    unit_price NUMBER(10, 2) NOT NULL,
    discount_pct NUMBER(5, 4) NOT NULL DEFAULT 0,
    revenue NUMBER(12, 2) NOT NULL,
    PRIMARY KEY (sale_id, product_key)
);

-- Date dimension for 2026. In Snowflake this uses a generator; in a
-- standard-SQL database, replace GENERATOR with a recursive date list.
INSERT INTO DIM_DATE (date_key, full_date, year_num, month_num, month_name, day_num, quarter_num)
SELECT
    TO_NUMBER(TO_CHAR(d, 'YYYYMMDD')) AS date_key,
    d AS full_date,
    YEAR(d) AS year_num,
    MONTH(d) AS month_num,
    MONTHNAME(d) AS month_name,
    DAY(d) AS day_num,
    QUARTER(d) AS quarter_num
FROM (
    SELECT DATEADD(DAY, SEQ4(), DATE '2026-01-01') AS d
    FROM TABLE(GENERATOR(ROWCOUNT => 365))
) AS dates;
