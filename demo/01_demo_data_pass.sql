-- SCD recon demo, step 1: PRISM-style CORE/CONFORMED tables with a PASS baseline
-- SCD2: CORE.MDM_PRODUCT -> CONFORMED.PRODUCT_MASTER   (keys: PRODUCT_MDM_ID, BRAND_NAME, MARKET_NAME, UNITS_PER_PACKAGE)
-- SCD1: CORE.MDM_CUSTOMER -> CONFORMED.CUSTOMER_MASTER (keys: CUSTOMER_MDM_ID, CUSTOMER_NAME, CITY)
CREATE DATABASE IF NOT EXISTS PRISM_MDM_DEMO;
CREATE SCHEMA IF NOT EXISTS PRISM_MDM_DEMO.CORE;
CREATE SCHEMA IF NOT EXISTS PRISM_MDM_DEMO.CONFORMED;

-- ───────────────────────────── SCD2: PRODUCT ─────────────────────────────
CREATE OR REPLACE TABLE PRISM_MDM_DEMO.CORE.MDM_PRODUCT (
    PRODUCT_MDM_ID     VARCHAR(20),
    BRAND_NAME         VARCHAR(50),
    MARKET_NAME        VARCHAR(20),
    UNITS_PER_PACKAGE  NUMBER,
    INSERT_DATE_TIME   TIMESTAMP_NTZ
);

CREATE OR REPLACE TABLE PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER (
    PRODUCT_SK         NUMBER,
    PRODUCT_MDM_ID     VARCHAR(20),
    BRAND_NAME         VARCHAR(50),
    MARKET_NAME        VARCHAR(20),
    UNITS_PER_PACKAGE  NUMBER,
    IS_ACTIVE          VARCHAR(1),
    INSERT_DATE_TIME   TIMESTAMP_NTZ,
    UPDATE_DATE_TIME   TIMESTAMP_NTZ
);

-- CORE: load 1 (27-Nov) and load 2 (28-Nov, latest). Insert/update only - no discontinue concept.
INSERT INTO PRISM_MDM_DEMO.CORE.MDM_PRODUCT VALUES
    ('P001', 'AVENTRA',  'US',   12, '2026-11-27 10:00:00'),
    ('P002', 'BRIXOL',   'US',   20, '2026-11-27 10:00:00'),
    ('P004', 'DUOVEX',   'EU',    5, '2026-11-27 10:00:00'),
    ('P005', 'ELIQON',   'APAC',  8, '2026-11-27 10:00:00'),
    ('P006', 'FORTIVA',  'EU',   15, '2026-11-27 10:00:00'),
    -- latest load
    ('P001', 'AVENTRA',  'US',   10, '2026-11-28 10:00:00'),   -- UPDATE: pack size 12 -> 10
    ('P002', 'BRIXOL',   'US',   20, '2026-11-28 10:00:00'),   -- resend, no change
    ('P003', 'CALDERA',  'EU',   30, '2026-11-28 10:00:00');   -- INSERT: new product

-- CONFORMED: SCD2 load ran 3 hrs after core (28-Nov 13:00). Expired rows are stamped with the load time.
INSERT INTO PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER VALUES
    -- untouched by the latest load (still active from 27-Nov)
    (4, 'P004', 'DUOVEX',  'EU',    5, 'Y', '2026-11-27 13:00:00', '2026-11-27 13:00:00'),
    (5, 'P005', 'ELIQON',  'APAC',  8, 'Y', '2026-11-27 13:00:00', '2026-11-27 13:00:00'),
    (6, 'P006', 'FORTIVA', 'EU',   15, 'Y', '2026-11-27 13:00:00', '2026-11-27 13:00:00'),
    -- latest load: P001 old version expired, new version inserted
    (1, 'P001', 'AVENTRA', 'US',   12, 'N', '2026-11-27 13:00:00', '2026-11-28 13:00:00'),
    (7, 'P001', 'AVENTRA', 'US',   10, 'Y', '2026-11-28 13:00:00', '2026-11-28 13:00:00'),
    -- latest load: P002 resend touched, P003 inserted
    (2, 'P002', 'BRIXOL',  'US',   20, 'Y', '2026-11-27 13:00:00', '2026-11-28 13:00:00'),
    (8, 'P003', 'CALDERA', 'EU',   30, 'Y', '2026-11-28 13:00:00', '2026-11-28 13:00:00');
























-- -- ───────────────────────────── SCD1: CUSTOMER ─────────────────────────────
-- CREATE OR REPLACE TABLE PRISM_MDM_DEMO.CORE.MDM_CUSTOMER (
--     CUSTOMER_MDM_ID    VARCHAR(20),
--     CUSTOMER_NAME      VARCHAR(100),
--     CITY               VARCHAR(50),
--     INSERT_DATE_TIME   TIMESTAMP_NTZ
-- );

-- CREATE OR REPLACE TABLE PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER (
--     CUSTOMER_MDM_ID    VARCHAR(20),
--     CUSTOMER_NAME      VARCHAR(100),
--     CITY               VARCHAR(50),
--     INSERT_DATE_TIME   TIMESTAMP_NTZ,
--     UPDATE_DATE_TIME   TIMESTAMP_NTZ
-- );

-- INSERT INTO PRISM_MDM_DEMO.CORE.MDM_CUSTOMER VALUES
--     ('C001', 'Northwind Pharmacy', 'Boston',  '2026-11-27 09:00:00'),
--     ('C002', 'Lakeside Clinic',    'Chicago', '2026-11-27 09:00:00'),
--     ('C003', 'Harbor Health',      'Seattle', '2026-11-27 09:00:00'),
--     -- latest load: C002 relocated, C004 new, C005 new
--     ('C002', 'Lakeside Clinic',    'Denver',  '2026-11-28 09:00:00'),
--     ('C004', 'Summit Care',        'Austin',  '2026-11-28 09:00:00'),
--     ('C005', 'Riverbend Rx',       'Miami',   '2026-11-28 09:00:00');

-- -- SCD1 conformed: overwrite in place, UPDATE_DATE_TIME stamped by the latest load
-- INSERT INTO PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER VALUES
--     ('C001', 'Northwind Pharmacy', 'Boston',  '2026-11-27 12:00:00', '2026-11-27 12:00:00'),
--     ('C003', 'Harbor Health',      'Seattle', '2026-11-27 12:00:00', '2026-11-27 12:00:00'),
--     ('C002', 'Lakeside Clinic',    'Denver',  '2026-11-27 12:00:00', '2026-11-28 12:00:00'),
--     ('C004', 'Summit Care',        'Austin',  '2026-11-28 12:00:00', '2026-11-28 12:00:00'),
--     ('C005', 'Riverbend Rx',       'Miami',   '2026-11-28 12:00:00', '2026-11-28 12:00:00');

-- ───────────────────────────── Descriptions (used by the AI rule recommender) ─────────────────────────────
COMMENT ON TABLE PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER IS 'Conformed SCD2 product master fed from CORE.MDM_PRODUCT';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER.PRODUCT_MDM_ID IS 'MDM product identifier: the letter P followed by 3 digits';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER.MARKET_NAME IS 'Sales market; one of US, EU or APAC';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER.UNITS_PER_PACKAGE IS 'Units in one package; a whole number between 1 and 100';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER.IS_ACTIVE IS 'Y for the current version, N for expired versions';
COMMENT ON TABLE PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER IS 'Conformed SCD1 customer master fed from CORE.MDM_CUSTOMER';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER.CUSTOMER_MDM_ID IS 'MDM customer identifier: the letter C followed by 3 digits';
COMMENT ON COLUMN PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER.CITY IS 'US city of the customer site';
