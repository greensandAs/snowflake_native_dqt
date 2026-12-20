-- Referential integrity (INTEGRITY dimension): end-to-end test of expect_column_values_to_exist_in_parent_table
-- on dataset 8031 (child RI_ORDERS -> parent RI_CUSTOMER).
-- Prerequisites: seed V1.1.0 and SP_DQ_CHECK_ENGINE deployed, and demo/07_sample_library_setup.sql run
-- (creates schema DQ_SAMPLE and project 801). Run step by step and compare with the "Expect" comments.
-- Re-runnable: step 0 resets everything this script creates.

USE ROLE DWHBI_DEVELOPER;
USE WAREHOUSE DWHBI_DEVELOPER_WH;
USE SCHEMA DQ_FRAMEWORK.METADATA;

-- ── 0. Reset: parent, child, dataset 8031 ────────────────────────────────────────────────────
DROP VIEW  IF EXISTS DQ_FRAMEWORK.DQ_ERRORS.RI_ORDERS_DQ_FAILURE;
DROP TABLE IF EXISTS DQ_FRAMEWORK.DQ_ERRORS.RI_ORDERS_DQ_FAILURE;
DELETE FROM DQ_SCHEMA_DRIFT_LOG        WHERE DATASET_ID = 8031;
DELETE FROM DQ_DATASET_SCHEMA_BASELINE WHERE DATASET_ID = 8031;
DELETE FROM DQ_FAILED_ROW_KEYS         WHERE RULE_CONFIG_ID BETWEEN 80311 AND 80319;
DELETE FROM DQ_RULE_RESULTS            WHERE DATASET_ID = 8031;
DELETE FROM DQ_DATASET_RUN_LOG         WHERE DATASET_ID = 8031;
DELETE FROM DQ_RULE_CONFIG             WHERE DATASET_ID = 8031;
DELETE FROM DQ_DATASET                 WHERE DATASET_ID = 8031;

-- Parent: customer 4 exists but is not current; customer 2 appears twice (SCD2 history)
CREATE OR REPLACE TABLE DQ_FRAMEWORK.DQ_SAMPLE.RI_CUSTOMER (CUST_ID NUMBER(38, 0), NAME VARCHAR, IS_CURRENT BOOLEAN);
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.RI_CUSTOMER VALUES
    (1, 'Asha', TRUE), (2, 'Ben', FALSE), (2, 'Ben', TRUE), (3, 'Chen', TRUE), (4, 'Dana', FALSE), (5, 'Eli', TRUE),
    (NULL, 'Unknown', TRUE);

-- Child: 10 orders, 2 with no customer, 2 orphans (98, 99), 1 pointing at the non-current customer 4
CREATE OR REPLACE TABLE DQ_FRAMEWORK.DQ_SAMPLE.RI_ORDERS (ORDER_ID NUMBER(38, 0), CUSTOMER_ID NUMBER(38, 0), AMOUNT NUMBER(10, 2));
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.RI_ORDERS VALUES
    (1, 1, 10), (2, 1, 20), (3, 2, 30), (4, 3, 40), (5, 4, 50),
    (6, 99, 60), (7, 98, 70), (8, NULL, 80), (9, NULL, 90), (10, 5, 100);

INSERT INTO DQ_DATASET (DATASET_ID, PROJECT_ID, PROJECT_NAME, DATASET_TYPE, DATASET_NAME, DATABASE_NAME, SCHEMA_NAME,
                        TABLE_NAME, PRIMARY_KEY_COLUMNS, DATASET_DESCRIPTION, CREATED_BY, CREATED_TIMESTAMP)
SELECT 8031, 801, 'SAMPLE_DQ', 'TABLE', 'RI_ORDERS', 'DQ_FRAMEWORK', 'DQ_SAMPLE', 'RI_ORDERS',
       '{"primary_key": ["ORDER_ID"]}', 'Referential integrity test: orders -> customers', CURRENT_USER(), CURRENT_TIMESTAMP();

-- 80311: parent in the same schema, typed in lower case (resolved like an unquoted identifier)
-- 80312: same, only current customers (parent_filter)
-- 80313: fully qualified parent, mostly 0.7
INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80311, 28, 8031, 'expect_column_values_to_exist_in_parent_table', 'expect_column_values_to_exist_in_parent_table',
       '{"column": "CUSTOMER_ID", "parent_table": "ri_customer", "parent_field": "cust_id"}',
       'INTEGRITY', 'CUSTOMER_ID', 'Every order customer exists', 'REFERENTIAL_INTEGRITY_CHECK', 'HIGH', 'SQL',
       TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP()
UNION ALL
SELECT 80312, 28, 8031, 'expect_column_values_to_exist_in_parent_table', 'expect_column_values_to_exist_in_parent_table',
       '{"column": "CUSTOMER_ID", "parent_table": "RI_CUSTOMER", "parent_field": "CUST_ID", "parent_filter": "IS_CURRENT = TRUE"}',
       'INTEGRITY', 'CUSTOMER_ID', 'Every order customer is a current customer', 'REFERENTIAL_INTEGRITY_CHECK', 'HIGH', 'SQL',
       TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP()
UNION ALL
SELECT 80313, 28, 8031, 'expect_column_values_to_exist_in_parent_table', 'expect_column_values_to_exist_in_parent_table',
       '{"column": "CUSTOMER_ID", "parent_table": "DQ_FRAMEWORK.DQ_SAMPLE.RI_CUSTOMER", "parent_field": "CUST_ID", "mostly": 0.7}',
       'INTEGRITY', 'CUSTOMER_ID', 'At least 70% of order customers exist', 'REFERENTIAL_INTEGRITY_CHECK', 'LOW', 'SQL',
       TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();

-- ── 1. Run ───────────────────────────────────────────────────────────────────────────────────
CALL EXECUTE_DQ_RULES_MASTER(8031, 2);
-- Expect: 300 (80311 and 80312 fail)

SELECT RULE_CONFIG_ID, IS_SUCCESS, ELEMENT_COUNT, MISSING_COUNT, UNEXPECTED_COUNT,
       ROUND(UNEXPECTED_PERCENT, 1) AS PCT, PARTIAL_UNEXPECTED_COUNTS, DIMENSION
FROM DQ_RULE_RESULTS WHERE DATASET_ID = 8031
QUALIFY ROW_NUMBER() OVER (PARTITION BY RULE_CONFIG_ID ORDER BY RUN_TIMESTAMP DESC) = 1
ORDER BY RULE_CONFIG_ID;
-- Expect (percent is of the 8 non-null values; NULL customers are MISSING, not failures):
--   80311  FALSE  10  2  2  25.0  {"98": 1, "99": 1}            INTEGRITY
--   80312  FALSE  10  2  3  37.5  {"4": 1, "98": 1, "99": 1}    INTEGRITY
--   80313  TRUE   10  2  2  25.0  (25% <= 30% allowed by mostly 0.7)

-- ── 2. Orphan rows and keys ──────────────────────────────────────────────────────────────────
SELECT RULE_CONFIG_ID, ORDER_ID, CUSTOMER_ID FROM DQ_FRAMEWORK.DQ_ERRORS.RI_ORDERS_DQ_FAILURE ORDER BY 1, 2;
-- Expect: 80311 -> orders 6, 7; 80312 -> orders 5, 6, 7; 80313 -> orders 6, 7 (captured although the rule passed)
SELECT RULE_CONFIG_ID, FAILED_KEY FROM DQ_FAILED_ROW_KEYS
WHERE RULE_CONFIG_ID BETWEEN 80311 AND 80313 ORDER BY 1, 2;
-- Expect: the same ORDER_IDs as {"ORDER_ID": n}

-- ── 3. Parent column is not treated as a dataset column by the drift check ───────────────────
CALL SP_CHECK_SCHEMA_DRIFT(8031, FALSE, 'PREFLIGHT', NULL);
-- Expect: no BREAKING change (parent_field CUST_ID is not a column of RI_ORDERS, and is not tracked)

-- ── 4. A broken rule is isolated ─────────────────────────────────────────────────────────────
INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80314, 28, 8031, 'expect_column_values_to_exist_in_parent_table', 'expect_column_values_to_exist_in_parent_table',
       '{"column": "CUSTOMER_ID", "parent_table": "NO_SUCH_TABLE", "parent_field": "CUST_ID"}',
       'INTEGRITY', 'CUSTOMER_ID', 'Broken on purpose', 'REFERENTIAL_INTEGRITY_CHECK', 'LOW', 'SQL',
       TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();
CALL EXECUTE_DQ_RULES_MASTER(8031, 2);
-- Expect: 400 (ERROR takes priority); 80311-80313 have new results as in step 1
SELECT STEP_NAME, STATUS, ERROR_MESSAGE FROM DQ_RULE_AUDIT_LOG
WHERE RULE_CONFIG_ID = 80314 AND STATUS = 'FAILED' ORDER BY START_TIMESTAMP DESC LIMIT 1;
-- Expect: MAIN_QUERY FAILED, "Referential integrity query failed: ... does not exist or not authorized"
UPDATE DQ_RULE_CONFIG SET IS_ACTIVE = FALSE WHERE RULE_CONFIG_ID = 80314;
