
-- ═══29-Nov 10:00 - source files land in CORE (correct) ═══
INSERT INTO PRISM_MDM_DEMO.CORE.MDM_PRODUCT (PRODUCT_MDM_ID, BRAND_NAME, MARKET_NAME, UNITS_PER_PACKAGE, INSERT_DATE_TIME) VALUES
    ('P006', 'FORTIVA', 'EU', 18, '2026-11-29 10:00:00'),   -- UPDATE: pack size 15 -> 18
    ('P007', 'GALVEX',  'US', 25, '2026-11-29 10:00:00');   -- INSERT: new product

-- ═══ 29-Nov 13:00 - CONFORMED ETL runs (with defects) ═══
-- SCD2 product: new versions inserted correctly ...
INSERT INTO PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER VALUES
    (9,  'P006', 'FORTIVA', 'EU', 18, 'Y', '2026-11-29 13:00:00', '2026-11-29 13:00:00'),
    (10, 'P007', 'GALVEX',  'US', 25, 'Y', '2026-11-29 13:00:00', '2026-11-29 13:00:00');

    
-- DEFECT: the expire step was skipped -> old P006 version (15) is still active (two active versions)
-- Fix
UPDATE PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER
   SET UPDATE_DATE_TIME = '2026-11-29 13:00:00' ,IS_ACTIVE ='N'
 WHERE PRODUCT_MDM_ID = 'P006' AND UNITS_PER_PACKAGE = 15;







-- SCD recon demo, scenario A (FAIL): new day's load flows CORE -> CONFORMED, but the CONFORMED ETL has bugs
-- Run after 01_demo_data_pass.sql (PASS baseline). Run 01 again afterwards to reset.
--

-- INSERT INTO PRISM_MDM_DEMO.CORE.MDM_CUSTOMER (CUSTOMER_MDM_ID, CUSTOMER_NAME, CITY, INSERT_DATE_TIME) VALUES
--     ('C001', 'Northwind Pharmacy', 'Providence', '2026-11-29 09:00:00'),  -- UPDATE: relocated
--     ('C006', 'Oakridge Medical',   'Phoenix',    '2026-11-29 09:00:00');  -- INSERT: new customer




















-- -- SCD1 customer: C001 overwritten in place correctly ...
-- UPDATE PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER
--    SET CITY = 'Providence', UPDATE_DATE_TIME = '2026-11-29 12:00:00'
--  WHERE CUSTOMER_MDM_ID = 'C001';
-- -- ... DEFECT: the job retried and inserted the new customer C006 twice
-- INSERT INTO PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER VALUES
--     ('C006', 'Oakridge Medical', 'Phoenix', '2026-11-29 12:00:00', '2026-11-29 12:00:00'),
--     ('C006', 'Oakridge Medical', 'Phoenix', '2026-11-29 12:00:00', '2026-11-29 12:00:00');
