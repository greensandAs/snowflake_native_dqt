# DQ Framework — Snowflake-Native Data Quality Engine

## What is this?

A **metadata-driven, zero-code data quality framework** built entirely on Snowflake. It allows teams to define, execute, and monitor data quality rules against any table or custom SQL query — without writing validation logic manually.

The framework ships with **46 pre-built check types** (not-null, uniqueness, range, regex, data type, freshness, referential integrity, SCD reconciliation, source-file count match, and more) that can be configured via a Streamlit UI or direct metadata inserts.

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
                 │  1b. SCHEMA_DRIFT_CHECK│  Compare live columns to baseline;
                 │                       │  apply WARN / SKIP_BROKEN / BLOCK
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
                 │  4. SQL_EXECUTION     │  Engine rules: one SP_DQ_CHECK_ENGINE
                 │  (async, batched)     │  call per scope; other handlers in
                 │                       │  parallel via async queries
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

**Return codes:** `200` = SUCCESS, `300` = FAILURE (rule violations found), `400` = EXECUTION_ERROR, `409` = SCHEMA_DRIFT (rules skipped or blocked)

---

## What a standalone handler SP does (per rule)

Applies to the 5 checks that keep their own procedure (and to the legacy handlers kept for rollback). The other 40 run in the check engine below.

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

## Check engine (V1.10)

41 of the 46 checks no longer have a procedure each. They run in **`SP_DQ_CHECK_ENGINE`** (`procedures/R__sp_dq_check_engine.sql`).
Five keep their own handler: the two uniqueness checks (`NEW_VS_ALL` scope), `unexpected_rows`, the source-file count and
the other-table count (an SCD reconciliation, not a plain count).

| Kind | Checks | Cost per dataset |
|---|---|---|
| Row | not null, null, in / not in set, between, length between / equal, regex (4), pair equal / A > B / in set, multicolumn sum, unique within record, in given format, of type | `COUNT_IF(<fail>)` in the shared scan |
| Aggregate | min, max, mean, median, stdev, sum, unique count, proportion non-null / unique, freshness, row count between / equal | metric expressions in the **same** scan |
| Aggregate + follow-up | most common value in set, distinct values in / contain / equal set | one small grouped query per rule |
| Two-pass | z-score | mean / stddev from the scan, then one extra scan shared by all z-score rules |
| Schema | column exists, column count between / equal, columns match set / ordered list | none: uses the zero-row `DESCRIBE` |
| Referential integrity | value exists in parent table | one `LEFT JOIN` count per rule against the parent (a subquery is not allowed inside the shared `COUNT_IF` scan); orphan rows are captured like row checks |

- **One call, one scan:** the main procedure sends all of a dataset's engine rules in one call per scope (full / incremental window). Groups above 50 rules are split.
- **Same results:** each builder in `BUILDERS` reproduces the old handler's condition, metric and pass/fail rule (verified side by side on inline data). Results, failed keys (`DQ_FAILED_ROW_KEYS`), failed rows (`<DATASET>_DQ_FAILURE`, created once per call) and `mostly` / `ERROR_FLAG` / `failed_row_count` behave as before. Aggregate and schema checks capture no rows, as before.
- **Fewer writes:** the audit steps for every rule in the call are written with one insert.
- **Isolation:** a rule with bad arguments or a condition that does not compile is marked ERROR on its own; the others still run.
- **Text columns in numeric checks** are parsed with `TRY_TO_DOUBLE` (the old handlers called the undefined `KANJI_TO_NUMERIC`, or `TRY_CAST(<number>)`, which Snowflake rejects).
- **Adding a check:** write a builder (row: a failure condition; aggregate: metric expressions plus an `evaluate`; schema: an `evaluate` on the column list; ref: a failure condition plus the parent query), add it to `BUILDERS` and map the expectation to `SP_DQ_CHECK_ENGINE` in `V1.1.0__seed_metadata.sql`.
- **Rollback:** the old handler procedures are still deployed. Point a mapping row back to its old `SP_NAME` (`HANDLER_VERSION` `v1.0`).

## Available Check Types (46)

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
| **Integrity** | exist_in_parent_table (referential integrity: every non-null value must exist in a key column of a parent table, see below) |
| **Custom** | unexpected_rows (arbitrary SQL WHERE clause). Failing rows are not copied: the result stores the query that returns them (`RESULTS:failed_rows_sql`, shown on Results › Failures Only) |

### Referential integrity (`expect_column_values_to_exist_in_parent_table`)

Dimension **INTEGRITY**. A row fails when its value is not NULL and does not appear in the parent table's key column (an orphan).

| Argument | Required | Meaning |
|---|---|---|
| `column` | yes | Foreign-key column of the dataset |
| `parent_table` | yes | `TABLE`, `SCHEMA.TABLE` or `DB.SCHEMA.TABLE`; missing parts default to the dataset's database and schema. Unquoted names are upper-cased like Snowflake does; use `"Mixed"` for case-sensitive names |
| `parent_field` | yes | Key column of the parent table |
| `parent_filter` | no | SQL condition on parent rows, e.g. `IS_CURRENT = TRUE` for an SCD2 parent (trusted SQL, like `unexpected_rows`) |
| `mostly`, `failed_row_count` | no | As for other row checks |

- NULL values are counted as `MISSING_COUNT`, not failures; the percent is of non-null values. Use `expect_column_values_to_not_be_null` to fail on NULLs.
- Single-column keys only. Duplicate parent keys are fine.
- Incremental runs check new child rows (row-level default scope) against the whole parent.
- The parent arguments avoid "column" / "key" in their names on purpose: schema-drift tracking treats such arguments as columns of the dataset.
- The role running the checks needs SELECT on the parent table (in the Native App, the consumer grants it to the app). The AI recommender does not propose this check.

---

## Folder Structure

```
DQM/
├── infra/
│   └── V0.0.0__platform_setup.sql            # Role, warehouse, compute pool, DB/schemas, ownership
├── ddl_dml/
│   ├── V1.0.0__create_framework_tables.sql   # All table + sequence DDL (IF NOT EXISTS)
│   ├── V1.1.0__seed_metadata.sql             # Reference data (DELETE + INSERT)
│   └── V1.2.0 … V1.9.2__*.sql                # Retention, clustering, schedules, profiler, cost,
│                                              # library, incremental, schema drift (+ alerting), business context
├── procedures/
│   ├── R__execute_dq_rules_master.sql         # Dataset orchestrator (Python SP, async queries)
│   ├── R__execute_dq_rules_project.sql        # Project orchestrator (batch all datasets)
│   ├── R__sp_dq_check_engine.sql              # Check engine: 41 checks, one scan per dataset
│   ├── R__sp_schema_drift.sql                 # Drift check, accept baseline, alerts, daily scan
│   ├── R__sp_capture_failed_rows.sql          # Schema-safe failure-table writes
│   ├── R__sp_data_profiler.sql                # Column profiler
│   ├── R__sp_recommend_dq_rules.sql           # AI rule recommender (AI_COMPLETE)
│   ├── R__sp_rule_library.sql                 # Rule templates / rule sets / reuse
│   ├── R__sp_business_impact.sql              # Business impact scoring, AI business-context suggestions
│   ├── R__sp_business_agent_tools.sql         # Custom tools of the DQ business impact agent
│   └── Handlers/
│       ├── R__sp_uniqueness_check.sql         # Standalone handlers (5 active)
│       └── ... (legacy handlers, kept for rollback)
├── ai/                                        # Semantic view, glossary search service, Cortex Agent (phase ai)
├── app/
│   ├── streamlit_app.py                       # Admin UI (multipage)
│   ├── snowflake.yml                          # Workspace / container-runtime config
│   ├── pyproject.toml                         # Python dependencies
│   └── .streamlit/config.toml                 # Theme config
├── dq_native_app/                             # Native App package (built from the repo by build.py)
├── dashboard/dq-cost.dash                     # Snowsight cost dashboard
├── demo/                                      # 00–11 demo and end-to-end test scripts
├── sample_data/test_data.csv                  # Sample data for demo/07–09
├── utility/
│   ├── deploy.py                              # Automated deployer (workspace + CLI)
│   └── gen_seed.py                            # Generates seed SQL from live tables
├── CI.sql                                     # Optional account setup (budgets, tags, cost views)
├── early_access_rollout.sql                   # Grant file: consumer roles + app access
├── CHANGELOG.md                               # Per-account deploy and change history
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
python utility/deploy.py --phase procedures   # orchestrators, engine, handlers (non-destructive)  (DWHBI_DEVELOPER)
python utility/deploy.py --phase ai           # ai/V*.sql: semantic view, glossary search, agent  (DWHBI_DEVELOPER)
python utility/deploy.py --phase streamlit    # upload app/ + CREATE OR REPLACE STREAMLIT      (DWHBI_DEVELOPER)
python utility/deploy.py --phase grants       # early_access_rollout.sql                       (ACCOUNTADMIN)
```

| Phase | Runs as | What it does |
|-------|---------|--------------|
| `infra` | `ACCOUNTADMIN` | Runs `infra/V0.0.0__platform_setup.sql`, grants `DWHBI_DEVELOPER` to the current user |
| `tables` / `seed` / `procedures` | `DWHBI_DEVELOPER` | Framework DDL, reference data and procedures |
| `ai` | `DWHBI_DEVELOPER` | `SV_DQ_BUSINESS_IMPACT` semantic view, `CSS_DQ_BUSINESS_GLOSSARY` search service, `DQ_BUSINESS_IMPACT_AGENT` and their grants to `DQ_APP_EARLY_ACCESS` (needs `tables` and `procedures` first) |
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
   | Uniqueness / compound uniqueness | New rows vs whole table (`NEW_VS_ALL`, see below) |
   | Table-level and aggregates (row count, mean/sum/…, freshness) | Whole table |
   | Schema checks, row-count recon, source-file count, custom SQL | Always whole table |

   `INCR_SCOPE = 'INCREMENTAL'`, `'NEW_VS_ALL'` or `'FULL'` overrides the default (`NEW_VS_ALL` only means something for the two uniqueness checks; other rules treat it as `INCREMENTAL`). The last row of the table above can't be overridden.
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

**Uniqueness checks** (`SP_UNIQUENESS_CHECK`, `SP_COMPOUND_COLUMNS_UNIQUE_CHECK`) build one `GROUP BY` of the key column(s) and reuse it for the counts, value counts, failed keys and failed rows; there is no window function over every row.

| Scope | What is checked | Counts |
|---|---|---|
| `FULL` | Every key in the table | Whole table |
| `NEW_VS_ALL` (default in incremental runs) | Keys of the window rows, counted across the whole table | Window rows; a row fails if its key occurs more than once in the table |
| `INCREMENTAL` | The window only | Window rows; a new row duplicating an old one is **not** found |

- `NEW_VS_ALL` catches new-vs-old and new-vs-new duplicates. Duplicates where every copy is old are only reported by full runs (forced, or the `FULL_RUN_EVERY_DAYS` cadence), so they are not re-captured every day. Set the rule's scope to `FULL` to report them on every run.
- Failed rows: every row of a duplicated key; with `NEW_VS_ALL`, the window rows and their older copies. `failed_row_count` caps both.
- Single-column: `UNEXPECTED_COUNT` counts every copy of a duplicated value. Compound: extra copies (count − 1 per key), as before. NULL keys are matched NULL-safely unless `ignore_row_if = ANY_VALUE_IS_MISSING`.
- Large tables: the `NEW_VS_ALL` lookup reads only the key column(s). If the window is small and keys are random (UUIDs, emails), clustering on the key or search optimization (`ALTER TABLE … ADD SEARCH OPTIMIZATION ON EQUALITY(<col>)`, extra cost) lets Snowflake skip most micro-partitions. The framework does not set either.

**Test:** `demo/08_incremental_test.sql` covers new rows, no new rows, late rows, an errored run, selective, full and project runs, and (step 10) uniqueness under `NEW_VS_ALL`, `INCREMENTAL` and `FULL`.

---

## Schema drift

Before a run, the framework checks whether the source table's columns still match what its rules were built against, and handles changes without breaking the run (`ddl_dml/V1.9.0__schema_drift.sql`, `procedures/R__sp_schema_drift.sql`).

**Baseline:** `DQ_DATASET_SCHEMA_BASELINE` stores each dataset's columns, types and order.
- New datasets: saved when the dataset is created.
- Existing datasets: saved by the first check.
- Updated only when someone accepts a new schema.

**Check:** `SP_CHECK_SCHEMA_DRIFT(dataset_id, persist, source, run_id)` compares the live columns with the baseline. It works for tables, views and QUERY datasets. It reports:

| Change | Example | Severity |
|---|---|---|
| `DROPPED` | `EMAIL` removed | BREAKING if a rule, key or incremental column uses it |
| `RENAMED` | `EMAIL` → `CONTACT_EMAIL` (a drop plus an add at the same position, same type) | as above |
| `TYPE_CHANGED` | `SCORE NUMBER(38,0)` → `VARCHAR` (length/precision changes count) | as above |
| `ADDED` | new column | INFO |
| `REORDERED` | same columns, different order | INFO |
| `SOURCE_MISSING` | table or view dropped, query fails | BREAKING, every rule |

Rule columns come from `DQ_RULE_CONFIG.COLUMN_NAME` and any rule argument whose name contains `column` or `key`. A changed primary-key or incremental column affects every rule. Column names inside the SQL of `unexpected_rows` rules are not parsed.

**Run policy:** `DQ_DATASET.DRIFT_POLICY`, set on Datasets → Create New or Datasets → Schema. The check runs first in every run, and its result is stored in `DQ_DATASET_RUN_LOG.DRIFT_STATUS` / `DRIFT_SUMMARY`.

| Policy | On BREAKING drift |
|---|---|
| `SKIP_BROKEN` (default) | Affected rules aren't run and get a result row with `SKIP_REASON = 'SCHEMA_DRIFT'` and `IS_SUCCESS = NULL`. Other rules run. Run status is `SCHEMA_DRIFT`, return code 409 |
| `WARN` | Everything runs; the drift is logged |
| `BLOCK` | No rule runs; every rule gets a `SCHEMA_DRIFT` result; return code 409 |

Runs with skipped rules never move the incremental watermark. Rules skipped this way are left out of pass rates.

**When the check itself fails** (status `CHECK_FAILED`, e.g. the drift procedure errors): `SKIP_BROKEN` and `BLOCK` run no rule and return 409; `WARN` runs the rules anyway. The failure is logged as an OPEN `CHECK_FAILED` change and closes on its own at the next successful check.

**INFO-only changes are accepted automatically:** when a run or the scan finds only INFO changes (a new column, a reorder, a change to a column no rule uses), the live schema becomes the baseline and the changes are closed as `ACCEPTED` by `AUTO_INFO`. Turn it off per dataset with the *Auto-accept changes that affect no rule* toggle on Datasets → Schema (`DQ_DATASET.AUTO_ACCEPT_INFO_DRIFT = FALSE`). It is never done when any change is BREAKING.

**Accepting a change:**
- Open **Datasets → Schema** to see what changed, then use **Accept new schema**. For renamed or dropped columns it can point rules, primary keys and the incremental column at the new name.
- SQL equivalent: `CALL SP_ACCEPT_SCHEMA_BASELINE(<id>, '{"EMAIL": "CONTACT_EMAIL"}', 'ACCEPTED')`.
- `DQ_SCHEMA_DRIFT_LOG` keeps every change with status OPEN, ACCEPTED or RESOLVED (RESOLVED means the change went away on its own).

**Where you see it:**
- Jobs pre-flight: shows the drift before you click Run.
- Home: banner for open BREAKING drift.
- Results: shows a "Skipped (drift)" status.

**Failure tables are schema-safe:** all 21 handlers that write `DQ_ERRORS.<DATASET>_DQ_FAILURE` go through `SP_CAPTURE_FAILED_ROWS`, which:
- inserts by column name, so reordered or dropped columns can't misplace data;
- adds new source columns to the failure table;
- adds `<COL>__V2` when a column's type changes and leaves the old column alone;
- stores the whole failed row in `DQ_RECORD` (VARIANT);
- never fails the rule: if the rows can't be written, it logs a WARNING (`STEP_NAME = 'CAPTURE_FAILED_ROWS'`) and the rule still records its result.

**Email alerts:**
- Each change is emailed **once**: scheduled runs and the daily scan share `DQ_SCHEMA_DRIFT_LOG.ALERTED_AT`, set only when the email is actually sent. A drift that stays open does not send a new email every day.
- A scheduled run emails its new BREAKING / `CHECK_FAILED` changes. The daily task `TASK_DQ_SCHEMA_DRIFT_SCAN` (06:00 UTC, created **suspended**) checks every dataset with active rules and emails every change not emailed yet, including auto-accepted INFO changes.

**Scheduled tasks fail on drift:** when a scheduled run skipped rules or was blocked by drift (or errored), `SP_DQ_SCHEDULED_RUN_WRAPPER` writes its `DQ_SCHEDULE_RUN_LOG` row and then raises, so the run shows as FAILED in Snowflake task history. Rule failures (`FAILURE`) and `WARN` drift keep the task green. Schedule tasks are created with `SUSPEND_TASK_AFTER_NUM_FAILURES = 0`, so repeated drift never auto-suspends a schedule.

One-time setup by an ACCOUNTADMIN. Recipients must be users in this account with verified email addresses:

```sql
CREATE NOTIFICATION INTEGRATION DQ_EMAIL_INT TYPE = EMAIL ENABLED = TRUE
  ALLOWED_RECIPIENTS = ('dq-owner@company.com');
GRANT USAGE ON INTEGRATION DQ_EMAIL_INT TO ROLE DWHBI_DEVELOPER;
ALTER TASK DQ_FRAMEWORK.METADATA.TASK_DQ_SCHEMA_DRIFT_SCAN RESUME;   -- optional daily scan
```

Then enter the integration and recipients on **Schedules → Schema drift alerts** (stored in `DQ_ALERT_CONFIG`) and use **Send test email**. Without an integration, emails are skipped (`SP_SEND_DQ_ALERT` returns `DISABLED`) and drift is still logged and shown in the app.

**Native App:** the drift check, policies and schema-safe failure tables work the same way. The daily scan task isn't packaged (it needs a consumer warehouse), and email works only if the consumer grants the app use of an email integration.

**Test:** `demo/09_schema_drift_test.sql` covers baseline creation, added, renamed (SKIP_BROKEN and BLOCK), accept with rule fix-up, a type change under WARN, reordered columns, a failure-table write that fails, and the scan.

---

## Native App

`dq_native_app/` packages the framework as a Snowflake Native App (`DQ_NATIVE_APP_PKG`). It is generated from
`ddl_dml/`, `procedures/` and `app/` by `python dq_native_app/build.py` — never edit its generated folders by
hand. Inside the app, procedures run as owner, the retention and drift-scan tasks are not packaged, and
cost views need `SNOWFLAKE.USAGE_VIEWER`. See `dq_native_app/README.md` for build, test and release steps.

---

## Business-aware DQ

A failed rule says *what* is wrong with the data; the business layer says *what it costs and who should act*.
Failed rules are valued after every run, and a Cortex Agent explains the impact of the error records.

**Business context** (app page *Business › Business Context*, tables from `V1.9.2__business_context.sql`):

| Level | Table | Holds |
|---|---|---|
| Domain → process → KPI | `DQ_BUSINESS_DOMAIN`, `DQ_BUSINESS_PROCESS`, `DQ_BUSINESS_KPI` | Owners, process criticality 1–5, SLA, KPI consumers, regulatory flag |
| Dataset | `DQ_DATASET_BUSINESS_MAP` | Process (one primary, used for scoring), KPI, business entity, downstream consumers |
| Column | `DQ_COLUMN_BUSINESS_MAP` | Business term, definition, CDE, PII (masked by the agent), value column (money) |
| Rule | `DQ_RULE_BUSINESS_IMPACT` | Impact type, impact model, consequence in business language, recommended action |
| Documents | `DQ_BUSINESS_DOCS` | Policies, data contracts, SLAs for the glossary search |

**Impact models** (per rule):

| Model | Amount |
|---|---|
| `FIXED_PER_RECORD` | failed records × `COST_PER_RECORD` |
| `SUM_OF_COLUMN` | sum of the value column over the captured failed rows in `DQ_ERRORS`; scaled up to `UNEXPECTED_COUNT` when `failed_row_count` capped the capture (`AMOUNT_BASIS = EXTRAPOLATED`) |
| `FIXED_PER_FAILURE` | `FIXED_COST_PER_FAILURE` once per failed run (aggregate, table and schema checks, which capture no rows) |
| `CUSTOM_SQL` | a trusted `SELECT` returning one number; `{FAILED_ROWS}` is replaced by the rule's failed rows |
| `NONE` | no amount, priority only |

**Scoring** — `SP_SCORE_BUSINESS_IMPACT(run_id [, with_narrative])` runs at the end of `EXECUTE_DQ_RULES_MASTER` when a rule
failed (best-effort: audit step `BUSINESS_IMPACT`, never changes the return code) and writes `DQ_BUSINESS_IMPACT_RESULTS`.
Re-running it on a run replaces that run's rows, so a changed impact model can be applied to old runs (*Re-score run*).

- Business Impact Score 0–100 = 100 × (0.35 severity + 0.30 process criticality + 0.25 breadth + 0.10 CDE), × 1.2 for
  regulatory KPIs, capped at 100. Breadth reaches 1 at 10 % failing rows. Weights, thresholds and multiplier are in
  `DQ_BUSINESS_SETTINGS`.
- Tiers: P1 ≥ 75, P2 ≥ 50, P3 ≥ 25, else P4; an amount ≥ `P1_AMOUNT` (100,000) is always P1.
- `STATUS`: `SCORED`, `NO_MODEL` (no impact model: no amount), `UNMAPPED` (dataset has no process: criticality 3, no
  owner), `AMOUNT_FAILED` (for example `SUM_OF_COLUMN` with no captured rows).
- Skipped (drift) and no-new-rows results are not scored; rules that errored have no result row and are not scored.
- Optional AI briefing per run (`DQ_BUSINESS_RUN_NARRATIVE`): button on the Business Impact page, or every run when
  `NARRATIVE_ON_RUN = TRUE` (AI credits per run).

**AI suggestions** — `SP_SUGGEST_BUSINESS_CONTEXT(dataset_id)` proposes business terms, CDE / PII / value columns and
rule consequences with `AI_COMPLETE`, from metadata only (column names, types, profile groups, rules; no data values).
Suggestions are reviewed and accepted on the Columns tab.

**Agent** — `DQ_BUSINESS_IMPACT_AGENT` (`ai/V3__business_impact_agent.sql`), used by *Business › Ask DQ Agent* through
`SNOWFLAKE.CORTEX.DATA_AGENT_RUN` and available in Snowflake Intelligence:

| Tool | Type | Answers |
|---|---|---|
| `dq_impact_analyst` | Cortex Analyst on `SV_DQ_BUSINESS_IMPACT` (`VW_DQ_BUSINESS_IMPACT`, `VW_DQ_RULE_RESULTS_BUSINESS`, `VW_DQ_KPI_HEALTH`) | Amount at risk, P1 issues, pass rates, KPI health by domain / process / owner / date |
| `business_glossary` | Cortex Search on `CSS_DQ_BUSINESS_GLOSSARY` (`VW_DQ_BUSINESS_GLOSSARY`, 1 h lag) | Meaning of terms, processes, KPIs, rule consequences, documents |
| `get_error_records` | `SP_AGENT_GET_ERROR_RECORDS` (owner rights) | Up to 50 failed rows of a rule in a run, PII columns masked, and why there are none |
| `explain_rule_impact` | `SP_AGENT_EXPLAIN_RULE_IMPACT` (owner rights) | Rule, business mapping, impact model, last outcomes, downstream lineage (Enterprise Edition) |

Notes:
- `CUSTOM_IMPACT_SQL` runs as the framework owner: only trusted users should be able to edit it (same as `unexpected_rows`).
- Masking applies to agent answers only. The app's Error Records page still shows raw rows (owner's rights).
- Analyst and the search service run with the caller's role: `ai/V3` grants them to `DQ_APP_EARLY_ACCESS`.
- Native App: tables, procedures and pages are packaged; the semantic view, search service and agent are not (the
  *Ask DQ Agent* page says so). Whether a Native App can own them was not verified.

---

## Demo & tests

| Script | Covers |
|---|---|
| `demo/00`–`03` | Reset, demo data, framework config, run and results |
| `demo/04a`, `04b` | Failure scenarios (extra rows, attribute mismatch) |
| `demo/05` | Parity client template |
| `demo/06` | AI recommendations |
| `demo/07` | Sample data + rule library setup (datasets 8011 / 8012) |
| `demo/08` | Incremental checks end to end |
| `demo/09` | Schema drift end to end |
| `demo/10` | Referential integrity end to end (orphans, NULL keys, parent filter, `mostly`, broken rule) |
| `demo/11` | Business impact end to end (context, scoring, re-scoring, agent tools with masking, AI suggestions, agent) |

> Authoring rule: procedure bodies are single-quoted strings — never use an apostrophe inside them,
> even in comments (write `do not`, or double it as `''`).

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
| **Jobs** | Project-level (batch) and Dataset-level execution with pre-flight checks (incl. schema drift), scope selection (all/selected/retry-failed), run mode (AUTO/FULL/INCREMENTAL) |
| **Rules / Recommend** | Configure rules; profile a dataset and review AI-recommended rules |
| **Library / Reuse** | Save rule sets as templates and apply them to other datasets with column mapping |
| **Rule Results** | Pass/fail metrics, dimension and severity breakdowns, rule-level detail with a **Captured** count. Selecting a rule (or **View N error records** on Failures Only) opens **Error Records** |
| **Error Records** | Failed rows stored for a dataset / run / rule, or for **All failed rules** of a run: rule column highlighted, search, CSV download, the SQL used, and why a rule has no rows; `unexpected_rows` shows and can run its stored query. **Back to Results** keeps the run |
| **Reconciliation** | SCD2 cross-layer validation display |
| **Schedules** | Snowflake Task schedules and schema-drift email alerts |
| **Business Impact** | Amount at risk, P1 issues, failed records, affected entities and KPIs; impact by process and type; issues ranked by Business Impact Score (open error records or ask the agent); KPI health; trend; AI run briefing and re-scoring |
| **Ask DQ Agent** | Chat with `DQ_BUSINESS_IMPACT_AGENT`: answers in business terms, with the SQL and tables it used |
| **Business Context** | Domains, processes, KPIs, dataset and column mapping, rule impact models, documents, AI suggestions, scoring settings |

Home, Rule Results and Error Records also show the business impact of the current issues, the run, or the rule.

### Error records drill-down

The **Error Records** page (opened from Results or the sidebar) reads the failed rows straight from `DQ_ERRORS.<DATASET>_DQ_FAILURE` (filtered by `DATASET_RUN_ID` and `RULE_CONFIG_ID`); nothing extra is stored.

- **Captured** may be lower than **Unexpected** when `failed_row_count` caps capture; the panel says so. At most 1,000 rows are loaded per view (the CSV has the same rows).
- Rows stored only as `DQ_RECORD` (fallback capture after a schema change) are expanded from the JSON.
- No rows to show, with the reason: aggregate / table / schema checks (observed value shown instead), `ERROR_FLAG = FALSE`, rules skipped by drift or with no new rows, rows removed by retention clean-up.
- The app runs with owner's rights: anyone who can open Results sees the raw failed rows, including sensitive columns. Restrict who gets the app role, or mask the source columns, if that matters.

---

## Key Design Decisions

- **Metadata-driven** — All rules are config rows, not code
- **Parallel execution** — Handler calls run as batched Snowflake async queries; engine checks share one scan per dataset
- **Two-level orchestration** — Dataset-level (`EXECUTE_DQ_RULES_MASTER`) and project-level (`EXECUTE_DQ_RULES_PROJECT`) with batch correlation
- **Separation of concerns** — Metadata in `METADATA` schema, failures in `DQ_ERRORS` schema
- **Incremental support** — Watermark-based windows with per-rule scope (see *Incremental checks*)
- **Schema-drift aware** — Drift is checked before every run; failure tables are written by column name
- **ERROR_FLAG toggle** — Per-rule control to skip failed-record and key capture
- **Full audit trail** — Every step of every rule logged with timestamps and errors
- **Extensible** — Add a new check type with a builder in `SP_DQ_CHECK_ENGINE` (or a standalone handler SP), plus rows in `DQ_EXPECTATION_MASTER` and `DQ_EXPECTATION_HANDLER_MAPPING`
- **Schemachange-compatible** — DDL uses `V` prefix (versioned), procedures use `R__` prefix (repeatable)
- **Dual-mode deployer** — `deploy.py` works both in Snowflake Workspace (OAuth token) and locally (env vars / named connections)
- **Single owner role** — `DWHBI_DEVELOPER` owns the database, warehouse, compute pool and app; `infra/V0.0.0__platform_setup.sql` creates them idempotently
- **RBAC-ready** — `early_access_rollout.sql` provisions role hierarchy with read-only enforcement for consumers
