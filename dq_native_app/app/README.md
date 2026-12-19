# Data Quality Framework

Rule-based data quality checks for your Snowflake tables: profiling, 40+ check types, AI rule
recommendations, a reusable rule library, reconciliation, scheduled runs and run history.

## After installing

The app runs with its own privileges. It can only see the data you grant to it.

**1. Give the app read access to each database you want to check** (run as the database owner):

```sql
CREATE DATABASE ROLE IF NOT EXISTS <db>.DQ_READER;
GRANT USAGE ON DATABASE <db> TO DATABASE ROLE <db>.DQ_READER;
GRANT USAGE ON ALL SCHEMAS IN DATABASE <db> TO DATABASE ROLE <db>.DQ_READER;
GRANT SELECT ON ALL TABLES IN DATABASE <db> TO DATABASE ROLE <db>.DQ_READER;
GRANT SELECT ON ALL VIEWS IN DATABASE <db> TO DATABASE ROLE <db>.DQ_READER;
GRANT DATABASE ROLE <db>.DQ_READER TO APPLICATION <app_name>;
```

Add `FUTURE` grants as well if new tables should be picked up automatically.

**2. Give the app a warehouse** for DQ runs and scheduled jobs:

```sql
GRANT USAGE ON WAREHOUSE <warehouse> TO APPLICATION <app_name>;
```

**3. Approve the requested privileges** on the app's page in Snowsight (or as ACCOUNTADMIN):

| Request | Needed for |
|---|---|
| `EXECUTE TASK` | Scheduled DQ runs |
| `SNOWFLAKE.CORTEX_USER` | AI rule recommendations (`AI_COMPLETE`, billed to your account) |
| `SNOWFLAKE.USAGE_VIEWER` | Cost views (credits used by profiling, recommendations and DQ runs) |

After granting `USAGE_VIEWER`, create the cost views:

```sql
CALL <app_name>.METADATA.SP_ENABLE_COST_VIEWS();
```

**4. Open the app** from *Catalog › Apps* and grant it to users:

```sql
GRANT APPLICATION ROLE <app_name>.APP_USER TO ROLE <role>;   -- use the UI
GRANT APPLICATION ROLE <app_name>.APP_ADMIN TO ROLE <role>;  -- also re-run SP_ENABLE_COST_VIEWS
```

## Where data is stored

Configuration, results and run history are kept inside the app (`METADATA` schema), and failed-row
tables in `DQ_ERRORS`. Both are kept when the app is upgraded and removed when it is dropped.
