-- Incremental DQ checks (V1.8.0): end-to-end test on DQ_SAMPLE.TEST_DATA (dataset 8011).
-- Prerequisites: V1.8.0 + procedures + handlers deployed, and demo/07_sample_library_setup.sql run
-- (creates TEST_DATA, dataset 8011, rules 80111 EMAIL not null and 80112 SCORE 0-100).
-- Run step by step and compare with the "Expect" comments. Re-runnable: step 0 resets everything.
-- Timestamps are fixed (2026-03-01 ...) so every window and count is predictable.

USE ROLE DWHBI_DEVELOPER;
USE WAREHOUSE DWHBI_DEVELOPER_WH;
USE SCHEMA DQ_FRAMEWORK.METADATA;

-- ── 0. Reset: original 100 sample rows, no watermark, no run history for 8011 ─────────────────
DELETE FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA WHERE ROW_ID >= 9000;
DELETE FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA WHERE CREATED_AT = '2026-03-01 12:00:00';  -- step 10 copy of an old key
DELETE FROM DQ_DATASET_WATERMARK WHERE DATASET_ID = 8011;
DELETE FROM DQ_RULE_RESULTS      WHERE DATASET_ID = 8011;
DELETE FROM DQ_DATASET_RUN_LOG   WHERE DATASET_ID = 8011;
DELETE FROM DQ_RULE_CONFIG       WHERE RULE_CONFIG_ID IN (80115, 80116, 80117);

-- Table-level rule: row count 1..1,000,000 (CHECK_LEVEL TABLE -> whole table even in incremental runs)
INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80115, 3, 8011, 'expect_table_row_count_to_be_between', 'expect_table_row_count_to_be_between',
       '{"min_value": 1, "max_value": 1000000}', 'VOLUME', NULL, 'Table is not empty',
       'ROW_COUNT_RANGE', 'LOW', 'SQL', TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();

-- Incremental on CREATED_AT, no look-back yet, no periodic full run
UPDATE DQ_DATASET SET IS_INCREMENTAL = TRUE, INCR_DATE_COLUMN_1 = 'CREATED_AT',
                      INCR_LOOKBACK_MINUTES = 0, FULL_RUN_EVERY_DAYS = NULL
WHERE DATASET_ID = 8011;

-- The sample has a future-dated CREATED_AT (9999-12-31 sentinel). The window end is capped at the current time,
-- so BASE_MAX is the latest non-future value and the sentinel row is only checked by FULL runs.
SELECT COUNT(*) AS BASE_ROWS,
       MAX(IFF(CREATED_AT <= CURRENT_TIMESTAMP()::TIMESTAMP_NTZ, CREATED_AT, NULL)) AS BASE_MAX,
       COUNT_IF(CREATED_AT > CURRENT_TIMESTAMP()::TIMESTAMP_NTZ) AS FUTURE_ROWS
FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA;

-- Helper queries used after every run
-- (a) last run:
--   SELECT DATASET_RUN_ID, RUN_STATUS, RUN_MODE, WINDOW_START, WINDOW_END, ROWS_IN_WINDOW, RULES_SKIPPED,
--          EVALUATED_EXPECTATIONS, MAX_VALIDATED_TIMESTAMP
--   FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8011 ORDER BY DATASET_RUN_ID DESC LIMIT 1;
-- (b) rule results of the last run:
--   SELECT RULE_CONFIG_ID, RUN_MODE, NO_NEW_ROWS, IS_SUCCESS, ELEMENT_COUNT, UNEXPECTED_COUNT
--   FROM DQ_RULE_RESULTS WHERE DATASET_RUN_ID = (SELECT MAX(DATASET_RUN_ID) FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8011)
--   ORDER BY RULE_CONFIG_ID;
-- (c) watermark:
--   SELECT * FROM DQ_DATASET_WATERMARK WHERE DATASET_ID = 8011;

-- ── 1. First run: no watermark -> FULL over all rows, sets the watermark ─────────────────────
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (a): RUN_MODE = FULL, MAX_VALIDATED_TIMESTAMP = BASE_MAX
-- Expect (b): all rules RUN_MODE = FULL, ELEMENT_COUNT = BASE_ROWS
-- Expect (c): WATERMARK_VALUE = BASE_MAX, LAST_RUN_MODE = FULL, LAST_FULL_RUN_AT set

-- ── 2. Five new rows (2 bad: one NULL email, one SCORE 150) -> INCREMENTAL, 5 rows checked ───
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA (ROW_ID, USER_ID, STATUS, SCORE, CREATED_AT, EMAIL, ISSUES, START_VAL, END_VAL) VALUES
    (9001, 9001, 'Active', 50,  '2026-03-01 10:00:00', 'n1@test.com', NULL, 1, 2),
    (9002, 9002, 'Active', 60,  '2026-03-01 10:00:00', NULL,          NULL, 1, 2),
    (9003, 9003, 'Active', 150, '2026-03-01 10:00:00', 'n3@test.com', NULL, 1, 2),
    (9004, 9004, 'Active', 70,  '2026-03-01 10:00:00', 'n4@test.com', NULL, 1, 2),
    (9005, 9005, 'Active', 80,  '2026-03-01 10:00:00', 'n5@test.com', NULL, 1, 2);
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (a): RUN_MODE = INCREMENTAL, WINDOW_START = BASE_MAX, WINDOW_END = 2026-03-01 10:00, ROWS_IN_WINDOW = 5
-- Expect (b): 80111 INCREMENTAL ELEMENT_COUNT 5 UNEXPECTED 1 FAIL
--             80112 INCREMENTAL ELEMENT_COUNT 5 UNEXPECTED 1 FAIL
--             80115 FULL (whole table, BASE_ROWS + 5) PASS
-- Expect (c): WATERMARK_VALUE = 2026-03-01 10:00 (rule failures still advance it)
SELECT ROW_ID, RULE_CONFIG_ID FROM DQ_FRAMEWORK.DQ_ERRORS.TEST_DATA_DQ_FAILURE
WHERE DATASET_RUN_ID = (SELECT MAX(DATASET_RUN_ID) FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8011);
-- Expect: only rows 9002 (80111) and 9003 (80112) - no older rows re-captured

-- ── 3. No new rows -> row-level rules recorded as NO_NEW_ROWS, watermark unchanged ───────────
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (a): RUN_MODE = INCREMENTAL, ROWS_IN_WINDOW = 0, RULES_SKIPPED = 2, RUN_STATUS = SUCCESS
-- Expect (b): 80111/80112 NO_NEW_ROWS = TRUE, ELEMENT_COUNT 0, IS_SUCCESS TRUE; 80115 FULL PASS
-- Expect (c): WATERMARK_VALUE still 2026-03-01 10:00

-- ── 4. Late-arriving row inside the look-back is picked up ───────────────────────────────────
UPDATE DQ_DATASET SET INCR_LOOKBACK_MINUTES = 120 WHERE DATASET_ID = 8011;
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA (ROW_ID, USER_ID, STATUS, SCORE, CREATED_AT, EMAIL, ISSUES, START_VAL, END_VAL) VALUES
    (9006, 9006, 'Active', 40, '2026-03-01 09:00:00', NULL, NULL, 1, 2);   -- late, and bad (NULL email)
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (a): WINDOW_START = 2026-03-01 08:00, WINDOW_END = 2026-03-01 10:00, ROWS_IN_WINDOW = 6
--             (the late row + the five 10:00 rows re-checked by the look-back)
-- Expect (b): 80111 ELEMENT_COUNT 6 UNEXPECTED 2 (9002 again + 9006)
UPDATE DQ_DATASET SET INCR_LOOKBACK_MINUTES = 0 WHERE DATASET_ID = 8011;

-- ── 5. A run with an execution ERROR does not move the watermark ─────────────────────────────
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA (ROW_ID, USER_ID, STATUS, SCORE, CREATED_AT, EMAIL, ISSUES, START_VAL, END_VAL) VALUES
    (9007, 9007, 'Active', 90, '2026-03-01 11:00:00', 'n7@test.com', NULL, 1, 2);
INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80116, 2, 8011, 'expect_column_values_to_not_be_null', 'expect_column_values_to_not_be_null',
       '{"column": "NO_SUCH_COLUMN"}', 'COMPLETENESS', 'NO_SUCH_COLUMN', 'Broken on purpose',
       'EXPECT_COLUMN_VALUES_TO_NOT_BE_NULL', 'LOW', 'SQL', TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect: returns 400; (a) RUN_STATUS = ERROR, WINDOW_END = 2026-03-01 11:00
-- Expect (c): WATERMARK_VALUE still 2026-03-01 10:00
SELECT STEP_NAME, STATUS, LOG_MESSAGE FROM DQ_RULE_AUDIT_LOG
WHERE DATASET_RUN_ID = (SELECT MAX(DATASET_RUN_ID) FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8011)
  AND STEP_NAME IN ('INCREMENTAL_WINDOW', 'WATERMARK_UPDATE');
-- Expect: WATERMARK_UPDATE SKIPPED "Run ended in ERROR: watermark not moved"

UPDATE DQ_RULE_CONFIG SET IS_ACTIVE = FALSE WHERE RULE_CONFIG_ID = 80116;
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (a): window (10:00, 11:00], ROWS_IN_WINDOW = 1 (row 9007 was not skipped); (c) watermark 11:00

-- ── 6. Selective run re-checks the last window and never moves the watermark ─────────────────
CALL EXECUTE_DQ_RULES_MASTER(8011, 2, '80111');
-- Expect (a): RUN_SCOPE = SELECTIVE, RUN_MODE = INCREMENTAL, same window as step 5b; (c) unchanged

-- ── 7. Forced FULL run: whole table, watermark reset to the table maximum ────────────────────
CALL EXECUTE_DQ_RULES_MASTER(8011, 2, NULL, 'FULL');
-- Expect (a): RUN_MODE = FULL; (b) 80111 ELEMENT_COUNT = BASE_ROWS + 7, UNEXPECTED includes 9002 and 9006
-- Expect (c): WATERMARK_VALUE = 2026-03-01 11:00, LAST_RUN_MODE = FULL, LAST_FULL_RUN_AT updated

-- ── 8. Project run passes the mode through ───────────────────────────────────────────────────
CALL EXECUTE_DQ_RULES_PROJECT(801, 2, 'AUTO');
-- Expect: dataset 8011 runs INCREMENTAL with ROWS_IN_WINDOW = 0 (nothing new since step 7)

-- ── 9. Cumulative view: totals of incremental results since each rule's last full run ────────
SELECT * FROM VW_DQ_RULE_RESULTS_CUMULATIVE WHERE DATASET_ID = 8011 ORDER BY RULE_CONFIG_ID;
-- Expect: LAST_FULL_RUN_ID = the step 7 run; INCREMENTAL_RUNS counts only runs after it

-- ── 10. Uniqueness in incremental runs (V1.9.2): NEW_VS_ALL vs INCREMENTAL vs FULL ─────────────
-- Rule 80117: ROW_ID unique, default scope -> NEW_VS_ALL in incremental runs.
INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80117, 24, 8011, 'expect_column_values_to_be_unique', 'expect_column_values_to_be_unique',
       '{"column": "ROW_ID"}', 'UNIQUENESS', 'ROW_ID', 'ROW_ID is unique',
       'UNIQUENESS_CHECK', 'HIGH', 'SQL', TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();
SET OLD_ID = (SELECT MIN(ROW_ID) FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA WHERE ROW_ID < 9000);
INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA (ROW_ID, USER_ID, STATUS, SCORE, CREATED_AT, EMAIL, ISSUES, START_VAL, END_VAL)
SELECT column1, column1, 'Active', 50, column2::TIMESTAMP_NTZ, 'u@test.com', NULL, 1, 2 FROM VALUES
    (9100, '2026-02-01 00:00:00'), (9100, '2026-02-01 00:00:00'),   -- old-only duplicate (before the watermark)
    ($OLD_ID, '2026-03-01 12:00:00'),                                -- new row duplicating an old key
    (9101, '2026-03-01 12:00:00'), (9101, '2026-03-01 12:00:00');   -- two new rows with the same key
-- Step 0 removes these again: 9100/9101 by ROW_ID, the $OLD_ID copy by its CREATED_AT.

-- 10a. Default scope (NEW_VS_ALL): window (11:00, 12:00] has 3 rows
CALL EXECUTE_DQ_RULES_MASTER(8011, 2);
-- Expect (b): 80117 RUN_MODE INCREMENTAL, ELEMENT_COUNT 3, UNEXPECTED_COUNT 3, FAIL
--             DETAILS:uniqueness_scope = 'NEW_VS_ALL'
SELECT ROW_ID, CREATED_AT FROM DQ_FRAMEWORK.DQ_ERRORS.TEST_DATA_DQ_FAILURE
WHERE RULE_CONFIG_ID = 80117 ORDER BY DATASET_RUN_ID DESC, ROW_ID LIMIT 10;
-- Expect: $OLD_ID (old copy + new copy) and 9101 twice. 9100 (old-only) is not reported.

-- 10b. Window only (INCREMENTAL): selective re-check of the same window
UPDATE DQ_RULE_CONFIG SET INCR_SCOPE = 'INCREMENTAL' WHERE RULE_CONFIG_ID = 80117;
CALL EXECUTE_DQ_RULES_MASTER(8011, 2, '80117');
-- Expect (b): 80117 ELEMENT_COUNT 3, UNEXPECTED_COUNT 2 (only the 9101 pair; the new-vs-old duplicate is missed)

-- 10c. Forced FULL run reports every duplicate, including the old-only pair
UPDATE DQ_RULE_CONFIG SET INCR_SCOPE = NULL WHERE RULE_CONFIG_ID = 80117;
CALL EXECUTE_DQ_RULES_MASTER(8011, 2, NULL, 'FULL');
-- Expect (b): 80117 RUN_MODE FULL, UNEXPECTED_COUNT >= 6 ($OLD_ID x2, 9100 x2, 9101 x2, plus any duplicates
--             already in the sample), DETAILS:uniqueness_scope = 'FULL'

-- ── Cleanup (optional): back to the plain demo/07 state ──────────────────────────────────────
-- DELETE FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA WHERE ROW_ID >= 9000;
-- DELETE FROM DQ_RULE_CONFIG WHERE RULE_CONFIG_ID IN (80115, 80116, 80117);
-- DELETE FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA WHERE CREATED_AT = '2026-03-01 12:00:00';
-- DELETE FROM DQ_DATASET_WATERMARK WHERE DATASET_ID = 8011;
-- UPDATE DQ_DATASET SET IS_INCREMENTAL = NULL, INCR_DATE_COLUMN_1 = NULL, INCR_LOOKBACK_MINUTES = NULL WHERE DATASET_ID = 8011;
