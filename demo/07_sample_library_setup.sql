-- Rule library demo: sample table + 2 rules on it, plus a second table with renamed columns as a REUSE target
-- Co-authored with CoCo
-- Source data: sample_data/test_data.csv (75 rows, deliberately dirty). Idempotent — safe to re-run.
-- Run as DWHBI_DEVELOPER so the objects are owned by the framework owner role.
USE ROLE DWHBI_DEVELOPER;
USE WAREHOUSE DWHBI_DEVELOPER_WH;

CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.DQ_SAMPLE COMMENT = 'Sample data for testing the DQ framework and rule library';

-- ── 1. Source dataset: TEST_DATA (rules are authored here) ─────────────────────
CREATE OR REPLACE TABLE DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA (
    ROW_ID      NUMBER(38, 0),
    USER_ID     NUMBER(38, 0),
    STATUS      VARCHAR,
    SCORE       NUMBER(38, 0),
    CREATED_AT  TIMESTAMP_NTZ(3),
    EMAIL       VARCHAR,
    ISSUES      VARCHAR,
    START_VAL   NUMBER(38, 0),
    END_VAL     NUMBER(38, 0)
);

INSERT INTO DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA
    (ROW_ID, USER_ID, STATUS, SCORE, CREATED_AT, EMAIL, ISSUES, START_VAL, END_VAL)
VALUES
    (1, 101, 'Active', 85, '2026-02-19 08:53:51.368', 'user1@test.com', NULL, 10, 100),
    (2, 102, 'Active', 70, '2026-02-19 08:53:51.368', 'user2@test.com', NULL, 20, 110),
    (3, 103, 'Inactive', 45, '2026-02-19 08:53:51.368', 'user3@test.com', NULL, 30, 120),
    (4, 104, 'Pending', 60, '2026-02-19 08:53:51.368', NULL, NULL, 40, 130),
    (5, 105, 'Active', 92, '2026-02-19 08:53:51.368', 'user5@test.com', NULL, 50, 140),
    (6, 106, 'Active', 88, '2026-02-19 08:53:51.368', 'user6@test.com', NULL, 10, 90),
    (7, 107, 'Inactive', 40, '2026-02-19 08:53:51.368', 'user7@test.com', NULL, 15, 85),
    (8, 108, 'Pending', 55, '2026-02-19 08:53:51.368', 'user8@test.com', NULL, 20, 70),
    (9, 109, 'Active', 77, '2026-02-19 08:53:51.368', 'user9@test.com', NULL, 25, 65),
    (10, 110, 'Active', 81, '2026-02-19 08:53:51.368', 'user10@test.com', NULL, 30, 60),
    (11, 111, 'Active', 75, '2026-02-19 08:53:51.368', 'u11@t.com', NULL, 10, 50),
    (12, 112, 'Inactive', 30, '2026-02-19 08:53:51.368', 'u12@t.com', NULL, 10, 50),
    (13, 113, 'Active', 80, '2026-02-19 08:53:51.368', 'u13@t.com', NULL, 10, 50),
    (14, 114, 'Active', 82, '2026-02-19 08:53:51.368', 'u14@t.com', NULL, 10, 50),
    (15, 115, 'Pending', 50, '2026-02-19 08:53:51.368', 'u15@t.com', NULL, 10, 50),
    (16, 116, 'Active', 88, '2026-02-19 08:53:51.368', 'u16@t.com', NULL, 10, 50),
    (17, 117, 'Active', 90, '2026-02-19 08:53:51.368', 'u17@t.com', NULL, 10, 50),
    (18, 118, 'Inactive', 35, '2026-02-19 08:53:51.368', 'u18@t.com', NULL, 10, 50),
    (19, 119, 'Active', 77, '2026-02-19 08:53:51.368', 'u19@t.com', NULL, 10, 50),
    (20, 120, 'Active', 79, '2026-02-19 08:53:51.368', 'u20@t.com', NULL, 10, 50),
    (21, 121, 'Active', 85, '2026-02-19 08:53:51.368', 'u21@t.com', NULL, 10, 50),
    (22, 122, 'Active', 70, '2026-02-19 08:53:51.368', 'u22@t.com', NULL, 10, 50),
    (23, 123, 'Inactive', 45, '2026-02-19 08:53:51.368', 'u23@t.com', NULL, 10, 50),
    (24, 124, 'Pending', 60, '2026-02-19 08:53:51.368', 'u24@t.com', NULL, 10, 50),
    (25, 125, 'Active', 92, '2026-02-19 08:53:51.368', 'u25@t.com', NULL, 10, 50),
    (26, 126, 'Active', 88, '2026-02-19 08:53:51.368', 'u26@t.com', NULL, 10, 50),
    (27, 127, 'Inactive', 40, '2026-02-19 08:53:51.368', 'u27@t.com', NULL, 10, 50),
    (28, 128, 'Pending', 55, '2026-02-19 08:53:51.368', 'u28@t.com', NULL, 10, 50),
    (29, 129, 'Active', 77, '2026-02-19 08:53:51.368', 'u29@t.com', NULL, 10, 50),
    (30, 130, 'Active', 81, '2026-02-19 08:53:51.368', 'u30@t.com', NULL, 10, 50),
    (31, 131, 'Active', 75, '2026-02-19 08:53:51.368', 'u31@t.com', NULL, 10, 50),
    (32, 132, 'Inactive', 30, '2026-02-19 08:53:51.368', 'u32@t.com', NULL, 10, 50),
    (33, 133, 'Active', 80, '2026-02-19 08:53:51.368', 'u33@t.com', NULL, 10, 50),
    (34, 134, 'Active', 82, '2026-02-19 08:53:51.368', 'u34@t.com', NULL, 10, 50),
    (35, 135, 'Pending', 50, '2026-02-19 08:53:51.368', 'u35@t.com', NULL, 10, 50),
    (36, 136, 'Active', 88, '2026-02-19 08:53:51.368', 'u36@t.com', NULL, 10, 50),
    (37, 137, 'Active', 90, '2026-02-19 08:53:51.368', 'u37@t.com', NULL, 10, 50),
    (38, 138, 'Inactive', 35, '2026-02-19 08:53:51.368', 'u38@t.com', NULL, 10, 50),
    (39, 139, 'Active', 77, '2026-02-19 08:53:51.368', 'u39@t.com', NULL, 10, 50),
    (40, 140, 'Active', 79, '2026-02-19 08:53:51.368', 'u40@t.com', NULL, 10, 50),
    (41, 101, 'Active', 85, '2026-02-19 08:53:51.368', 'dup@test.com', NULL, 10, 50),
    (42, 142, '', 50, '2026-02-19 08:53:51.368', 'null@test.com', NULL, 10, 50),
    (43, 143, '', 50, '2026-02-19 08:53:51.368', 'bad@set.com', NULL, 10, 50),
    (44, 144, '    ', 999, '2026-02-19 08:53:51.368', 'outlier@test.com', NULL, 10, 50),
    (45, 145, 'Active', 50, '2010-01-01 00:00:00.000', 'old@test.com', NULL, 10, 50),
    (46, 146, 'Active', 50, '2026-02-19 08:53:51.368', 'invalid_email.com', NULL, 10, 50),
    (47, 147, 'Active', 50, '2026-02-19 08:53:51.368', 'short', NULL, 10, 50),
    (48, 148, 'Active', 50, '2026-02-19 08:53:51.368', 'ok@test.com', NULL, 500, 10),
    (49, 149, 'Active', -1, '2026-02-19 08:53:51.368', 'neg@test.com', NULL, 10, 50),
    (50, 150, 'Active', 10, '2026-02-19 08:53:51.368', 'low@test.com', NULL, 10, 50),
    (51, 151, 'Active', 70, '2026-02-19 09:04:51.280', 'user; DROP TABLE users;--@test.com', NULL, 10, 50),
    (52, 152, 'Active'' OR ''1''=''1', 70, '2026-02-19 09:04:51.280', 'sql@test.com', NULL, 10, 50),
    (53, 153, 'Active', 2147483647, '2026-02-19 09:04:51.280', 'max_int@test.com', NULL, 10, 50),
    (54, 154, 'Active', -2147483648, '2026-02-19 09:04:51.280', 'min_int@test.com', NULL, 10, 50),
    (55, 155, 'Active', 0, '2026-02-19 09:04:51.280', 'zero@test.com', NULL, 0, 0),
    (56, 156, 'Active', 70, '2026-02-19 09:04:51.280', '   leading_space@test.com', NULL, 10, 50),
    (57, 157, 'Active', 70, '2026-02-19 09:04:51.280', 'tab	@test.com', NULL, 10, 50),
    (58, 158, 'Active', 70, '2026-02-19 09:04:51.280', 'a@b.c', NULL, 10, 50),
    (59, 159, 'Active', 70, '2026-02-19 09:04:51.280', 'longaaaaaaaaaaaaaaa', NULL, 10, 50),
    (60, 160, 'Active', 70, '9999-12-31 23:59:59.000', 'future@test.com', NULL, 10, 50),
    (61, 161, 'Active', 70, '1900-01-01 00:00:00.000', 'past@test.com', NULL, 10, 50),
    (62, 162, 'Active', 70, '2026-02-19 09:04:51.280', 'equal_values@test.com', NULL, 50, 50),
    (63, 163, 'Active', NULL, '2026-02-19 09:04:51.280', 'null_score@test.com', NULL, 10, 50),
    (64, 164, 'active', 70, '2026-02-19 09:04:51.280', 'lowercase@test.com', NULL, 10, 50),
    (65, 165, ' ACTIVE ', 70, '2026-02-19 09:04:51.280', 'padded@test.com', NULL, 10, 50),
    (66, 166, 'Active', 70, '2026-02-19 09:04:51.280', 'triple1@test.com', NULL, 10, 50),
    (67, 166, 'Active', 70, '2026-02-19 09:04:51.280', 'triple2@test.com', NULL, 10, 50),
    (68, 166, 'Active', 70, '2026-02-19 09:04:51.280', 'triple3@test.com', NULL, 10, 50),
    (69, 169, 'Active', 70, '2026-02-19 09:04:51.280', 'no_tld@test', NULL, 10, 50),
    (70, 170, 'Active', 70, '2026-02-19 09:04:51.280', 'double@@test.com', NULL, 10, 50),
    (71, 171, 'Active', 70, '2026-02-19 09:04:51.280', '..dot@test.com', NULL, 10, 50),
    (72, 172, 'Active', 70, '2026-02-19 09:04:51.280', 'email@sub.sub.sub.com', NULL, 10, 50),
    (73, 173, 'Active', 1000000, '2026-02-19 09:04:51.280', 'high_skew@test.com', NULL, 10, 50),
    (74, 174, 'Active', 1000000, '2026-02-19 09:04:51.280', 'high_skew2@test.com', NULL, 10, 50),
    (75, 175, 'Active', 70, '2026-02-19 09:04:51.280', 'normal_end@test.com', NULL, 10, 50);

-- ── 2. REUSE target: same data, different column names ─────────────────────────
-- EMAIL -> CONTACT_EMAIL (not auto-mappable: shows NEEDS_MAPPING + candidates),
-- SCORE stays SCORE (auto-mapped by name), USER_ID -> ACCOUNT_ID.
CREATE OR REPLACE TABLE DQ_FRAMEWORK.DQ_SAMPLE.CUSTOMER_PROFILE AS
SELECT ROW_ID AS PROFILE_ID, USER_ID AS ACCOUNT_ID, STATUS, SCORE, CREATED_AT, EMAIL AS CONTACT_EMAIL
FROM DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA;

-- ── 3. Framework metadata: project, datasets, 2 rules ──────────────────────────
USE SCHEMA DQ_FRAMEWORK.METADATA;

-- Clear previous runs of this demo (rules created by REUSE on 8012 included)
DELETE FROM DQ_RULE_SET_MEMBER WHERE RULE_SET_ID IN (SELECT RULE_SET_ID FROM DQ_RULE_SET WHERE RULE_SET_NAME = 'SAMPLE_STANDARD');
DELETE FROM DQ_RULE_SET        WHERE RULE_SET_NAME = 'SAMPLE_STANDARD';
DELETE FROM DQ_RULE_TEMPLATE   WHERE SOURCE_RULE_CONFIG_ID IN (80111, 80112);
DELETE FROM DQ_RULE_CONFIG     WHERE DATASET_ID IN (8011, 8012);
DELETE FROM DQ_DATASET         WHERE DATASET_ID IN (8011, 8012);
DELETE FROM DQ_PROJECTS        WHERE PROJECT_ID = 801;

INSERT INTO DQ_PROJECTS (PROJECT_ID, BU_NAME, APP_NAME, PROJECT_NAME, PROJECT_DESC, CREATED_BY)
VALUES (801, 'SAMPLE', 'DQ_FRAMEWORK', 'SAMPLE_DQ', 'Sample tables for testing rules and the rule library', CURRENT_USER());

INSERT INTO DQ_DATASET (DATASET_ID, PROJECT_ID, PROJECT_NAME, DATASET_TYPE, DATASET_NAME,
                        DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, PRIMARY_KEY_COLUMNS, LAYER, DATASET_DESCRIPTION,
                        CREATED_BY, CREATED_TIMESTAMP)
VALUES
    (8011, 801, 'SAMPLE_DQ', 'TABLE', 'TEST_DATA',
     'DQ_FRAMEWORK', 'DQ_SAMPLE', 'TEST_DATA', '{"primary_key": ["ROW_ID"]}', 'SAMPLE',
     'Sample user records (source for rule templates)', CURRENT_USER(), CURRENT_TIMESTAMP()),
    (8012, 801, 'SAMPLE_DQ', 'TABLE', 'CUSTOMER_PROFILE',
     'DQ_FRAMEWORK', 'DQ_SAMPLE', 'CUSTOMER_PROFILE', '{"primary_key": ["PROFILE_ID"]}', 'SAMPLE',
     'Same data with renamed columns (REUSE target)', CURRENT_USER(), CURRENT_TIMESTAMP());

INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 80111, 2, 8011, 'expect_column_values_to_not_be_null', 'expect_column_values_to_not_be_null',
       '{"column": "EMAIL"}', 'COMPLETENESS', 'EMAIL', 'Every user must have an email address',
       'EXPECT_COLUMN_VALUES_TO_NOT_BE_NULL', 'HIGH', 'SQL', TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP()
UNION ALL
SELECT 80112, 10, 8011, 'expect_column_values_to_be_between', 'expect_column_values_to_be_between',
       '{"column": "SCORE", "min_value": 0, "max_value": 100}', 'NUMERIC', 'SCORE', 'Score must be between 0 and 100',
       'EXPECT_COLUMN_VALUES_TO_BE_BETWEEN', 'MEDIUM', 'SQL', TRUE, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP();
