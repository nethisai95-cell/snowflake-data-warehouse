-- Snowflake Data Warehouse — 01 Staging tables
-- Run in a development database. Edit the database / schema names if needed.
-- Staging keeps source values as loaded; no business rules are applied here.

USE DATABASE RETAIL_DW_DEV;
CREATE SCHEMA IF NOT EXISTS STG;
USE SCHEMA STG;

CREATE OR REPLACE TABLE STG_CUSTOMER (
    customer_code VARCHAR(20) NOT NULL,
    customer_name VARCHAR(100) NOT NULL,
    region VARCHAR(50),
    segment VARCHAR(50),
    loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG_PRODUCT (
    product_code VARCHAR(20) NOT NULL,
    product_name VARCHAR(100) NOT NULL,
    category VARCHAR(50),
    list_price NUMBER(10, 2),
    loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG_STORE (
    store_code VARCHAR(20) NOT NULL,
    store_name VARCHAR(100) NOT NULL,
    region VARCHAR(50),
    loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG_SALES (
    sale_id VARCHAR(20) NOT NULL,
    sale_date DATE NOT NULL,
    customer_code VARCHAR(20),
    product_code VARCHAR(20),
    store_code VARCHAR(20),
    quantity NUMBER(10, 0),
    unit_price NUMBER(10, 2),
    discount_pct NUMBER(5, 4),
    loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
