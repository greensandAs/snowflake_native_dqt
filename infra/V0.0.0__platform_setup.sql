-- Platform bootstrap for the DQ Framework: owner role, warehouse, compute pool, database/schemas, ownership
-- Co-authored with CoCo
-- ═══════════════════════════════════════════════════════════════════════════════
-- DQ FRAMEWORK — PLATFORM SETUP (run by deploy.py phase "infra")
-- ═══════════════════════════════════════════════════════════════════════════════
-- Creates (idempotently) everything the framework and the Streamlit app need,
-- and makes DWHBI_DEVELOPER the owner of all of it:
--   1. Role       DWHBI_DEVELOPER       (owner of every DQ object)
--   2. Warehouse  DWHBI_DEVELOPER_WH    (query warehouse for procs, tasks, app)
--   3. Pool       DQM_COMPUTE_POOL_XS   (Streamlit container runtime)
--   4. Database   DQ_FRAMEWORK + schemas METADATA, DQ_ERRORS, APP
--   5. Functional roles DQ_DEVELOPER / DQ_APP_OWNER / DQ_APP_EARLY_ACCESS
--   6. Ownership transfer of any pre-existing objects to DWHBI_DEVELOPER
--
-- RUN AS: ACCOUNTADMIN (deploy.py switches to DWHBI_DEVELOPER afterwards, so
--         every table / procedure / task / Streamlit it creates is owned by it)
-- IDEMPOTENT: Yes — safe to re-run on every deployment.
-- ═══════════════════════════════════════════════════════════════════════════════

USE ROLE ACCOUNTADMIN;

-- ── 1. ROLES ────────────────────────────────────────────────────────────────────
CREATE ROLE IF NOT EXISTS DWHBI_DEVELOPER
  COMMENT = 'Owner role for DQ Framework objects, warehouse, compute pool and Streamlit app';
CREATE ROLE IF NOT EXISTS DQ_DEVELOPER
  COMMENT = 'Builds and maintains DQ procedures';
CREATE ROLE IF NOT EXISTS DQ_APP_OWNER
  COMMENT = 'Write access to DQ metadata for rule execution';
CREATE ROLE IF NOT EXISTS DQ_APP_EARLY_ACCESS
  COMMENT = 'Early-access viewers for DQ Framework Streamlit app';

-- Hierarchy: EARLY_ACCESS → APP_OWNER → DQ_DEVELOPER → DWHBI_DEVELOPER → SYSADMIN
GRANT ROLE DQ_APP_EARLY_ACCESS TO ROLE DQ_APP_OWNER;
GRANT ROLE DQ_APP_OWNER        TO ROLE DQ_DEVELOPER;
GRANT ROLE DQ_DEVELOPER        TO ROLE DWHBI_DEVELOPER;
GRANT ROLE DWHBI_DEVELOPER     TO ROLE SYSADMIN;

-- Account-level privileges the owner role needs (scheduled tasks)
GRANT EXECUTE TASK ON ACCOUNT TO ROLE DWHBI_DEVELOPER;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE DQ_DEVELOPER;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE DQ_APP_OWNER;

-- ACCOUNT_USAGE read access for cost observability views (V1.6.0)
GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE DWHBI_DEVELOPER;


-- ── 2. WAREHOUSE ────────────────────────────────────────────────────────────────
CREATE WAREHOUSE IF NOT EXISTS DWHBI_DEVELOPER_WH
  WAREHOUSE_SIZE      = 'X-SMALL'
  AUTO_SUSPEND        = 60
  AUTO_RESUME         = TRUE
  INITIALLY_SUSPENDED = TRUE
  COMMENT = 'DQ Framework development / app query warehouse';

GRANT OWNERSHIP ON WAREHOUSE DWHBI_DEVELOPER_WH TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;


-- ── 3. COMPUTE POOL (Streamlit container runtime) ───────────────────────────────
CREATE COMPUTE POOL IF NOT EXISTS DQM_COMPUTE_POOL_XS
  MIN_NODES           = 1
  MAX_NODES           = 1
  INSTANCE_FAMILY     = CPU_X64_XS
  AUTO_RESUME         = TRUE
  AUTO_SUSPEND_SECS   = 300
  INITIALLY_SUSPENDED = TRUE
  COMMENT = 'Compute pool for the DQ Framework Streamlit app';

GRANT OWNERSHIP ON COMPUTE POOL DQM_COMPUTE_POOL_XS TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;


-- ── 4. DATABASE & SCHEMAS ───────────────────────────────────────────────────────
CREATE DATABASE IF NOT EXISTS DQ_FRAMEWORK COMMENT = 'DQ Framework metadata, results and app';
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.METADATA  COMMENT = 'Framework metadata, procedures, logs';
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.DQ_ERRORS COMMENT = 'Failed-row capture tables and views';
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.APP       COMMENT = 'Streamlit app and its source stage';


-- ── 5. OWNERSHIP TRANSFER (existing objects → DWHBI_DEVELOPER) ──────────────────
-- Objects created later by deploy.py are created as DWHBI_DEVELOPER directly.
GRANT OWNERSHIP ON DATABASE DQ_FRAMEWORK                             TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL SCHEMAS    IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL TABLES     IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL VIEWS      IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL SEQUENCES  IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL PROCEDURES IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL FUNCTIONS  IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL STAGES     IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
-- Tasks must be suspended to change owner; framework tasks are created suspended.
GRANT OWNERSHIP ON ALL TASKS      IN DATABASE DQ_FRAMEWORK           TO ROLE DWHBI_DEVELOPER COPY CURRENT GRANTS;
