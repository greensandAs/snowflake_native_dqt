# DQ Framework — Snowflake-Native Data Quality Engine

## What is this?

A **metadata-driven, zero-code data quality framework** built entirely on Snowflake. It allows teams to define, execute, and monitor data quality rules against any table or custom SQL query — without writing validation logic manually.

The framework ships with **45 pre-built check types** (not-null, uniqueness, range, regex, data type, freshness, SCD reconciliation, source-file count match, and more) that can be configured via a Streamlit UI or direct metadata inserts.

---

## Why do you need it?

| Problem | How this framework solves it |
|---------|------------------------------|
| Bad data reaches downstream consumers silently | Rules run proactively and flag failures before consumption |
| Every team writes ad-hoc validation scripts | Centralized rule library — configure once, reuse everywhere |
| No visibility into data health over time | Results dashboard with pass/fail trends by dimension |
| Hard to trace what failed and why | Full audit trail per rule, per step, per run |
| Failed records are lost or hard to find | Structured failure tables capture exact rows that violated rules |

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                       DQ_FRAMEWORK (Database)                        │
├───────────────────────────┬─────────────────────────────────────────┤
│     METADATA (Schema)     │            DQ_ERRORS (Schema)           │
│                           │                                         │
│  DQ_PROJECTS              │  <DATASET>_DQ_FAILURE   (failed rows)   │
│  DQ_DATASET               │  VW_<DATASET>_DQ_FAILURE (pivot view)   │
│  DQ_RULE_CONFIG           │                                         │
│  DQ_EXPECTATION_MASTER    │                                         │
│  DQ_EXPECTATION_ARGUMENTS │                                         │
│  DQ_EXPECTATION_HANDLER_  │                                         │
│    MAPPING                │                                         │
│  DQ_RULE_RESULTS          │                                         │
│  DQ_RULE_AUDIT_LOG        │                                         │
│  DQ_DATASET_RUN_LOG       │                                         │
│  DQ_PROJECT_RUN_LOG       │                                         │
│  DQ_FAILED_ROW_KEYS       │                                         │
│  DQ_JOB_EXEC_CONFIG       │                                         │
│  DQ_RECON_RESULTS         │                                         │
│  RUN_ID_SEQ (Sequence)    │                                         │
└───────────────────────────┴─────────────────────────────────────────┘
```

---

## How it works — Execution Flow

```
┌──────────────────────────────────────────────────────────────────────┐
│  CALL EXECUTE_DQ_RULES_PROJECT(project_id, parallel_jobs)            │
│    └─► loops all datasets in project, correlates via BATCH_ID        │
│                                                                      │
│  CALL EXECUTE_DQ_RULES_MASTER(dataset_id, parallel_jobs)             │
└────────────────────────────┬─────────────────────────────────────────┘
                             │
                             ▼
                 ┌───────────────────────┐
                 │  1. CONFIG_LOADING     │  Read DQ_JOB_EXEC_CONFIG
                 └───────────┬───────────┘
                             ▼
                 ┌───────────────────────┐
                 │  2. VALIDATE DATASET  │  Fetch DB/Schema/Table from DQ_DATASET
                 └───────────┬───────────┘
                             ▼
                 ┌───────────────────────┐
                 │  3. RULES_FETCHING    │  Join RULE_CONFIG + EXPECTATION_MASTER
                 │                       │  + HANDLER_MAPPING → get SP names
                 └───────────┬───────────┘
                             ▼
                 ┌───────────────────────┐
                 │  4. SQL_EXECUTION     │  Execute handler SPs in PARALLEL
                 │     (joblib threads)  │  Each SP returns: 200 / 300 / 400
                 └───────────┬───────────┘
                             ▼
              ┌──────────────┴──────────────┐
              ▼                             ▼
   ┌────────────────────┐       ┌────────────────────┐
   │  5. VIEW_CREATION  │       │  6. RUN_LOG_INSERT │
   │  Pivot view across │       │  Summary record in │
   │  last 90 runs      │       │  DQ_DATASET_RUN_LOG│
   └────────────────────┘       └────────────────────┘
```

**Return codes:** `200` = SUCCESS, `300` = FAILURE (rule violations found), `400` = EXECUTION_ERROR

---

## What each Handler SP does (per rule)

```
  ┌─────────────────────────────────────────────────────────┐
  │  Handler SP (e.g. SP_NOT_NULL_CHECK)                    │
  │                                                         │
  │  1. CONFIG_LOADING    → Parse rule config + kwargs      │
  │  2. RULE_PARSING      → Build WHERE clause condition    │
  │  3. INCREMENTAL_FILTER→ Apply date filter if enabled    │
  │  4. MAIN_QUERY        → COUNT total, unexpected, missing│
  │  5. CAPTURE_FAILED_KEYS → PK values of failed rows     │
  │  6. INSERT_FAILED_RECORDS → Full rows → DQ_ERRORS      │
  │  7. INSERT_DQ_RESULTS → Summary → DQ_RULE_RESULTS      │
  │                                                         │
  │  • ERROR_FLAG toggle skips steps 5–6 per rule           │
  │  • Every step is audit-logged to DQ_RULE_AUDIT_LOG      │
  └─────────────────────────────────────────────────────────┘
```

---

## Available Check Types (45 handlers)

| Category | Checks |
|----------|--------|
| **Completeness** | not_null, null_only, proportion_non_null |
| **Uniqueness** | uniqueness, compound_columns_unique, unique_values_within_record, proportion_unique |
| **Validity** | range_value, value_in_set, value_not_in_set, regex_match, regex_match_list, regex_not_match, regex_not_match_list, data_type |
| **Consistency** | column_pair_equal, column_pair_a_greater_than_b, column_pair_in_set, multicolumn_sum_equal |
| **Accuracy** | min_value_between, max_value_between, mean_range, median_range, sum_range, stdev_between, zscore_less_than |
| **Timeliness** | freshness |
| **Schema** | table_row_count, table_row_count_equal, table_row_count_equal_other_table, table_column_count_between, table_column_count_equal, columns_match_set, columns_match_ordered_list, column_to_exist |
| **Volume** | table_row_count_equal_source_file (source-file count match) |
| **Length** | value_length_between, value_length_equal |
| **Distribution** | distinct_values_in_set, distinct_values_equal_set, distinct_values_to_contain_set, most_common_value_in_set, unique_value_count_between |
| **Reconciliation** | scd_recon (SCD1/SCD2 source-target reconciliation) |
| **Custom** | unexpected_rows (arbitrary SQL WHERE clause) |

---

## Folder Structure

```
DQM/
├── infra/
│   └── V0.0.0__platform_setup.sql            # Role, warehouse, compute pool, DB/schemas, ownership
├── ddl_dml/
│   ├── V1.0.0__create_framework_tables.sql   # All table + sequence DDL (IF NOT EXISTS)
│   ├── V1.1.0__seed_metadata.sql             # Reference data (DELETE + INSERT)
│   └── V1.2.0 … V1.7.0__*.sql                # Retention, clustering, schedules, profiler, cost, library
├── procedures/
│   ├── R__execute_dq_rules_master.sql         # Dataset orchestrator (Python SP, joblib)
│   ├── R__execute_dq_rules_project.sql        # Project orchestrator (batch all datasets)
│   └── Handlers/
│       ├── R__sp_not_null_check.sql           # One SQL SP per check type
│       └── ... (45 handlers total)
├── app/
│   ├── streamlit_app.py                       # Admin UI (multipage)
│   ├── snowflake.yml                          # Workspace / container-runtime config
│   ├── pyproject.toml                         # Python dependencies
│   └── .streamlit/config.toml                 # Theme config
├── utility/
│   ├── deploy.py                              # Automated deployer (workspace + CLI)
│   └── gen_seed.py                            # Generates seed SQL from live tables
├── CI.sql                                     # Optional account setup (budgets, tags, cost views)
├── early_access_rollout.sql                   # Grant file: consumer roles + app access
└── README.md                                  # This file
```

---

## Platform & Ownership Model

Everything is owned by a single role, **`DWHBI_DEVELOPER`**, which is created automatically by
`deploy.py` (phase `infra`) — you do not need to create anything by hand.

| Object | Name | Owner | Notes |
|--------|------|-------|-------|
| Role | `DWHBI_DEVELOPER` | — | Granted to `SYSADMIN` and to the deploying user |
| Warehouse | `DWHBI_DEVELOPER_WH` | `DWHBI_DEVELOPER` | X-Small, auto-suspend 60 s; app, procs and tasks run here |
| Compute pool | `DQM_COMPUTE_POOL_XS` | `DWHBI_DEVELOPER` | `CPU_X64_XS`, 1 node, auto-suspend 300 s; Streamlit container runtime |
| Database | `DQ_FRAMEWORK` (+ `METADATA`, `DQ_ERRORS`, `APP`) | `DWHBI_DEVELOPER` | Existing objects are transferred with `COPY CURRENT GRANTS` |
| Streamlit app | `DQ_FRAMEWORK.APP.DQAPP_EA` | `DWHBI_DEVELOPER` | Source stage `DQ_FRAMEWORK.APP.DQAPP_EA_SRC` |

Role hierarchy:

```
ACCOUNTADMIN → SYSADMIN → DWHBI_DEVELOPER → DQ_DEVELOPER → DQ_APP_OWNER → DQ_APP_EARLY_ACCESS
```

- **`DWHBI_DEVELOPER`** — owns all objects; tables, procedures, tasks and the app are created under it.
- **`DQ_APP_OWNER`** — DML on `METADATA`, insert on `DQ_ERRORS`, USAGE on procedures.
- **`DQ_APP_EARLY_ACCESS`** — read-only on `METADATA` + USAGE on the Streamlit app (consumers).

The app runs with **owner's rights**, so viewers only need USAGE on the app; all queries execute as
`DWHBI_DEVELOPER` on `DWHBI_DEVELOPER_WH`, which has the `DQ_EARLY_ACCESS_MONITOR` resource monitor
(50 credits/month, suspend at 100 %).

---

## Deployment

### Prerequisites

- A user that can use **`ACCOUNTADMIN`** (needed once per run for the `infra` and `grants` phases:
  creating roles, the warehouse, the compute pool and account-level grants).
- That's all — role, warehouse, compute pool, database and schemas are created by the deployer.

### Automated (recommended)

Run `utility/deploy.py` inside a Snowflake Workspace or from CLI:

```bash
# Full first-time setup (everything below, in order):
python utility/deploy.py --phase all

# Individual phases:
python utility/deploy.py --phase infra        # role, warehouse, compute pool, DB, ownership   (ACCOUNTADMIN)
python utility/deploy.py --phase tables       # ddl_dml/V*.sql except seed                     (DWHBI_DEVELOPER)
python utility/deploy.py --phase seed         # ddl_dml/V*seed*.sql                            (DWHBI_DEVELOPER)
python utility/deploy.py --phase procedures   # orchestrators + 45 handlers (non-destructive)  (DWHBI_DEVELOPER)
python utility/deploy.py --phase streamlit    # upload app/ + CREATE OR REPLACE STREAMLIT      (DWHBI_DEVELOPER)
python utility/deploy.py --phase grants       # early_access_rollout.sql                       (ACCOUNTADMIN)
```

| Phase | Runs as | What it does |
|-------|---------|--------------|
| `infra` | `ACCOUNTADMIN` | Runs `infra/V0.0.0__platform_setup.sql`, grants `DWHBI_DEVELOPER` to the current user |
| `tables` / `seed` / `procedures` | `DWHBI_DEVELOPER` | Framework DDL, reference data and procedures |
| `streamlit` | `DWHBI_DEVELOPER` | Uploads the files listed in `app/snowflake.yml` to `@DQ_FRAMEWORK.APP.DQAPP_EA_SRC` and creates `DQ_FRAMEWORK.APP.DQAPP_EA` with `COMPUTE_POOL = DQM_COMPUTE_POOL_XS`, `QUERY_WAREHOUSE = DWHBI_DEVELOPER_WH` |
| `grants` | `ACCOUNTADMIN` | Applies `early_access_rollout.sql` (consumer roles, resource monitor, app USAGE) |

> After running `--phase streamlit` on its own, also run `--phase grants`: `CREATE OR REPLACE STREAMLIT`
> drops the app's existing grants.

All phases are idempotent and safe to re-run.

Inside a **Snowflake Workspace**, open `utility/deploy.py` and run it — it auto-detects the OAuth session token and runs `all`. No configuration needed.

From **CLI**, it resolves credentials in order:
1. `--connection <name>` (from `~/.snowflake/connections.toml`)
2. Environment variables (`SNOWFLAKE_ACCOUNT`, `SNOWFLAKE_USER`, `SNOWFLAKE_PASSWORD`)
3. In-Snowflake token (`/snowflake/session/token`)

### Generate seed SQL from live tables

```bash
python gen_seed.py                    # outputs V1.1.0__seed_metadata.sql
python gen_seed.py -o my_seed.sql     # custom output path
python gen_seed.py -c my_connection   # use named connection (CLI only)
```

Also works inside Snowflake Workspace — auto-detects OAuth token.

---

## Quick Start

```sql
-- 1. Deploy (or run deploy.py --phase all)

-- 2. Register a dataset (via Streamlit UI or SQL)
-- 3. Configure rules against it (via Streamlit UI or SQL)

-- 4. Execute a single dataset
CALL DQ_FRAMEWORK.METADATA.EXECUTE_DQ_RULES_MASTER(<dataset_id>, 2);

-- 5. Execute all datasets in a project
CALL DQ_FRAMEWORK.METADATA.EXECUTE_DQ_RULES_PROJECT(<project_id>, 2);

-- 6. Check results
SELECT * FROM DQ_FRAMEWORK.METADATA.DQ_RULE_RESULTS WHERE DATASET_RUN_ID = <run_id>;

-- 7. Inspect failures
SELECT * FROM DQ_FRAMEWORK.DQ_ERRORS.<DATASET_NAME>_DQ_FAILURE;

-- 8. Audit trail
SELECT * FROM DQ_FRAMEWORK.METADATA.DQ_RULE_AUDIT_LOG WHERE DATASET_RUN_ID = <run_id>;
```

---

## Incremental checks

A dataset marked incremental checks only new rows on each run instead of the whole table
(`ddl_dml/V1.8.0__incremental_dq.sql`).

**Turn it on:** when creating a dataset (**Datasets → Create New**, *Incremental checks* card), or later for an existing one in **Datasets → Incremental Settings**. Then:
- pick a DATE or TIMESTAMP column that increases as rows load (e.g. `UPDATED_AT`)
- optionally set a look-back (minutes) to re-check late-arriving rows
- optionally set a "full run every N days" cadence

Equivalent SQL: `UPDATE DQ_DATASET SET IS_INCREMENTAL = TRUE, INCR_DATE_COLUMN_1 = 'UPDATED_AT', INCR_LOOKBACK_MINUTES = 120 WHERE DATASET_ID = <id>`.

**How a run works:**
1. The **window** is fixed once at the start: `(watermark − look-back, MAX(date column)]`.
   - The upper bound is capped at the current time, so a future-dated row (e.g. a `9999-12-31` sentinel) can't become the watermark.
   - Every rule in the run sees the same window, even while data is still loading.
2. Each rule gets a **scope** (`DQ_RULE_CONFIG.INCR_SCOPE`, editable on the Rules page):

   | Rule type | Default scope |
   |---|---|
   | Row-level (not null, range, regex, in-set, length, …) | New rows only |
   | Uniqueness / compound uniqueness | Whole table (a new row can duplicate an old one) |
   | Table-level and aggregates (row count, mean/sum/…, freshness) | Whole table |
   | Schema checks, row-count recon, source-file count, custom SQL | Always whole table |

   `INCR_SCOPE = 'INCREMENTAL'` or `'FULL'` overrides the default. The last row of the table above can't be overridden.
3. Handlers apply the window through `FN_DQ_WINDOW_SOURCE`, which wraps their FROM clause. Failed-row capture uses the same filter, so `DQ_ERRORS` only receives rows from the window.
4. **Watermark** (`DQ_DATASET_WATERMARK`):
   - moves to the window end when the run finishes as SUCCESS or FAILURE; rule failures count as "checked"
   - stays put when the run ends in ERROR
   - is set by the first run, which is a full run because no watermark exists yet

**Run modes** (`P_MODE`, the run-mode choice on the Jobs page):

| Mode | Behaviour |
|---|---|
| `AUTO` (default) | Incremental if a watermark exists and no periodic full run is due; otherwise full |
| `FULL` | Whole table; sets the watermark to the table maximum |
| `INCREMENTAL` | New rows only, even if a periodic full run is due |

```sql
CALL DQ_FRAMEWORK.METADATA.EXECUTE_DQ_RULES_MASTER(<dataset_id>, 2);                -- AUTO
CALL DQ_FRAMEWORK.METADATA.EXECUTE_DQ_RULES_MASTER(<dataset_id>, 2, NULL, 'FULL');  -- force full
CALL DQ_FRAMEWORK.METADATA.EXECUTE_DQ_RULES_PROJECT(<project_id>, 2, 'AUTO');
```

Selective and retry runs (`P_RULE_CONFIG_IDS`) re-check the window of the last full-scope run and never move the watermark.

**How results are stored:**
- **`DQ_RULE_RESULTS`:** one row per rule per run, as before.
  - `ELEMENT_COUNT`, `UNEXPECTED_COUNT` and `UNEXPECTED_PERCENT` cover the rule's scope: the window for incremental rules, the whole table for full ones.
  - New columns `RUN_MODE`, `WINDOW_START` and `WINDOW_END` record that scope.
- **No new rows:** when the window is empty, incremental rules don't call their handler. Each gets a result row with `NO_NEW_ROWS = TRUE`, `ELEMENT_COUNT = 0` and `IS_SUCCESS = TRUE`. The Home and Results pass rates leave these out.
- **`DQ_DATASET_RUN_LOG`:** gains `RUN_MODE`, `WINDOW_START`, `WINDOW_END`, `ROWS_IN_WINDOW` and `RULES_SKIPPED`. `MAX_VALIDATED_TIMESTAMP` now holds the window end.
- **`VW_DQ_RULE_RESULTS_CUMULATIVE`:** per rule, the totals of incremental results since that rule's last whole-table result. The look-back can count some rows twice.

**Performance:** on large tables, cluster the source table on the incremental column. Snowflake then prunes micro-partitions on the window's range filter.

**Test:** `demo/08_incremental_test.sql` covers new rows, no new rows, late rows, an errored run, selective, full and project runs.

---

## Streamlit Admin UI

Deployed as `DQ_FRAMEWORK.APP.DQAPP_EA` on the container runtime (`DQM_COMPUTE_POOL_XS`,
query warehouse `DWHBI_DEVELOPER_WH`, owner `DWHBI_DEVELOPER`). Open it from **Projects → Streamlit**
in Snowsight; consumers need the `DQ_APP_EARLY_ACCESS` role.

### DQ cost dashboard link

The Home page's **Open DQ cost dashboard** button opens the Snowsight dashboard built from
`dashboard/dq-cost.dash`. The URL is hard-coded — update it after (re)publishing the dashboard or when
deploying to a new account:

- **File:** `app/pages/home.py`
- **Constant:** `COST_DASHBOARD_URL = "https://app.snowflake.com/<org>/<account>/#/artifact/<dashboard-id>"`
- **How to get the URL:** open the dashboard in Snowsight → copy the browser URL (or **Share → Copy link**).
- **Apply:** redeploy the app — `python utility/deploy.py --phase streamlit`, then `--phase grants`.

Viewers also need access to the dashboard itself (share it with `DQ_APP_EARLY_ACCESS`), otherwise the
link opens to a permission error.

| Page | Purpose |
|------|---------|
| **Home** | KPIs, severity distribution, dimension donut chart, recent executions, recon health banner |
| **Projects** | CRUD with dialog-based creation, search, pagination |
| **Datasets** | Register TABLE or QUERY type datasets, pick PKs from column list |
| **Rules** | Select dataset → pick expectation by dimension → dynamic argument form → create with severity |
| **Jobs** | Project-level (batch) and Dataset-level execution with pre-flight checks, scope selection (all/selected/retry-failed) |
| **Rule Results** | Pass/fail metrics, dimension and severity breakdowns, rule-level detail |
| **Reconciliation** | SCD2 cross-layer validation display |

---

## Key Design Decisions

- **Metadata-driven** — All rules are config rows, not code
- **Parallel execution** — Rules run concurrently via `joblib` (configurable parallelism)
- **Two-level orchestration** — Dataset-level (`EXECUTE_DQ_RULES_MASTER`) and project-level (`EXECUTE_DQ_RULES_PROJECT`) with batch correlation
- **Separation of concerns** — Metadata in `METADATA` schema, failures in `DQ_ERRORS` schema
- **Incremental support** — Rules can filter by date columns for incremental loads
- **ERROR_FLAG toggle** — Per-rule control to skip failed-record and key capture
- **Full audit trail** — Every step of every rule logged with timestamps and errors
- **Extensible** — Add a new check type by inserting one row in `DQ_EXPECTATION_MASTER` + one handler SP + one row in `DQ_EXPECTATION_HANDLER_MAPPING`
- **Schemachange-compatible** — DDL uses `V` prefix (versioned), procedures use `R__` prefix (repeatable)
- **Dual-mode deployer** — `deploy.py` works both in Snowflake Workspace (OAuth token) and locally (env vars / named connections)
- **Single owner role** — `DWHBI_DEVELOPER` owns the database, warehouse, compute pool and app; `infra/V0.0.0__platform_setup.sql` creates them idempotently
- **RBAC-ready** — `early_access_rollout.sql` provisions role hierarchy with read-only enforcement for consumers
