-- Consolidated SQL for secure early-access Streamlit rollout with RBAC, cost tracking, and read-only enforcement
-- ═══════════════════════════════════════════════════════════════════════════════
-- DQ FRAMEWORK — STREAMLIT EARLY-ACCESS ROLLOUT (GRANTS)
-- ═══════════════════════════════════════════════════════════════════════════════
-- Ownership model:
--   DWHBI_DEVELOPER owns DQ_FRAMEWORK, its schemas/objects, the warehouse
--   DWHBI_DEVELOPER_WH, the compute pool DQM_COMPUTE_POOL_XS and the Streamlit
--   app DQ_FRAMEWORK.APP.DQAPP_EA (all created by infra/V0.0.0__platform_setup.sql
--   and deploy.py). This file only layers consumer / functional grants on top.
--
-- This script provisions:
--   1. Role hierarchy for early-access control
--   2. Early-access users
--   3. Resource monitor on the app warehouse for cost tracking
--   4. Read-only enforcement on DQ_FRAMEWORK.METADATA (+ app owner DML)
--   5. Streamlit app access grants
--   6. Verification & audit queries
--
-- PREREQUISITES:
--   - Run as ACCOUNTADMIN (deploy.py phase "grants" does this automatically)
--   - Streamlit app must already exist before Section 5 (deploy.py phase "streamlit")
--   - Re-run after every "streamlit" deploy: CREATE OR REPLACE STREAMLIT drops app grants
-- ═══════════════════════════════════════════════════════════════════════════════

USE ROLE ACCOUNTADMIN;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1: ROLE HIERARCHY
-- ═══════════════════════════════════════════════════════════════════════════════

-- Early-access viewer role (read-only, limited user set)
CREATE ROLE IF NOT EXISTS DQ_APP_EARLY_ACCESS
  COMMENT = 'Early-access viewers for DQ Framework Streamlit app';

-- Functional role with write access to metadata (used by rule execution)
CREATE ROLE IF NOT EXISTS DQ_APP_OWNER
  COMMENT = 'Write access to DQ metadata for rule execution';

-- Owner role for every DQ object (created in infra/V0.0.0__platform_setup.sql)
CREATE ROLE IF NOT EXISTS DWHBI_DEVELOPER
  COMMENT = 'Owner role for DQ Framework objects, warehouse, compute pool and Streamlit app';

-- Hierarchy so DWHBI_DEVELOPER (and SYSADMIN above it) can manage both
GRANT ROLE DQ_APP_EARLY_ACCESS TO ROLE DQ_APP_OWNER;
GRANT ROLE DQ_APP_OWNER        TO ROLE DWHBI_DEVELOPER;
GRANT ROLE DWHBI_DEVELOPER     TO ROLE SYSADMIN;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2: GRANT EARLY ACCESS TO SPECIFIC USERS
-- ═══════════════════════════════════════════════════════════════════════════════
-- Add/remove users here to control who gets early access.
-- When ready for GA, grant a broader role (e.g., DQ_APP_VIEWER) instead.
CREATE USER IF NOT EXISTS TEST_USER 
  PASSWORD = 'Testpassword123'
  LOGIN_NAME = 'TEST_USER'
  DISPLAY_NAME = 'TEST_USER'
  EMAIL = 'aslam26hlw@gmail.com'
  MUST_CHANGE_PASSWORD =  FALSE
  TYPE = PERSON
  COMMENT = 'Consumer App User';
GRANT ROLE DQ_APP_EARLY_ACCESS TO USER TEST_USER ;
-- GRANT ROLE DQ_APP_EARLY_ACCESS TO USER <USER_B>;
-- GRANT ROLE DQ_APP_EARLY_ACCESS TO USER <USER_C>;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 3: RESOURCE MONITOR ON THE APP WAREHOUSE
-- ═══════════════════════════════════════════════════════════════════════════════
-- The app runs its queries on DWHBI_DEVELOPER_WH (owner's rights), so viewers
-- do not need their own warehouse. Cap spend on that warehouse instead.

CREATE RESOURCE MONITOR IF NOT EXISTS DQ_EARLY_ACCESS_MONITOR
  WITH CREDIT_QUOTA = 50
  FREQUENCY = MONTHLY
  START_TIMESTAMP = IMMEDIATELY
  TRIGGERS
    ON 75 PERCENT DO NOTIFY
    ON 90 PERCENT DO NOTIFY
    ON 100 PERCENT DO SUSPEND;

ALTER WAREHOUSE DWHBI_DEVELOPER_WH SET RESOURCE_MONITOR = DQ_EARLY_ACCESS_MONITOR;

-- Functional roles may run ad-hoc queries on the same warehouse
GRANT USAGE ON WAREHOUSE DWHBI_DEVELOPER_WH TO ROLE DQ_APP_OWNER;
GRANT USAGE ON WAREHOUSE DWHBI_DEVELOPER_WH TO ROLE DQ_APP_EARLY_ACCESS;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 4: READ-ONLY ACCESS ON DQ_FRAMEWORK.METADATA
-- ═══════════════════════════════════════════════════════════════════════════════
-- Early-access users can VIEW metadata but NEVER modify it directly.

GRANT USAGE ON DATABASE DQ_FRAMEWORK TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON SCHEMA DQ_FRAMEWORK.METADATA  TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON SCHEMA DQ_FRAMEWORK.DQ_ERRORS TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON SCHEMA DQ_FRAMEWORK.APP       TO ROLE DQ_APP_EARLY_ACCESS;

GRANT SELECT ON ALL TABLES    IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON FUTURE TABLES IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON ALL VIEWS     IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON FUTURE VIEWS  IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_EARLY_ACCESS;

-- EXPLICITLY: No INSERT, UPDATE, DELETE, TRUNCATE granted.
-- Writes from the app happen with the owner's rights (DWHBI_DEVELOPER).


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 4B: DQ_APP_OWNER GRANTS (write access for rule execution)
-- ═══════════════════════════════════════════════════════════════════════════════

GRANT USAGE ON DATABASE DQ_FRAMEWORK TO ROLE DQ_APP_OWNER;
GRANT USAGE ON SCHEMA DQ_FRAMEWORK.METADATA  TO ROLE DQ_APP_OWNER;
GRANT USAGE ON SCHEMA DQ_FRAMEWORK.DQ_ERRORS TO ROLE DQ_APP_OWNER;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES    IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_OWNER;
GRANT SELECT, INSERT, UPDATE, DELETE ON FUTURE TABLES IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_OWNER;
GRANT SELECT, INSERT ON ALL TABLES    IN SCHEMA DQ_FRAMEWORK.DQ_ERRORS TO ROLE DQ_APP_OWNER;
GRANT SELECT, INSERT ON FUTURE TABLES IN SCHEMA DQ_FRAMEWORK.DQ_ERRORS TO ROLE DQ_APP_OWNER;

GRANT USAGE ON ALL PROCEDURES    IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_OWNER;
GRANT USAGE ON FUTURE PROCEDURES IN SCHEMA DQ_FRAMEWORK.METADATA TO ROLE DQ_APP_OWNER;

-- Read access to source data (SAMPLE_DATA) for recon rules — skipped when the
-- database does not exist yet so a fresh account still deploys cleanly.
EXECUTE IMMEDIATE $$
BEGIN
  GRANT USAGE ON DATABASE SAMPLE_DATA TO ROLE DQ_APP_OWNER;
  GRANT USAGE ON ALL SCHEMAS IN DATABASE SAMPLE_DATA TO ROLE DQ_APP_OWNER;
  GRANT SELECT ON ALL TABLES IN DATABASE SAMPLE_DATA TO ROLE DQ_APP_OWNER;
  GRANT SELECT ON FUTURE TABLES IN DATABASE SAMPLE_DATA TO ROLE DQ_APP_OWNER;
  GRANT USAGE ON DATABASE SAMPLE_DATA TO ROLE DWHBI_DEVELOPER;
  GRANT USAGE ON ALL SCHEMAS IN DATABASE SAMPLE_DATA TO ROLE DWHBI_DEVELOPER;
  GRANT SELECT ON ALL TABLES IN DATABASE SAMPLE_DATA TO ROLE DWHBI_DEVELOPER;
  GRANT SELECT ON FUTURE TABLES IN DATABASE SAMPLE_DATA TO ROLE DWHBI_DEVELOPER;
  RETURN 'SAMPLE_DATA grants applied';
EXCEPTION
  WHEN OTHER THEN RETURN 'SAMPLE_DATA not available - grants skipped';
END;
$$;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 5: STREAMLIT APP ACCESS
-- ═══════════════════════════════════════════════════════════════════════════════
-- App DQ_FRAMEWORK.APP.DQAPP_EA is owned by DWHBI_DEVELOPER and runs on
-- QUERY_WAREHOUSE = DWHBI_DEVELOPER_WH, COMPUTE_POOL = DQM_COMPUTE_POOL_XS.

GRANT USAGE ON STREAMLIT DQ_FRAMEWORK.APP.DQAPP_EA TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON FUTURE STREAMLITS IN SCHEMA DQ_FRAMEWORK.APP TO ROLE DQ_APP_EARLY_ACCESS;


-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 6: VERIFICATION & AUDIT QUERIES
-- ═══════════════════════════════════════════════════════════════════════════════

-- 6A: List all grants to the early-access role
SHOW GRANTS TO ROLE DQ_APP_EARLY_ACCESS;

-- 6B: Confirm NO write privileges exist on DQ_FRAMEWORK for early-access
SELECT
    PRIVILEGE,
    GRANTED_ON,
    TABLE_CATALOG,
    TABLE_SCHEMA,
    NAME
FROM SNOWFLAKE.ACCOUNT_USAGE.GRANTS_TO_ROLES
WHERE GRANTEE_NAME = 'DQ_APP_EARLY_ACCESS'
  AND PRIVILEGE IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')
  AND TABLE_CATALOG = 'DQ_FRAMEWORK'
  AND DELETED_ON IS NULL;
-- Expected: 0 rows (no write access)

-- 6C: Cost tracking — daily credit usage for the app warehouse
SELECT
    TO_DATE(START_TIME) AS USAGE_DATE,
    SUM(CREDITS_USED) AS CREDITS_CONSUMED
FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
WHERE WAREHOUSE_NAME = 'DWHBI_DEVELOPER_WH'
  AND START_TIME >= DATEADD('day', -30, CURRENT_TIMESTAMP())
GROUP BY 1
ORDER BY 1;

-- 6D: Query activity by user on the app warehouse
SELECT
    USER_NAME,
    COUNT(*) AS QUERY_COUNT,
    SUM(TOTAL_ELAPSED_TIME) / 1000 AS TOTAL_SECONDS,
    AVG(TOTAL_ELAPSED_TIME) / 1000 AS AVG_SECONDS
FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY
WHERE WAREHOUSE_NAME = 'DWHBI_DEVELOPER_WH'
  AND START_TIME >= DATEADD('day', -30, CURRENT_TIMESTAMP())
GROUP BY 1
ORDER BY 2 DESC;

-- 6E: Resource monitor status
SHOW RESOURCE MONITORS LIKE 'DQ_EARLY_ACCESS_MONITOR';


-- ═══════════════════════════════════════════════════════════════════════════════
-- GA TRANSITION (run when ready to open access to all users)
-- ═══════════════════════════════════════════════════════════════════════════════
-- CREATE ROLE IF NOT EXISTS DQ_APP_VIEWER;
-- GRANT USAGE ON DATABASE DQ_FRAMEWORK TO ROLE DQ_APP_VIEWER;
-- GRANT USAGE ON SCHEMA DQ_FRAMEWORK.APP TO ROLE DQ_APP_VIEWER;
-- GRANT USAGE ON STREAMLIT DQ_FRAMEWORK.APP.DQAPP_EA TO ROLE DQ_APP_VIEWER;
-- (repeat read-only grants from Section 4 for DQ_APP_VIEWER)
