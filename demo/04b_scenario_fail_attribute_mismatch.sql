-- SCD recon demo, scenario B (FAIL): the latest CONFORMED load wrote a wrong attribute value
-- Run after 01_demo_data_pass.sql (PASS baseline). Run 01 again afterwards to reset.
-- SCD2: new P001 version stored with market 'UK' instead of 'US'
--       -> ACTIVE_COUNT core 2 vs conformed 3 (FAIL), INACTIVE_COUNT core 1 vs conformed 1 (PASS)
-- SCD1: C004 city truncated -> TOTAL_COUNT core 2 vs conformed 3 (FAIL)
UPDATE PRISM_MDM_DEMO.CONFORMED.PRODUCT_MASTER SET MARKET_NAME = 'UK' WHERE PRODUCT_SK = 7;

UPDATE PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER SET CITY = 'Aust' WHERE CUSTOMER_MDM_ID = 'C004';
