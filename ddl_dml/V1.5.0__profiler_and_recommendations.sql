-- Profiler statistics and AI/heuristic rule recommendation tables
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

-- One row per profiling run
CREATE TABLE IF NOT EXISTS PROFILER_DATASET_STATS (
    RUN_ID                VARCHAR(64),
    DATASET_ID            NUMBER(38,0),
    DATASET_NAME          VARCHAR,
    DATABASE_NAME         VARCHAR,
    SCHEMA_NAME           VARCHAR,
    TABLE_NAME            VARCHAR,
    CUSTOM_SQL            VARCHAR,
    DATASET_DESCRIPTION   VARCHAR,
    TOTAL_ROWS            NUMBER(38,0),
    PROFILED_ROWS         NUMBER(38,0),
    IS_SAMPLED            BOOLEAN,
    TOTAL_COLUMNS         NUMBER(38,0),
    TABLE_SIZE_GB         FLOAT,
    MISSING_VALUES_COUNT  NUMBER(38,0),
    NULL_PERCENT          FLOAT,          -- 0-100 scale
    DUPLICATE_COUNT       NUMBER(38,0),   -- approximate (HASH of all columns)
    PROFILED_BY           VARCHAR DEFAULT CURRENT_USER(),
    PROFILED_AT           TIMESTAMP_NTZ(9) DEFAULT CURRENT_TIMESTAMP()
);

-- One row per column per profiling run. Percentages are 0-100.
CREATE TABLE IF NOT EXISTS PROFILER_ATTRIBUTE_STATS (
    RUN_ID                      VARCHAR(64),
    DATASET_ID                  NUMBER(38,0),
    COLUMN_ID                   NUMBER(38,0),
    COLUMN_NAME                 VARCHAR,
    DATA_TYPE                   VARCHAR,
    COLUMN_GROUP                VARCHAR,     -- ID / MEASURE / CATEGORICAL / TEXT / TEMPORAL / BOOLEAN
    COLUMN_COMMENT              VARCHAR,
    IS_PII                      BOOLEAN,
    COLUMN_TOTAL_COUNT          NUMBER(38,0),
    COLUMN_NON_NULL_COUNT       NUMBER(38,0),
    COLUMN_MISSING_COUNT        NUMBER(38,0),
    COLUMN_MISSING_PERCENTAGE   FLOAT,
    COLUMN_DISTINCT_COUNT       NUMBER(38,0),
    COLUMN_DISTINCT_PERCENTAGE  FLOAT,
    COLUMN_IS_UNIQUE            BOOLEAN,
    COLUMN_MIN_VALUE            VARCHAR,
    COLUMN_MAX_VALUE            VARCHAR,
    COLUMN_STD_DEV              FLOAT,
    COLUMN_PERCENTILE_5         FLOAT,
    COLUMN_PERCENTILE_25        FLOAT,
    COLUMN_PERCENTILE_50        FLOAT,
    COLUMN_PERCENTILE_75        FLOAT,
    COLUMN_PERCENTILE_95        FLOAT,
    COLUMN_ZERO_COUNT           NUMBER(38,0),
    COLUMN_NEGATIVE_COUNT       NUMBER(38,0),
    COLUMN_AVG_LENGTH           FLOAT,
    COLUMN_MIN_LENGTH           NUMBER(38,0),
    COLUMN_MAX_LENGTH           NUMBER(38,0),
    COLUMN_INVALID_DATE_COUNT   NUMBER(38,0),   -- text values that are not parseable dates
    COLUMN_NUMERIC_TEXT_COUNT   NUMBER(38,0),   -- text values that parse as numbers
    COLUMN_EMAIL_LIKE_COUNT     NUMBER(38,0),
    COLUMN_TOP_VALUES           VARIANT,        -- {value: count}, only for <= 50 distinct, masked if PII
    COLUMN_FIRST_FEW_ROWS       VARIANT,        -- up to 5 sample values, masked if PII
    COLUMN_ALERT                VARCHAR,
    PROFILED_AT                 TIMESTAMP_NTZ(9) DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS PROFILER_AUDIT_LOGS (
    RUN_ID         VARCHAR(64),
    DATASET_ID     NUMBER(38,0),
    STEP           VARCHAR,
    STATUS         VARCHAR,
    MESSAGE        VARCHAR,
    LOG_TIMESTAMP  TIMESTAMP_NTZ(9) DEFAULT CURRENT_TIMESTAMP()
);

-- Recommended rules awaiting review. Accepting one inserts into DQ_RULE_CONFIG.
CREATE SEQUENCE IF NOT EXISTS RECOMMENDATION_ID_SEQ START WITH 1 INCREMENT BY 1 ORDER;
CREATE TABLE IF NOT EXISTS DQ_RULE_RECOMMENDATIONS (
    RECOMMENDATION_ID   NUMBER(38,0) DEFAULT RECOMMENDATION_ID_SEQ.NEXTVAL,
    BATCH_ID            VARCHAR(64),       -- one recommend call
    PROFILE_RUN_ID      VARCHAR(64),
    DATASET_ID          NUMBER(38,0),
    EXPECTATION_ID      NUMBER(38,0),
    EXPECTATION_NAME    VARCHAR,
    COLUMN_NAME         VARCHAR,
    KWARGS              VARIANT,
    DIMENSION           VARCHAR,
    SEVERITY            VARCHAR,
    RATIONALE           VARCHAR,
    CONFIDENCE          FLOAT,             -- 0-1
    SOURCE              VARCHAR,           -- HEURISTIC / AI / HEURISTIC+AI
    MODEL_NAME          VARCHAR,
    VALIDATION_STATUS   VARCHAR,           -- VALID / WARN / INVALID
    VALIDATION_MSG      VARCHAR,
    PASS_RATE           FLOAT,             -- 0-100 on the profiled data, NULL if not computable
    STATUS              VARCHAR DEFAULT 'PENDING',   -- PENDING / ACCEPTED / REJECTED
    REJECT_REASON       VARCHAR,
    RULE_CONFIG_ID      NUMBER(38,0),
    CREATED_BY          VARCHAR DEFAULT CURRENT_USER(),
    CREATED_AT          TIMESTAMP_NTZ(9) DEFAULT CURRENT_TIMESTAMP(),
    REVIEWED_BY         VARCHAR,
    REVIEWED_AT         TIMESTAMP_NTZ(9)
);
