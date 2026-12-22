# Changelog

All changes made to deploy and sync the DQ Framework across Snowflake accounts.
Apply the same steps in any other account to keep them in sync.

## 2026-12-22 — Verification of the 2026-12-20 features in hpa63785 (role DWHBI_DEVELOPER)

Deployed all phases with `--phase grants` (69 OK, 1 known failure below). `streamlit`: 27 files to `@DQ_FRAMEWORK.APP.DQAPP_EA_SRC`,
app `DQAPP_EA` recreated on `DQM_COMPUTE_POOL_XS`.

**App pages** (Streamlit AppTest against the live account, role DWHBI_DEVELOPER): all 13 pages render with no exceptions.
- Home: business-impact banner (205 USD, 2 P1) and breaking-drift banner (DRIFT_TEST).
- Business Impact: 205 USD at risk, 2 P1, 5 failed records, 1 KPI. Business Context: 7 tabs load.
- Ask DQ Agent: chat answer names Order-to-Cash, 205, Finance Ops, rules 80311/80312.
- Error Records: RI_ORDERS shows 80311 (orders 6, 7) and 80312 with P1 / 130 USD banner. Results: drift notice and drill-down.
- Datasets > Schema on DRIFT_TEST loads. Projects, Rules (incl. Recommend), Rule Library, Jobs, Schedules, Reconciliation unchanged.
- Cosmetic only: Streamlit deprecation of `use_container_width`, pandas `fillna` FutureWarning in `business_context.py:222`.

| Feature | Test | Result |
|---|---|---|
| Orchestrator compile fix | deploy | Pass: all 54 procedures deploy |
| Sample rule library | `demo/07` | Pass |
| Incremental checks (watermark, AUTO/FULL/INCREMENTAL, NEW_VS_ALL uniqueness) | `demo/08` | Pass (runs 65–76) |
| Schema drift (SKIP_BROKEN/BLOCK/WARN, 409, accept baseline, `__V2`, DQ_RECORD, scan) | `demo/09` | Pass |
| Referential integrity check (expectation 28) | `demo/10` | Pass: values match exactly |
| Business impact scoring, multiplier, KPI health | `demo/11` | Pass (run 88: 130 + 75 = 205 USD, P1 score 91.2) |
| AI business-context suggestions, run narrative | `demo/11` | Pass |
| Agent tool `SP_AGENT_GET_ERROR_RECORDS` incl. PII masking | `demo/11` | Pass: `CUSTOMER_ID` = `***MASKED***` |
| Cortex Agent `DQ_BUSINESS_IMPACT_AGENT` (impact + glossary questions) | `demo/11` | Pass: cites Order-to-Cash, 205 USD, Finance Ops, rules 80311/80312, "Billing data contract (demo)" |

**Test comments corrected (code unchanged):**
- `demo/09_schema_drift_test.sql` step 144: `new_changes` counts changes not emailed yet. It stays 3 while email is DISABLED, and no
  duplicate log rows are created (only `SEEN_COUNT` grows).
- `demo/11_business_impact_test.sql` step 92: rule 80313 passes only via `mostly 0.7`, so its 2 captured rows are returned with
  `note` null. The "rule passed" note is only for a passing rule with no captured rows.

**Known open items:**
- `ai/V3__business_impact_agent.sql` grants fail: role `DQ_APP_EARLY_ACCESS` does not exist here (create it in the `infra`
  phase as ACCOUNTADMIN, or skip the grants). The agent itself is created.
- Agent answers vary between runs (e.g. example order 5 instead of 6/7; `system_execute_sql` used instead of `explain_rule_impact`).
- `demo/08` comment says 100 rows; the data has 75.

## 2026-12-20 — Business-aware DQ: business context, impact scoring, Cortex Agent (code only; not yet deployed)

Failed rules are now valued in business terms (process, KPI, owner, amount at risk, Business Impact Score 0–100, tier
P1–P4), and a Cortex Agent explains how error records affect the business. See README → *Business-aware DQ*.

| File | Change |
|---|---|
| `ddl_dml/V1.9.2__business_context.sql` | **New**, additive. Tables `DQ_BUSINESS_DOMAIN`, `_PROCESS`, `_KPI`, `DQ_DATASET_BUSINESS_MAP`, `DQ_COLUMN_BUSINESS_MAP`, `DQ_RULE_BUSINESS_IMPACT`, `DQ_BUSINESS_IMPACT_RESULTS`, `DQ_BUSINESS_RUN_NARRATIVE`, `DQ_BUSINESS_CONTEXT_SUGGESTIONS`, `DQ_BUSINESS_DOCS`, `DQ_BUSINESS_SETTINGS` (seeded, existing values kept), sequence `BIZ_ID_SEQ`. Views `VW_DQ_BUSINESS_IMPACT`, `VW_DQ_RULE_RESULTS_BUSINESS`, `VW_DQ_KPI_HEALTH`, `VW_DQ_BUSINESS_GLOSSARY`. Named V1.9.2 because `deploy.py` sorts scripts as text |
| `procedures/R__sp_business_impact.sql` | **New**. `SP_SCORE_BUSINESS_IMPACT(run [, narrative])`: impact models FIXED_PER_RECORD / SUM_OF_COLUMN (captured rows, `DQ_RECORD` fallback, extrapolated when capped) / FIXED_PER_FAILURE / CUSTOM_SQL / NONE, impacted entities from `DQ_FAILED_ROW_KEYS`, weighted score, tiers; re-scoring replaces the run's rows; optional AI_COMPLETE briefing. `SP_SUGGEST_BUSINESS_CONTEXT(dataset)`: AI suggestions from metadata only |
| `procedures/R__sp_business_agent_tools.sql` | **New**, owner rights. `SP_AGENT_GET_ERROR_RECORDS` (max 50 rows, PII columns masked, reason when there are none), `SP_AGENT_EXPLAIN_RULE_IMPACT` (mapping, model, last outcomes, `GET_LINEAGE` downstream, gaps) |
| `procedures/R__execute_dq_rules_master.sql` | New best-effort step `BUSINESS_IMPACT` after the watermark when a rule failed; never changes the return code |
| `ai/V1__semantic_view.sql`, `V2__glossary_search.sql`, `V3__business_impact_agent.sql` | **New**. `SV_DQ_BUSINESS_IMPACT`, `CSS_DQ_BUSINESS_GLOSSARY`, `DQ_BUSINESS_IMPACT_AGENT` (Analyst, Search, 2 procedure tools) and grants to `DQ_APP_EARLY_ACCESS` |
| `utility/deploy.py` | New phase `ai` between `procedures` and `streamlit` |
| `app/pages/business_context.py`, `business_impact.py`, `ask_agent.py` | **New** pages in a *Business* nav group. Ask DQ Agent calls `SNOWFLAKE.CORTEX.DATA_AGENT_RUN` |
| `app/pages/home.py`, `results.py`, `error_records.py` | Business impact banner (7 days / run) and per-rule consequence, owner and next action |
| `app/shared/db.py`, `app/streamlit_app.py`, `app/snowflake.yml` | `business_settings()`, `agent_fqn()`; pages registered and added to artifacts |
| `demo/11_business_impact_test.sql` | **New** end-to-end test on dataset 8031 (after `demo/10`) |
| `README.md` | *Business-aware DQ* section, phase table, folder layout, pages |
| `dq_native_app/` | Rebuilt (`build.py` passes). Tables, procedures and pages are packaged; `ai/` is not |

**Verified locally (no Snowflake objects created; nothing deployed in `sz51262`):**
- Score, tier and extrapolation functions on sample inputs.
- `SP_SCORE_BUSINESS_IMPACT` main flow against a mocked session. SUM_OF_COLUMN: 300 over 2 of 4 captured rows extrapolates to 600. Plus 7 × 4 FIXED_PER_RECORD and a rule with no model: total 628, NO_MODEL status, one multi-row insert.
- All new Python bodies parse. The master body still has no unpaired apostrophes. No 3.11-incompatible f-strings were found: no 3.11 interpreter was available, so this was checked with a tokenizer.
- The agent spec parses as YAML with the 4 tools and their resources. `split_statements` gives the expected statements for every new SQL file.
- The three pages ran under Streamlit `AppTest` with a stubbed session, with no exceptions:
  - metrics 640 USD / 1 P1 / 7 records;
  - the NO_MODEL warning;
  - the chat round trip rendered text, a table and SQL from a canned `DATA_AGENT_RUN` response.

**Not verified:**
- Nothing was run in Snowflake. The semantic view, search service and agent DDL follow the current docs (`CREATE SEMANTIC VIEW`, `CREATE CORTEX SEARCH SERVICE`, agent spec with `generic` tools and `type: procedure` resources) but were not compiled.
- The non-streaming `DATA_AGENT_RUN` response shape is parsed defensively but was not seen live.
- Whether a Native App can own an agent, semantic view or search service.

**Deploy in the target account** (as `DWHBI_DEVELOPER`):
1. `deploy.py --phase tables`, then `--phase procedures`.
2. `--phase ai`.
3. `--phase streamlit`, then `--phase grants`.
4. Run `demo/10` (if not already run), then `demo/11`.
5. Then verified queries can be added to the semantic view and the agent evaluated with the agent-studio tools.

## 2026-12-20 — Error Records page (code only; not yet deployed)

The error-records drill-down moved from Results (inline panel / dialog) to its own sidebar page, **Results › Error Records**.

| File | Change |
|---|---|
| `app/pages/error_records.py` | **New.** Dataset, run and rule filters (rules that failed in the run, with captured counts, plus **All failed rules**). Single rule: the records panel from the previous entry. All failed rules: every stored record of the run with Rule / Expectation columns, KPIs, search, paging, CSV. Preselected from `st.session_state["er_ctx"]`; **Back to Results** returns to the same dataset and run |
| `app/pages/results.py` | Panel and dialog removed. Selecting a rule, a card button, or **Open error records for all N failed rules** switches to Error Records with the context. Restores dataset / run on Back |
| `app/shared/db.py` | `load_run_error_records()` for all rules of a run; shared `_clean_records()` |
| `app/streamlit_app.py`, `app/snowflake.yml` | Page registered in `PAGE_MAP` and the Results nav group; `pages/error_records.py` added to `artifacts` |
| `dq_native_app/build.py` | Results nav-line patch updated for the new entry (the build matches that line exactly); rebuilt |
| `README.md` | App pages table |

**Verified locally (Streamlit `AppTest`, stubbed session):** preselected rule 80311 shows its 2 rows with `CUSTOMER_ID` first; All failed rules shows 3 rows from 2 rules; Back sets Results with dataset 8031 / run 7. No exceptions. Files parse; `build.py` passes.

**Not verified:** the app was not opened in Snowflake. Deploy with `deploy.py --phase streamlit` then `--phase grants`.

## 2026-12-20 — Results: drill down from a rule to its error records (code only; not yet deployed)

Results showed only counts; the failed rows stored in `DQ_ERRORS.<DATASET>_DQ_FAILURE` were not visible in the app. App change only, no DDL or procedure change.

| File | Change |
|---|---|
| `app/shared/db.py` | `failure_table()` (same name as the engine / handlers), `captured_counts()` (rows stored per rule for a run), `load_error_records()` (bound parameters, 1,000-row cap, expands `DQ_RECORD`-only rows, hides the audit columns), `error_records_sql()` |
| `app/pages/results.py` | Results query adds dataset name, observed value, `ERROR_FLAG`, `failed_row_count`, `CHECK_LEVEL`. **Captured** column; All Results rows are selectable and open the error-records panel; Failures Only cards get **View N error records** (dialog). Panel: rows checked / unexpected / captured, rule column first and highlighted, search, paging, CSV download, SQL; explains why there are no rows (aggregate / table / schema check, capture off, drift skip, no new rows, retention). `unexpected_rows`: stored query plus **Run it (first 100 rows)** |
| `app/shared/helpers.py` | `dialog()` takes an optional `width` |
| `README.md` | Rule Results row and *Error records drill-down* section |
| `dq_native_app/` | Rebuilt (`build.py` passes; `db.py` resolves the failure table in the app database) |

**Notes:** the app runs with owner's rights, so every app user sees raw failed rows (possible PII). The `unexpected_rows` **Run it** button executes the stored rule query as the app owner (limited to 100 rows).

**Verified in `ju33535`:** the loader against a mocked session (table name, bound parameters, `DQ_RECORD` fallback, audit columns hidden); the new results-query expressions on inline data (valid, invalid and NULL KWARGS / VARIANT). The files parse.

**Not verified:** the app was not opened (no `DQ_FRAMEWORK` in this account). Deploy with `deploy.py --phase streamlit` then `--phase grants`, run `demo/10`, and open Results › RI_ORDERS: rule 80311 should show orders 6 and 7.

## 2026-12-20 — Referential integrity check, new INTEGRITY dimension (code only; not yet deployed)

New expectation **28 `expect_column_values_to_exist_in_parent_table`** (dimension `INTEGRITY`, check type `REFERENTIAL_INTEGRITY_CHECK`, `CHECK_LEVEL` `ROW`). A row fails when its value is not NULL and is missing from the parent table's key column. Runs in `SP_DQ_CHECK_ENGINE` (41 of 46 checks now). See README → *Referential integrity*.

| File | Change |
|---|---|
| `procedures/R__sp_dq_check_engine.sql` | New builder kind `ref` (`b_ref_integrity`, `parent_table`, `ident`, `_scan_ref`). Counts come from one `LEFT JOIN` per rule against `SELECT DISTINCT` parent keys; the row condition (`NOT IN (subquery)`) is used only in `WHERE` clauses, so failed keys, failed rows (`SP_CAPTURE_FAILED_ROWS`), top-20 orphan values, `mostly`, `failed_row_count` and `ERROR_FLAG` work as for row checks. NULL values are `MISSING_COUNT`; percent is of non-null values. A bad parent table marks only that rule ERROR |
| `ddl_dml/V1.1.0__seed_metadata.sql` | Master row 28, mapping row → `SP_DQ_CHECK_ENGINE` / `v2.0`, arguments 227–232 (`column`, `parent_table`, `parent_field`, `parent_filter`, `mostly`, `failed_row_count`) |
| `app/pages/home.py` | `INTEGRITY` colour in the dimension donut. The Rules page needs no change: dimensions and the argument form come from the seed |
| `procedures/R__sp_recommend_dq_rules.sql` | Check added to `AI_EXCLUDED` (the profile has no parent table to propose) |
| `demo/10_referential_integrity_test.sql` | **New** end-to-end test on dataset 8031 (`DQ_SAMPLE.RI_ORDERS` → `RI_CUSTOMER`) |
| `README.md`, `dq_native_app/README.md` | Check documented; app consumers must also grant SELECT on the parent table |
| `dq_native_app/` | Rebuilt (`build.py` passes) |

**Design notes:**
- Why a separate query: `COUNT_IF(x NOT IN (SELECT ...))` inside the shared scan fails with "Unsupported subquery type cannot be evaluated" (confirmed in `ju33535`).
- Parent argument names avoid "column" / "key": `SP_CHECK_SCHEMA_DRIFT` and `SP_ACCEPT_SCHEMA_BASELINE` treat such arguments as columns of the dataset, which would report the parent column as a dropped child column.
- Typed-in parent table / field names are upper-cased unless double-quoted (Snowflake identifier resolution).
- Single-column keys only.

**Verified in `ju33535`** (inline data, no objects created): the generated count query and row condition on a QUERY-type source with duplicate and NULL parent keys and a `parent_filter` give total 6 / missing 1 / orphans 2, and the `WHERE` condition returns the same 2 rows. The Python body parses; identifier parsing rejects empty, `a..b` and 4-part names.

**Not verified:** not deployed or called (no `DQ_FRAMEWORK` in this account). Deploy with `--phase seed` and `--phase procedures` (and `--phase streamlit`, `--phase grants` for the colour), then run `demo/10`.

## 2026-12-20 — Check engine covers families B–D: 40 of 45 checks in one procedure (code only; not yet deployed)

Extends the row-check engine (entry below) and renames it **`SP_DQ_ROW_CHECK` → `SP_DQ_CHECK_ENGINE`** (`procedures/R__sp_dq_check_engine.sql`; the old name was never deployed, so there is no wrapper).

| Change | Detail |
|---|---|
| Builder kinds | Row (failure condition), aggregate (metric expressions in the same scan, evaluated in Python), aggregate with follow-up query (mode, distinct sets), two-pass (z-score), schema (evaluated from the zero-row `DESCRIBE`, no data scan) |
| Moved to the engine (23) | min, max, mean, median, stdev, sum, unique value count, proportion non-null, proportion unique, most common value in set, distinct values in / contain / equal set, z-score, values recent, values of type, row count between / equal, column exists, column count between / equal, columns to match set / ordered list |
| Kept as handlers (5) | uniqueness, compound uniqueness, `unexpected_rows`, row count = source file, row count = other table (an SCD reconciliation, ~400 lines) |
| `R__sp_unexpected_rows_check.sql` | Dataset names are replaced only after `FROM` / `JOIN`, so a column or string literal with the same name as a dataset is no longer rewritten |
| `R__execute_dq_rules_master.sql` | Engine name constant only |
| `V1.1.0__seed_metadata.sql` | 40 mapping rows → `SP_DQ_CHECK_ENGINE` / `v2.0` |
| `README.md` | *Check engine* section replaces *Row-check engine* |
| `dq_native_app/` | Rebuilt |

**Fixes that come with it** (old behaviour confirmed in Snowflake where noted):
- Ordered-list check counted no mismatch when the table had extra or missing trailing columns (`IF (NULL != 'X')` is not true in Snowflake Scripting; confirmed). Now each such position is a mismatch.
- Z-score and data-type checks on NUMBER columns used `TRY_CAST(<number> AS FLOAT)` / `TRY_CAST(<number> AS <type>)`, which Snowflake rejects (confirmed earlier); the engine parses the text form.
- Aggregate checks on text columns called the undefined `KANJI_TO_NUMERIC`; now `TRY_TO_DOUBLE`.
- `unexpected_rows` substitution, above.

**Verified in `db06592`** (inline data, no objects created):
- Metrics: min, max, mean, median, stdev, sum, distinct count, non-null count, row count and freshness (UTC and Asia/Kolkata) are identical to the old handlers' SQL; 14 pass/fail decisions, including strict bounds at the boundary, match the old rules.
- Follow-up queries: modes and observed distinct values match the old queries; ties_okay and missing / extra value sets behave as before.
- Z-score: pass 1 (mean 22, stddev 43.6) and pass 2 counts (double-sided and one-sided, non-numeric values) match.
- Data type: row condition counts match for NUMBER, DATE, FLOAT; the type-compatibility matrix gives the old outcomes.
- Schema: 15 of 17 cases match; the 2 differences are the ordered-list fix.
- A mixed scan (row + 2 aggregates + row count) and the new `unexpected_rows` pattern ran and returned the expected values.
- Python bodies parse, quotes balanced, `build.py` passes.

**Not verified:** the procedures were not deployed or called. Deploy with `--phase seed` and `--phase procedures`, then run `demo/03`, `demo/07`, `demo/08` and `demo/09`.

## 2026-12-20 — Row-check engine: 17 row-level checks in one procedure, one scan per dataset (code only; not yet deployed)

**Problem:** 44 handlers repeated the same config load, rule parsing, ~22 single-row audit writes, result insert, failure-table create (the parallel race) and capture code; 62% of handler lines were duplicated. Each row rule scanned the source on its own. `expect_column_values_to_be_in_given_format` was mapped to `SP_DATE_FORMAT_CHECK`, which never existed.

| File | Change |
|---|---|
| `procedures/R__sp_dq_row_check.sql` | **New** `SP_DQ_ROW_CHECK(RULES ARRAY)` (Python). Builders for 17 expectations reproduce the old failure conditions. One `COUNT_IF` scan for all rules in a call (chunks of 50); per-rule result rows with bound parameters; failed keys and rows as before; failure table created once per call; audit buffered into one insert; a broken rule is retried alone and marked ERROR without failing the others. Fills `MISSING_COUNT`, `OBSERVED_VALUE` and the top 20 failing values (`PARTIAL_UNEXPECTED_COUNTS`) consistently for every check |
| `procedures/R__execute_dq_rules_master.sql` | Rules whose `SP_NAME` is `SP_DQ_ROW_CHECK` are sent as one call per scope group (full / incremental); results are counted like any handler. Other handlers unchanged. The rule payload now includes `VALIDATION_NAME` |
| `ddl_dml/V1.1.0__seed_metadata.sql` | 17 mapping rows now `SP_DQ_ROW_CHECK` / `v2.0`. New expectation 27 `expect_column_values_to_be_in_given_format` (arguments `column`, `format`, `mostly`, `failed_row_count`), so it appears on the Rules page |
| `README.md` | *Row-check engine* section |
| `dq_native_app/` | Rebuilt |

Old handler procedures are kept and still deployed (rollback = mapping row back to the old `SP_NAME`). No change to how rules are configured in the app.

**Fixes that come with it:** numeric checks on text columns use `TRY_TO_DOUBLE` instead of the undefined `KANJI_TO_NUMERIC`; multicolumn sum on NUMBER columns no longer uses `TRY_CAST` (which Snowflake rejects for numbers); `expect_column_values_to_be_null` on numeric columns no longer fails on `COALESCE(<number>, '')`; date-format check works.

**Verified in `db06592`** (inline data, no objects created): for 27 cases covering all 16 migrated checks (NULL/blank, strict bounds, quotes in set values, regex backslashes, match_on any/all, every ignore_row_if variant, JSON-string value_set), the engine's conditions give the same counts as the old handlers' conditions, including missing counts. The batched 5-rule scan, failing-value summary and failed-key queries the engine builds ran and returned the expected values. The engine and main procedure Python parse; no unpaired quotes; `build.py` passes.

**Not verified:** the procedures were not deployed or called (no framework in this account). Run `demo/03`, `demo/07` and `demo/08` after deploying.

## 2026-12-20 — unexpected_rows: store the query for the failing rows instead of copying them (code only; not yet deployed)

**Problem:** `SP_UNEXPECTED_ROWS_CHECK` copied whatever columns the custom query returned into the dataset's shared `DQ_ERRORS.<DATASET>_DQ_FAILURE` table. Join or aggregate queries added unrelated columns to the table the other rules use, and the handler's own `CREATE TABLE IF NOT EXISTS` raced with parallel rules.

| File | Change |
|---|---|
| `procedures/Handlers/R__sp_unexpected_rows_check.sql` | Failure-table create and insert removed. When the rule fails, the resolved query (dataset names replaced by their tables) is stored in `DQ_RULE_RESULTS.RESULTS:failed_rows_sql`; audit step `CAPTURE_FAILED_ROWS_SQL`. `RESULTS:failed_records_table` is no longer set for this rule. Counts, pass/fail and the column metrics are unchanged |
| `app/pages/results.py` | Failures Only: "Query to see the failing rows" expander with the stored SQL |
| `README.md` | Check-type table note |
| `dq_native_app/` | Rebuilt |

The query runs with the viewer's own role, so seeing the rows needs SELECT on the source table. Results show the query as of the run; the data may have changed since.

**Not verified:** not deployed or executed. The handler body has no unpaired quotes; `results.py` compiles; `build.py` passes.

## 2026-12-20 — Uniqueness checks: one-pass aggregate and NEW_VS_ALL scope for incremental runs (code only; not yet deployed)

**Problem:** both uniqueness handlers ran a window function (`COUNT() OVER` / `ROW_NUMBER() OVER (PARTITION BY key)`) over every row, repeated for counts, failed keys, failed rows and value counts. In incremental runs they defaulted to the whole table (cost of a full scan every run, old duplicates re-captured daily), and the `INCREMENTAL` scope missed a new row that duplicates an old one.

| File | Change |
|---|---|
| `procedures/R__execute_dq_rules_master.sql` | New scope `NEW_VS_ALL`, the default for `expect_column_values_to_be_unique` and `expect_compound_columns_to_be_unique` in incremental runs (was FULL). Passed to handlers as `UNIQ_SCOPE`; results are tagged INCREMENTAL with the window; empty windows are `NO_NEW_ROWS`. `INCR_SCOPE = 'NEW_VS_ALL'` on another rule means INCREMENTAL |
| `procedures/Handlers/R__sp_uniqueness_check.sql` | One key aggregate (`GROUP BY col`) for counts, value counts, failed keys and failed rows. `NEW_VS_ALL`: keys of the window counted across the whole table; reports window rows; captures the window rows and their older copies |
| `procedures/Handlers/R__sp_compound_columns_unique_check.sql` | Same design with `GROUP BY cols`; `EQUAL_NULL` matching unless `ignore_row_if = ANY_VALUE_IS_MISSING`. The pre-V1.8 `IS_INCREMENTAL` / `LAST_VALIDATED_TIMESTAMP` filter removed. Failed rows/keys now include every copy of a duplicated key (before: copies after the first) |
| `app/pages/rules.py` | Scope option "New rows vs whole table" and help text |
| `demo/08_incremental_test.sql` | Step 10: rule 80117 (ROW_ID unique) with a new-vs-old duplicate, a new-vs-new pair and an old-only pair under NEW_VS_ALL, INCREMENTAL and FULL |
| `README.md` | *Incremental checks*: uniqueness scopes, clustering / search optimization note |
| `dq_native_app/` | Rebuilt |

No DDL: `INCR_SCOPE` is VARCHAR(20). `DETAILS:uniqueness_scope` records the scope a result used.

**Behaviour changes:** incremental runs no longer report duplicates whose copies are all old (full runs still do; set scope `FULL` to keep them on every run). Compound failure capture now stores every copy of a duplicated key.

**Verified in `db06592`** (inline data, no objects created): the SQL the handlers now build was rebuilt in Python with the same concatenation and executed. FULL counts equal the old window-function logic (single: 11/5/3/6; compound: 9/0/4 for NEVER, 7/2/3 for ANY_VALUE_IS_MISSING). NEW_VS_ALL catches new-vs-old, new-vs-new and NULL-key duplicates and skips old-only ones; INCREMENTAL misses new-vs-old as expected. The procedures themselves were not deployed or called; the single-quoted bodies have no unpaired quotes and the main procedure Python parses.

## 2026-12-20 — Schema drift: one alert per change, failing tasks, auto-accept INFO, fail-closed check (code only; not yet deployed or tested)

Four gaps in the V1.9.0 drift handling of scheduled jobs:

| Gap | Fix |
|---|---|
| A drift that stays open sent an email on every scheduled run | `DQ_SCHEMA_DRIFT_LOG.ALERTED_AT`. Scheduled runs and the daily scan only email changes with `ALERTED_AT` NULL and set it only when `SP_SEND_DQ_ALERT` returns `SENT` (DISABLED/FAILED are retried) |
| A drift run showed as succeeded in task history | The scheduled-run wrapper logs the run and then raises when rules were skipped/blocked by drift (dataset 409, or a project with a `schema_drift` count) or the run errored. Rule failures and WARN drift stay green. Project runs with drift are logged as `SCHEMA_DRIFT`. Tasks get `SUSPEND_TASK_AFTER_NUM_FAILURES = 0` (Snowflake's default of 10 would otherwise suspend the schedule) |
| INFO changes stayed OPEN forever | When a run or scan finds only INFO changes, the live schema becomes the baseline (`BASELINE_SOURCE = 'AUTO_INFO'`) and the changes are closed as `ACCEPTED` by `AUTO_INFO`. Per-dataset opt-out `DQ_DATASET.AUTO_ACCEPT_INFO_DRIFT` |
| A failed drift check ran all rules as if there were no drift | `SP_CHECK_SCHEMA_DRIFT` returns `CHECK_FAILED` on any error instead of raising, and logs an OPEN `CHECK_FAILED` change (without resolving the other open changes). The main procedure blocks the run (409) unless the policy is `WARN`, also when the procedure call itself fails |

| File | Change |
|---|---|
| `ddl_dml/V1.9.1__schema_drift_alerting.sql` | **New**, additive: `DQ_SCHEMA_DRIFT_LOG.ALERTED_AT`, `DQ_DATASET.AUTO_ACCEPT_INFO_DRIFT`. Named V1.9.1, not V1.10.0, because `deploy.py` sorts the scripts as text |
| `procedures/R__sp_schema_drift.sql` | `SP_CHECK_SCHEMA_DRIFT`: fail-closed wrapper, auto-accept of INFO, an OPEN `CHECK_FAILED` row is closed by the next successful check. `SP_SCHEMA_DRIFT_SCAN`: de-duplicated by `ALERTED_AT` instead of "first seen in this scan", lists auto-accepted changes, counts `check_failed` |
| `procedures/R__execute_dq_rules_master.sql` | Blocks on `CHECK_FAILED` unless WARN; logs `CHECK_FAILED` to the drift log when the check call fails; `check_error` in `DRIFT_SUMMARY` and the skipped-rule details |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | Wrapper: de-duplicated email, raise after logging, project drift status. `SP_MANAGE_DQ_SCHEDULES`: `SUSPEND_TASK_AFTER_NUM_FAILURES = 0` |
| `app/pages/datasets.py` | Schema view: CHECK_FAILED message (no Accept button), auto-accept toggle saved with the policy, `ALERTED_AT` in drift history, policy help text |
| `app/pages/jobs.py`, `app/pages/results.py` | Pre-flight and run banner for `CHECK_FAILED` |
| `README.md` | *Schema drift* section updated |
| `dq_native_app/` | Rebuilt (`build.py` checks pass) |

**Deploy in the target account** (as `DWHBI_DEVELOPER`): `deploy.py --phase tables` (V1.9.1 must run before the procedures: `SP_CHECK_SCHEMA_DRIFT` reads `AUTO_ACCEPT_INFO_DRIFT`, and without the column every check returns CHECK_FAILED and blocks runs), then `--phase procedures`, `--phase streamlit`, `--phase grants`. Then `CALL SP_MANAGE_DQ_SCHEDULES()` once so existing schedule tasks are recreated with `SUSPEND_TASK_AFTER_NUM_FAILURES = 0`.

Behaviour changes to know: scheduled runs that **error** now also fail the task (before, every run was green). Drift changes that were already OPEN have `ALERTED_AT` NULL, so they are emailed one more time after deploy.

**Not verified:** nothing deployed or executed. Checked: all edited Python bodies parse; the main procedure body has no unpaired apostrophes; the three app pages compile; `build.py` passes; `SUSPEND_TASK_AFTER_NUM_FAILURES = 0` confirmed in the Snowflake docs. `demo/09_schema_drift_test.sql` does not cover the new behaviour yet.

## 2026-12-20 — Fix: orchestrator failed to compile (deployed in `hpa63785`)

**Problem:** `procedures/R__execute_dq_rules_master.sql` failed with `syntax error line 817 at position 25 unexpected 't'`. The procedure body is a single-quoted string, so the apostrophe in a Python comment (`PARSE_JSON isn't allowed …`) ended the string early.

| File | Change |
|---|---|
| `procedures/R__execute_dq_rules_master.sql` | Comment reworded to `is not allowed` |
| `dq_native_app/app/scripts/framework.sql` | Same comment fixed in the Native App copy |

**Check:** All `AS '…'` bodies under `procedures/`, `ddl_dml/` and `dq_native_app/` were scanned for unescaped `'`, and no other cases were found. `deploy.py --phase procedures` then ran with 51/51 OK. A test run of dataset 9011 returned 200, with run mode `FULL` and drift status `BASELINE_CREATED`.

**Rule for future edits:** Inside single-quoted procedure bodies, don't use apostrophes, even in comments. Write `do not` / `is not`, or double them (`''`).

## 2026-12-20 — Schema drift detection and schema-safe failure tables (code only; not yet deployed or tested)

Replaces the "Upcoming" plan entry. Decisions:
- Default policy is `SKIP_BROKEN`.
- Alerts are email only.
- Snowflake's built-in `SCHEMA_CHANGE_*` checks are not used: they need Enterprise Edition and table ownership, and don't work in the Native App.

See README → *Schema drift*.

**Problem fixed:**
- Nothing detected schema changes before a run.
- Failure tables were written with a positional `INSERT … SELECT *`. An added or dropped source column made the insert fail, so the rule's result was lost and the run ended in ERROR. Reordered columns put data in the wrong columns without any error.

| File | Change |
|---|---|
| `ddl_dml/V1.9.0__schema_drift.sql` | **New**, additive. Tables `DQ_DATASET_SCHEMA_BASELINE`, `DQ_SCHEMA_DRIFT_LOG` and `DQ_ALERT_CONFIG` (seeded with a disabled `SCHEMA_DRIFT` row). New columns `DQ_DATASET.DRIFT_POLICY`, `DQ_RULE_RESULTS.SKIP_REASON`, `DQ_DATASET_RUN_LOG.DRIFT_STATUS` / `DRIFT_SUMMARY` |
| `procedures/R__sp_schema_drift.sql` | **New**. `SP_CHECK_SCHEMA_DRIFT` finds added, dropped, renamed, type-changed and reordered columns and a missing source, plus the rules, keys and incremental column each change affects, with BREAKING/INFO severity; it upserts the drift log. `SP_ACCEPT_SCHEMA_BASELINE` updates the baseline, closes open changes and can remap rule columns. `SP_SEND_DQ_ALERT` (never raises). `SP_SCHEMA_DRIFT_SCAN`. Task `TASK_DQ_SCHEMA_DRIFT_SCAN`, daily at 06:00 UTC, created suspended |
| `procedures/R__sp_capture_failed_rows.sql` | **New** `SP_CAPTURE_FAILED_ROWS`. Takes the handler's old INSERT text and inserts by column name. Adds new source columns, a `<COL>__V2` column on a type change, and `DQ_RECORD` VARIANT with the full row. If the typed insert fails, it stores `DQ_RECORD` only; if that also fails, it logs a WARNING and returns -1. Never raises |
| `procedures/Handlers/*` (21 with failure capture) | `EXECUTE IMMEDIATE v_sql` for the failure-table insert replaced by `CALL SP_CAPTURE_FAILED_ROWS(:v_sql) INTO :v_capture_rows`, so a capture problem no longer turns the rule into ERROR. **Bug fix in `R__sp_null_only_check.sql`:** it created and inserted into a bare `<DATASET>_DQ_FAILURE` in the session's current schema instead of `DQ_ERRORS` |
| `procedures/R__execute_dq_rules_master.sql` | New `SCHEMA_DRIFT_CHECK` step before the rules run. Applies `WARN` / `SKIP_BROKEN` / `BLOCK`; skipped rules get `SKIP_REASON = 'SCHEMA_DRIFT'` result rows. New run status `SCHEMA_DRIFT` and return code 409 (ERROR still takes priority). Writes `DRIFT_STATUS` / `DRIFT_SUMMARY`. The watermark doesn't move when rules were skipped |
| `procedures/R__execute_dq_rules_project.sql` | Return code 409 is counted as failed with a `SCHEMA_DRIFT` status, and the summary has a `schema_drift` count |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | Scheduled-run wrapper: run status `SCHEMA_DRIFT`, and one email per scheduled run that found BREAKING drift |
| `app/pages/datasets.py` | New **Schema** view: drift status, the changes and affected rules, policy, **Accept new schema** with mapping for renamed or dropped columns, baseline vs current columns, drift history. Create New has a policy choice and saves the baseline when the dataset is created |
| `app/pages/jobs.py` | Pre-flight runs the drift check and says what the run will do; handles code 409; run history shows `SCHEMA_DRIFT` |
| `app/pages/results.py` | Drift banner for the run; `SKIPPED (DRIFT)` status; skipped rules left out of the pass rate and charts |
| `app/pages/home.py` | Banner for open BREAKING drift |
| `app/pages/schedules.py` | **Schema drift alerts**: integration, recipients, on/off, test email |
| `dq_native_app/` | Rebuilt. The scan task is dropped like the retention task; the drift check and capture are included |
| `demo/09_schema_drift_test.sql` | **New** end-to-end test on dataset 8021, a copy of TEST_DATA |
| `README.md` | New *Schema drift* section, including the one-time email setup |

**Deploy in the target account** (as `DWHBI_DEVELOPER`, after the V1.8.0 entry below):
1. `python utility/deploy.py --phase tables` (adds V1.9.0, redeploys V1.4.0)
2. `--phase procedures`
3. `--phase streamlit`, then `--phase grants`
4. Optional, as an ACCOUNTADMIN: create the email integration and resume the scan task (README → *Schema drift*)
5. Run `demo/09_schema_drift_test.sql`

Existing datasets get their baseline on the first check after deploy. Existing failure tables gain `DQ_RECORD` the next time a failing row is captured; existing data isn't migrated.

**Not verified:** nothing has been deployed or executed (account `cj85942` has no `DQ_FRAMEWORK`). What was checked:
- all Python bodies compile;
- the drift diff logic passed a local test with a mocked session: rename, drop, add and type change, with the right severity and affected rules;
- `OBJECT_CONSTRUCT_KEEP_NULL(s.*)` and `DESCRIBE RESULT '<query_id>'` were tried on Snowflake;
- `build.py` passes its checks.

## 2026-12-20 — Incremental DQ checks (code only; not yet deployed or tested)

Before this change, every run checked the whole table. The orchestrator never passed `IS_INCREMENTAL`, the date column or a watermark to the handlers, `MAX_VALIDATED_TIMESTAMP` was never written, and only 17 of the 44 handler files had a filter step. See README → *Incremental checks*.

| File | Change |
|---|---|
| `ddl_dml/V1.8.0__incremental_dq.sql` | **New**, additive. Table `DQ_DATASET_WATERMARK`. New columns: `DQ_DATASET.INCR_LOOKBACK_MINUTES` / `FULL_RUN_EVERY_DAYS`, `DQ_RULE_CONFIG.INCR_SCOPE`, `DQ_DATASET_RUN_LOG.RUN_MODE` / `WINDOW_START` / `WINDOW_END` / `ROWS_IN_WINDOW` / `RULES_SKIPPED`, `DQ_RULE_RESULTS.RUN_MODE` / `WINDOW_START` / `WINDOW_END` / `NO_NEW_ROWS`. New function `FN_DQ_WINDOW_SOURCE(SRC, RULE)` and view `VW_DQ_RULE_RESULTS_CUMULATIVE` |
| `procedures/R__execute_dq_rules_master.sql` | New parameter `P_MODE` (`AUTO` / `FULL` / `INCREMENTAL`, default `AUTO`); the old 3-argument overload is dropped. Fixes the window once per run (end capped at the current time) and gives each rule a scope based on `CHECK_LEVEL` and `INCR_SCOPE`. Empty windows are recorded as `NO_NEW_ROWS` instead of calling the handler. Tags results with their scope, writes run mode and window to the run log, and MERGEs the watermark unless the run ended in ERROR. Selective runs re-check the last window and don't move the watermark |
| `procedures/R__execute_dq_rules_project.sql` | New `P_MODE`, passed to each dataset run; the old 2-argument overload is dropped |
| `procedures/Handlers/*` (36 of 44) | Every `v_from_clause :=` goes through `FN_DQ_WINDOW_SOURCE(…, RULE)`, so the main query and failed-row capture both use the window. "Full load" log message now says whether the window was applied. Not changed: the 4 schema handlers, other-table recon, source-file count, unexpected_rows (always full), and the column-count-equal handler (its source is a schema, not a table) |
| `app/pages/datasets.py` | *Incremental checks* card on **Create New**, and the same card in a new **Incremental Settings** view for existing datasets, which also shows the watermark and can reset it with confirmation. Card fields: toggle, date column (DATE/TIMESTAMP only), look-back, full-run cadence |
| `app/pages/rules.py` | Scope selector on Add Rule and a per-rule scope editor, both shown only for incremental datasets |
| `app/pages/jobs.py` | Run-mode choice for dataset and project runs; shows the watermark, the window checked, and mode in run history |
| `app/pages/results.py` | Run mode and window banner, Scope column, `NO NEW ROWS` status. Pass rate and charts leave out rules with no new rows. New "Since the last full run" section from the cumulative view |
| `app/pages/home.py` | Recent Executions labels incremental runs and hides runs where every rule had no new rows |
| `dq_native_app/build.py` | Qualifies `CREATE FUNCTION`. Only `ACCOUNT_USAGE` cost views go into `SP_ENABLE_COST_VIEWS`; before, every view did. Rebuilt `app/scripts/framework.sql` and `app/streamlit/` |
| `demo/08_incremental_test.sql` | **New** end-to-end test on dataset 8011. Covers: first full run, new rows, no new rows, late row within the look-back, ERROR run keeps the watermark, selective run, forced full run, project run, cumulative view |

**Deploy in the target account** (as `DWHBI_DEVELOPER`):
1. `python utility/deploy.py --phase tables`, which includes V1.8.0
2. `--phase procedures`
3. `--phase streamlit`, then `--phase grants`
4. Run `demo/07_sample_library_setup.sql` if it hasn't been run yet, then `demo/08_incremental_test.sql`

If you deploy with schemachange instead, V1.8.0 must run before the procedures, because the handlers call `FN_DQ_WINDOW_SOURCE`.

**Not verified:** nothing has been deployed or executed. Account `cj85942` has no `DQ_FRAMEWORK`. The window expression was checked with a plain SELECT; the Python bodies compile; `build.py` passes its checks.

Found while writing the test: `sample_data/test_data.csv` has a `CREATED_AT` of `9999-12-31`. Uncapped, it would have become the watermark and stopped all later incremental checks, which is why the window end is capped at the current time.

## 2026-12-15 — Native App package `dq_native_app/` (account `hpa63785`)

**New** `dq_native_app/`: packages the framework as a Snowflake Native App. The repo stays the
development source; `python dq_native_app/build.py` regenerates `app/scripts/framework.sql` and
`app/streamlit/` from `ddl_dml/`, `procedures/` and `app/`. See `dq_native_app/README.md`.

| Item | Detail |
|---|---|
| Objects | Package `DQ_NATIVE_APP_PKG` (INTERNAL), test app `DQ_NATIVE_APP` (debug). `DATA_QUALITY_MANAGEMENT_PKG_V2` not touched |
| Access model | Procedures run as **owner** in the app. Restricted caller's rights was ruled out: it can't write to the app's own tables (docs, *Use owner's rights and restricted caller's rights in an app*). Consumers grant source data via a database role: `GRANT DATABASE ROLE <db>.DQ_READER TO APPLICATION <app>` |
| Manifest | v1; requests `EXECUTE TASK`, `SNOWFLAKE.CORTEX_USER`, `SNOWFLAKE.USAGE_VIEWER`; default Streamlit `core.dq_app` (warehouse runtime) |
| Build rewrites | No `USE` (not allowed in setup scripts); objects qualified with `METADATA.`; `EXECUTE AS CALLER` → `OWNER`; V1.4 role grants and V1.2 retention task dropped; V1.6 cost views moved into `SP_ENABLE_COST_VIEWS()`; `db.py` uses `CURRENT_DATABASE()`; cost-dashboard link removed |
| Verified in `DQ_NATIVE_APP` | Install and upgrade (data kept); 53 procedures, 24 tables, seeds 26/45; profiler (500 rows); DQ run (EMAIL not-null 50 failures, SCORE 0–100 78 failures, `DQ_ERRORS.CUSTOMERS_DQ_FAILURE` 128 rows); recommender with AI (8 rules); rule library `SAVE_TEMPLATES`; cost log rows; 5 cost views after `USAGE_VIEWER` |
| Not verified | Streamlit UI inside the app; scheduled tasks (`EXECUTE TASK` needs ACCOUNTADMIN) |

Test source `DQ_NA_TEST_SRC` (500-row `SALES.CUSTOMERS`) was created for this and granted to the app.

Workspace note: `snow app run` fails on the Workspace stage mount ("Directory not empty" in `output/deploy`);
run it from a local copy (`/tmp`) as described in `dq_native_app/README.md`.

## 2026-12-15 — Sync missing changes (account `hpa63785`)

Cost dashboard (`dashboard/dq-cost.dash`) was empty: `DQ_COST_QUERY_LOG` had 0 rows because the deployed
procedures predated cost logging. Deployed as `DWHBI_DEVELOPER` (placeholders → `DQ_FRAMEWORK` / `METADATA` / `DQ_ERRORS`):

| File | Result |
|---|---|
| `ddl_dml/V1.7.0__rule_library.sql` | Created `DQ_RULE_TEMPLATE`, `DQ_RULE_SET`, `DQ_RULE_SET_MEMBER`; added `TEMPLATE_ID`, `TEMPLATE_VERSION`, `COLUMN_MAP`, `IS_OVERRIDDEN` to `DQ_RULE_CONFIG` |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | Redeployed `SP_DQ_SCHEDULED_RUN_WRAPPER`, `SP_MANAGE_DQ_SCHEDULES` (task `QUERY_TAG`). No rows in `DQ_SCHEDULE_CONFIG`, so no tasks to reconcile |
| `procedures/R__execute_dq_rules_master.sql` | Redeployed (cost logging + pandas). **Fix:** `PACKAGES = ('snowflake-snowpark-python[pandas]')` is rejected here ("invalid value … for property 'PACKAGES'"); now `('snowflake-snowpark-python', 'pandas')` |
| `procedures/R__sp_data_profiler.sql`, `R__sp_recommend_dq_rules.sql` | Redeployed (cost logging) |
| `procedures/R__sp_rule_library.sql` | **New** here: `SP_RULE_LIBRARY` |
| `procedures/R__sp_recommend_dq_rules.sql` | **Changed.** When AI_COMPLETE fails because the caller's per-user AI quota is exhausted (`MY_BUDGET_SUMMARY()` shows `BLOCKED`, or the error mentions "quota"), `note` now says "Your AI quota is exhausted until <reset> UTC …" instead of the raw error; the Recommend page shows it as a warning. Other AI errors keep "AI step skipped: …" |

Already in place: V1.6.0 cost views, `SNOWFLAKE.USAGE_VIEWER` grant, regex handler fixes.
App: `ALTER STREAMLIT DQ_FRAMEWORK.APP.DQAPP_EA SET ARTIFACT_REPOSITORIES = (snowflake.snowpark.pypi_shared_repository)`
— without it, uv package install failed with 401 (`pyproject.toml` allows `streamlit>=1.54.0`). Re-apply after
`CREATE OR REPLACE STREAMLIT` / `deploy.py --phase streamlit`.

Cost tiles fill only for runs after this deploy (plus up to ~8 h `ACCOUNT_USAGE` delay). App query credits stay
near zero: the app's queries (~70 ms) are below `QUERY_ATTRIBUTION_HISTORY`'s threshold.

## 2026-12-15 — Fresh-account bootstrap, single owner role, rule-library demo (account `xk88075`)

### One-command deploy on a fresh account

`python utility/deploy.py --phase all` now creates everything from nothing (verified: 57/57 OK) and
makes **`DWHBI_DEVELOPER`** the owner of every object.

| File | Change |
|---|---|
| `infra/V0.0.0__platform_setup.sql` | **New.** Idempotent bootstrap (ACCOUNTADMIN): role `DWHBI_DEVELOPER` (→ `SYSADMIN`), functional roles `DQ_DEVELOPER` / `DQ_APP_OWNER` / `DQ_APP_EARLY_ACCESS`, warehouse `DWHBI_DEVELOPER_WH` (XS, 60 s), compute pool `DQM_COMPUTE_POOL_XS` (`CPU_X64_XS`, 1 node, 300 s), DB `DQ_FRAMEWORK` + `METADATA` / `DQ_ERRORS` / `APP`, `EXECUTE TASK`, `SNOWFLAKE.USAGE_VIEWER`, ownership transfer of existing objects (`COPY CURRENT GRANTS`) |
| `utility/deploy.py` | Phases `infra → tables → seed → procedures → streamlit → grants`; `infra`/`grants` run as `ACCOUNTADMIN`, the rest as `DWHBI_DEVELOPER` (secondary roles off) so it owns what it creates; grants the role to the deploying user. New `streamlit` phase uploads `app/` artifacts to `@DQ_FRAMEWORK.APP.DQAPP_EA_SRC` and runs `CREATE OR REPLACE STREAMLIT DQ_FRAMEWORK.APP.DQAPP_EA` on the pool/warehouse. `procedures` phase now also deploys `R__sp_rule_library.sql`, `R__sp_data_profiler.sql`, `R__sp_recommend_dq_rules.sql`. Runs on a Workspace kernel (no `__file__`, kernel `sys.argv`, no `sys.exit`); skips comment-only statements ("Empty SQL statement"); accepts `--phase X` |
| `early_access_rollout.sql` | Grant file reworked for the owner model: `DQ_EARLY_ACCESS_MONITOR` now on `DWHBI_DEVELOPER_WH` (separate `DQ_APP_EARLY_WH` and the `ALTER STREAMLIT … SET QUERY_WAREHOUSE` override removed), app + future-Streamlit USAGE for `DQ_APP_EARLY_ACCESS`, `DQ_ERRORS`/`APP` schema usage, `SAMPLE_DATA` grants skipped when that DB doesn't exist. Run by deploy phase `grants` |
| `app/snowflake.yml` | App grant → `DQ_APP_EARLY_ACCESS` |
| `ddl_dml/V1.0.0__create_framework_tables.sql` | `CREATE DATABASE` removed (done in `infra`, avoids granting `CREATE DATABASE` to the owner role) |
| `ddl_dml/V1.2.0__data_retention_policies.sql` | Procedure body wrapped in `$$` (was split at `;`); task warehouse `COMPUTE_WH` → `DWHBI_DEVELOPER_WH` |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | `GRANT EXECUTE TASK ON ACCOUNT` moved to `infra` (account-level; schema owner can't grant it) |
| `ddl_dml/V1.7.0__rule_library.sql` | `ADD COLUMN IS_OVERRIDDEN … DEFAULT` guarded — failed with "ambiguous column" on re-run |
| `README.md` | Platform & ownership model, prerequisites, phase table, folder layout, where to update the cost-dashboard link |

After `--phase streamlit` alone, also run `--phase grants` (`CREATE OR REPLACE STREAMLIT` drops app grants).

### Rule-library demo data

- **New** `demo/07_sample_library_setup.sql` (idempotent, run as `DWHBI_DEVELOPER`): loads
  `sample_data/test_data.csv` into `DQ_FRAMEWORK.DQ_SAMPLE.TEST_DATA` (dataset 8011, project 801) with
  rules 80111 (`EMAIL` not null) and 80112 (`SCORE` 0–100), plus `DQ_SAMPLE.CUSTOMER_PROFILE`
  (dataset 8012, `EMAIL` renamed `CONTACT_EMAIL`) as a `REUSE` target. Schema is `DQ_SAMPLE` because
  `SAMPLE` is a reserved word.
- Verified: `SAVE_TEMPLATES` → rule set `SAMPLE_STANDARD`; `REUSE` preview gives SCORE `VALID` (92 %),
  EMAIL `NEEDS_MAPPING`; apply with `{'EMAIL':'CONTACT_EMAIL'}` creates linked rules 80113/80114;
  re-run reports `DUPLICATE`.

### App UI

- `pages/home.py`: cost-dashboard button moved from above the KPI cards into the page header
  (right side, subtle outlined "Cost dashboard ↗" link).
- `shared/helpers.py`: `sticky_header(..., link=(label, url))` optional header link (HTML-escaped).
- `shared/style.py`: `.sh-right`, `.sh-link` styles.

### Light / dark theme support

Viewers can pick **Light**, **Dark** or **Use system setting** in the app's ⋮ → Settings menu
(system follows the OS/browser preference). Dark stays the default look.

| File | Change |
|---|---|
| `app/.streamlit/config.toml` | `[theme.dark]` (previous colours) + `[theme.light]`, each with a sidebar section; shared `primaryColor`/`linkColor` on `[theme]`. Replaces the dark-only lock |
| `app/shared/style.py` | `DARK` / `LIGHT` palettes; `inject_css()` emits the `:root` variables for the active mode (`st.context.theme.type`). Dark-only literals (header, sidebar text/nav, dividers, code colours, KPI borders) now use variables. New `theme_type()` / `palette()` helpers |
| `app/shared/helpers.py` | `SEV_CSS` (CSS vars) and `sev_hex()`; table status/severity colours come from the active palette |
| `app/shared/charts.py` | Axis, legend, label and pass/fail colours from `palette()` |
| `app/pages/home.py`, `app/pages/jobs.py` | Severity/status/progress colours use CSS variables |
| `app/streamlit_app.py` | Logo switches per mode; sidebar stat dots/dividers use variables |
| `app/assets/tiger_analytics_logo_dark.svg` | **New.** Dark-text logo for light mode (added to `snowflake.yml` artifacts) |

Notes: dimension donut colours are shared mid-tones (unchanged). Whether the app follows
Snowsight's own Light/Dark/Auto appearance: confirmed — the native theme follows it.

**Live switching (no reboot):** `st.context.theme` only refreshes on a rerun, so changing the
Snowsight appearance left the custom colours on the old mode until the app was rebooted.
`shared/style.py` now mounts an invisible CCv2 component (`watch_theme()`, key `theme_watcher`)
whose JS re-runs on every theme change, reads the live `--st-background-color`, and reports
`light`/`dark` only when it differs from what Python rendered — one automatic rerun repaints CSS,
logo and charts. `theme_type()` prefers that value, then `st.context.theme`, then dark.

### Duplicate code removed

- `DATA QUALITY APP (EA)/` folder deleted — it was an older copy of `app/` (no Reuse/Library pages).
  `app/` is the only app source; `deploy.py --phase streamlit` deploys it as `DQ_FRAMEWORK.APP.DQAPP_EA`.
  Supersedes the earlier note "keep both folders identical". Use `app/streamlit_app.py` for Workspace **Run**.
- `ddl_dml/V1.4.0__scheduled_tasks.sql`: `SP_MANAGE_DQ_SCHEDULES` was defined twice; the first
  (direct `EXECUTE_DQ_RULES_*` calls, no run logging) was always overwritten by the second. Removed the
  first; the remaining one calls `SP_DQ_SCHEDULED_RUN_WRAPPER`. Redeployed and verified.
- `Misc/` kept as-is (copies of root-level files, kept for reference).

### Known issues / to do in this account

- `COST_DASHBOARD_URL` still points to account `ibptmkf/cs15635`; publish the dashboard here and update it.
- First run of a new dataset with ≥2 rules can return `400`: parallel handlers race to create
  `<DATASET>_DQ_FAILURE` ("already exists"). Second run is fine. Handlers not yet fixed.
- `DQ_SCHEDULE_CONFIG.WAREHOUSE` defaults to `DQ_EXECUTION_WH`, which doesn't exist here.
- `early_access_rollout.sql` still creates `TEST_USER` with a hard-coded password on every grants run.

## 2026-12-15 — Cost observability, orchestrator fix, demo setup (account `lt16645`)

### Cost observability (new)

Credits are attributed by **query ID**, not only by session tag: owner's-rights procedures can't
`ALTER SESSION SET QUERY_TAG`, and session tags can't separate rules that run in parallel.

| File | Change |
|---|---|
| `ddl_dml/V1.6.0__cost_observability.sql` | **New.** Table `DQ_COST_QUERY_LOG`; views `V_DQ_COST_EXECUTIONS`, `V_DQ_COST_BY_COMPONENT`, `V_DQ_COST_BY_RULE`, `V_DQ_AI_USAGE` (input/output tokens, AI credits), `V_DQ_APP_POOL_CREDITS` |
| `procedures/R__sp_data_profiler.sql` | Logs a `ROOT` anchor (component `PROFILER`) |
| `procedures/R__sp_recommend_dq_rules.sql` | Logs a `ROOT` anchor (`AI_RECOMMEND`) and the AI_COMPLETE query ID (`AI` anchor) |
| `procedures/R__execute_dq_rules_master.sql` | Logs a `ROOT` anchor (`DQ_RUN`) and each rule handler CALL ID (`RULE` anchor) |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | Generated tasks get `QUERY_TAG = {"app":"DQ_FRAMEWORK","component":"SCHEDULE",...}` |
| `app/shared/db.py` | App session sets `QUERY_TAG = {"app":"DQ_FRAMEWORK","component":"APP"}` |
| `app/pages/cost.py` | **New** "Cost" page (Observability group): KPIs by component, daily trend, top datasets, top rules, AI usage by model, compute-pool credits |
| `app/streamlit_app.py`, `app/snowflake.yml` | Register the Cost page / add `pages/cost.py` to artifacts |

Logging is best-effort: a failed cost-log insert never fails the DQ work.

Grant required (run as `ACCOUNTADMIN`):
```sql
GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE DWHBI_DEVELOPER;
```

Limits: compute credits appear after up to ~8 h (`QUERY_ATTRIBUTION_HISTORY`), AI credits after
minutes; warehouse idle time and cloud-services credits are not attributed; the compute pool is
reported per pool only; runs before this change have no log rows.

Verified here: AI usage (7,906 input / 2,196 output tokens, 0.034 credits) and compute-pool credits
show in the views; compute rows pending the attribution delay.

### Cost dashboard linked from Home; Cost page removed

- Dashboard is now `dashboard/dq-cost.dash` (shared artifact
  https://app.snowflake.com/ibptmkf/cs15635/#/artifact/37b38972-a514-4fe6-8c07-c2397223a174).
  Adds sparklines on credit KPIs, and USD/INR cost cards plus a COST column using this account's
  compute rate from `ORGANIZATION_USAGE.RATE_SHEET_DAILY` and an *INR per USD* control.
- `pages/cost.py` removed from both app folders (nav entry and `snowflake.yml` artifact too).
- `pages/home.py`: "Open DQ cost dashboard" button (`COST_DASHBOARD_URL`). **The other account
  needs its own dashboard artifact URL here** — artifact links are account-specific.

### Cost reporting moved to a Snowflake dashboard

- **New** `dashboards/dq_cost.dash` ("DQ Framework Cost"), built on the V1.6.0 cost views:
  scorecards (Profiler, AI recommend, DQ runs, App queries, App compute pool), daily credits by
  component, top datasets, most expensive rules, AI usage by model, compute-pool trend, notes tile
  with a link to the app.
- Filters: cascading **Project → Dataset** (from `DQ_DATASET`) and **Date** range (default last 30 days).
  App queries and the compute pool follow the date filter only (no dataset).
- `app/pages/cost.py` (both app folders) now only points to the dashboard. Set `COST_DASHBOARD_URL`
  after sharing the dashboard.
- Viewers need SELECT on `DQ_FRAMEWORK.METADATA`, `SNOWFLAKE.USAGE_VIEWER`, and a warehouse
  (dashboard queries run with the viewer's role).

### `DATA QUALITY APP (EA)/` folder brought up to date with `app/`

Workspace **Run** on `DATA QUALITY APP (EA)/streamlit_app.py` launched an old copy (no Recommend tab,
Cost page, onboarding profiling or crash fixes). All code files were copied from `app/`; its own
`snowflake.yml` keeps its title/warehouse/pool, with `artifacts` extended to every page and shared
module. Keep both folders identical from now on (or use `app/` only).

### Bug fix — Rules page crashed on a missing source table

`app/pages/rules.py`: column lookups (`get_columns_with_types` for the arguments form, `get_columns`
for recon source/target and the other-table picker) are now guarded. A missing or inaccessible
table shows a warning instead of crashing the page. Triggered by dataset 9012 pointing to
`PRISM_MDM_DEMO.CONFORMED.CUSTOMER_MASTER`, which isn't created (see Demo › Open).

### Bug fix — orchestrator could not fetch rules

`EXECUTE_DQ_RULES_MASTER` calls `.to_pandas()` but declared only `snowflake-snowpark-python`, so
every run failed at `RULES_FETCHING` ("Optional dependency: 'pandas' is not installed").
`PACKAGES` is now `('snowflake-snowpark-python[pandas]')`. **Apply in the other account too**
(it may only work there by luck of the resolved package set).

### Demo

- `demo/03_run_and_results.sql`: removed the invalid `CALL ... EXECUTE_DQ_RULES_(901, 2);` line.
- `PRISM_MDM_DEMO` created here via `demo/00`–`03` (owned by `DWHBI_DEVELOPER`). Dataset 9011
  (PRODUCT_MASTER) runs and passes.
- **Open:** in `demo/01_demo_data_pass.sql` the CUSTOMER tables (`CORE.MDM_CUSTOMER`,
  `CONFORMED.CUSTOMER_MASTER`) are commented out, but the `COMMENT ON ... CUSTOMER_MASTER` lines
  at the end are not, so the script errors there and dataset 9012 errors in every project run.
  Left as-is (looks intentional/in progress) — uncomment the tables or the comment lines.

## 2026-12-14 — AI rule recommender & onboarding (built in the other account, deployed here 2026-12-15)

| Area | Change |
|---|---|
| `procedures/R__sp_data_profiler.sql` | Ported V2 profiler with fixes: no `overwrite` fallback (history wipe), 0–1 vs % alert-scale bug, config-driven paths, cheaper unique counts, top values (≤50 distinct), min/max length, column comments, PII masking of samples, Python 3.11, bound parameters, 1M-row sampling. New optional `P_SOURCE` param to profile an unregistered dataset; old 2-arg signature dropped |
| `procedures/R__sp_recommend_dq_rules.sql` | **New.** Column grouping (ID/MEASURE/CATEGORICAL/TEXT/TEMPORAL/BOOLEAN), heuristic candidates incl. SCD recon detection for CORE/CONFORMED pairs, AI_COMPLETE (`claude-sonnet-4-5`, temp 0) with catalog-constrained JSON schema, validation (catalog, columns, required kwargs, duplicates), dry-run pass rate, rejection feedback |
| `ddl_dml/V1.5.0__profiler_and_recommendations.sql` | Profiler tables + `DQ_RULE_RECOMMENDATIONS` |
| `procedures/R__execute_dq_rules_master.sql` | Fixed escaping of backslashes/quotes when passing rule JSON to handlers |
| `procedures/Handlers/R__sp_regex_*` | Escape backslashes in patterns (`CHR(92)`), so `\d`, `\s` work |
| `app/pages/recommend.py`, `app/pages/rules.py` | **New** "Recommend" tab: profile → recommend → review/edit → accept/reject |
| `app/pages/datasets.py` | Onboarding profiles first; inserts into `DQ_DATASET` only on success. Errors show failed step + run ID with an audit-log expander |
| `demo/01`, `demo/02`, `demo/06_ai_recommend.sql` | Column/dataset descriptions for the AI; reset clears recommendations; replay script |

## 2026-12-15 — Initial deployment to account `lt16645`

### Account objects created (run as `ACCOUNTADMIN`)

These match the names used in the primary account so `app/snowflake.yml` works unchanged.

```sql
CREATE ROLE IF NOT EXISTS DWHBI_DEVELOPER
  COMMENT = 'DQ Framework developer/owner role (synced with other account)';
GRANT ROLE DWHBI_DEVELOPER TO ROLE SYSADMIN;
GRANT ROLE DWHBI_DEVELOPER TO USER ASLAM;

CREATE WAREHOUSE IF NOT EXISTS DWHBI_DEVELOPER_WH
  WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60 AUTO_RESUME = TRUE INITIALLY_SUSPENDED = TRUE;
GRANT USAGE, OPERATE, MONITOR ON WAREHOUSE DWHBI_DEVELOPER_WH TO ROLE DWHBI_DEVELOPER;

CREATE COMPUTE POOL IF NOT EXISTS DQM_COMPUTE_POOL_XS
  MIN_NODES = 1 MAX_NODES = 1 INSTANCE_FAMILY = CPU_X64_XS
  AUTO_SUSPEND_SECS = 300 AUTO_RESUME = TRUE INITIALLY_SUSPENDED = TRUE;
GRANT USAGE, MONITOR ON COMPUTE POOL DQM_COMPUTE_POOL_XS TO ROLE DWHBI_DEVELOPER;

GRANT CREATE DATABASE, EXECUTE TASK, EXECUTE MANAGED TASK ON ACCOUNT TO ROLE DWHBI_DEVELOPER;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE DWHBI_DEVELOPER;  -- needed for AI rule recommendations
```

### Database (run as `DWHBI_DEVELOPER`, which owns it)

```sql
USE ROLE DWHBI_DEVELOPER;
USE WAREHOUSE DWHBI_DEVELOPER_WH;
CREATE DATABASE IF NOT EXISTS DQ_FRAMEWORK;
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.METADATA;
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.DQ_ERRORS;
CREATE SCHEMA IF NOT EXISTS DQ_FRAMEWORK.APP;
```

### Backend scripts deployed (as `DWHBI_DEVELOPER`)

Placeholders substituted: `{{framework_db}}` → `DQ_FRAMEWORK`, `{{framework_schema}}` → `METADATA`, `{{error_schema}}` → `DQ_ERRORS`.

Order:
1. `ddl_dml/V1.0.0` → `V1.5.0` (version order)
2. `procedures/R__execute_dq_rules_master.sql`, `R__execute_dq_rules_project.sql`
3. `procedures/R__sp_data_profiler.sql`, `R__sp_recommend_dq_rules.sql`
   (note: `utility/deploy.py` does **not** include these two — run them manually)
4. `procedures/Handlers/R__*.sql` (all 45)

Result: 20 metadata tables, 51 procedures, 45 handler mappings, 26 expectations seeded.

### Script issues found

| File | Issue | Workaround used | Status in repo |
|---|---|---|---|
| `ddl_dml/V1.2.0__data_retention_policies.sql` | `SP_DATA_RETENTION_CLEANUP` body not wrapped in `$$`, so it fails in snow CLI / `deploy.py` (`unexpected '<EOF>'`) | Ran a temp copy with `AS $$ … END; $$;` | **Not fixed** |
| `ddl_dml/V1.2.0__data_retention_policies.sql` | `TASK_DATA_RETENTION_CLEANUP` uses `WAREHOUSE = COMPUTE_WH`; `DWHBI_DEVELOPER` has no grant on it | Temp copy used `DWHBI_DEVELOPER_WH` | **Not fixed** |
| `ddl_dml/V1.4.0__scheduled_tasks.sql` | Trailing grants target `DQ_DEVELOPER` / `DQ_APP_OWNER`, which don't exist in this account | Ignored — all objects before the grants were created; `DWHBI_DEVELOPER` owns the schema and has `EXECUTE TASK` | **Not fixed** |
| `ddl_dml/V1.1.0__seed_metadata.sql` | Seeds 26 expectations while README lists 45 check types | None — compare with primary account / regenerate via `utility/gen_seed.py` | Open |

The retention task was created **suspended**. To enable:
```sql
ALTER TASK DQ_FRAMEWORK.METADATA.TASK_DATA_RETENTION_CLEANUP RESUME;
```

### Code change

- `app/snowflake.yml`: added `pages/recommend.py` to `artifacts` (it is imported by `pages/rules.py`; without it the Rules page fails on import). Warehouse, compute pool, and grants unchanged.
- `DATA QUALITY APP (EA)/` folder: not modified.

### Streamlit app deployed

```bash
cd app
snow streamlit deploy --replace --role DWHBI_DEVELOPER --warehouse DWHBI_DEVELOPER_WH
```

- Object: `DQ_FRAMEWORK.APP.DQAPP_EA` (owner `DWHBI_DEVELOPER`)
- Warehouse `DWHBI_DEVELOPER_WH`, compute pool `DQM_COMPUTE_POOL_XS`, runtime `SYSTEM$ST_CONTAINER_RUNTIME_PY3_11`

### To sync the other account

- [ ] Apply the `app/snowflake.yml` artifacts change (`pages/recommend.py`, `pages/cost.py`)
- [ ] `GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE DWHBI_DEVELOPER;`
- [ ] Deploy `ddl_dml/V1.6.0__cost_observability.sql`
- [ ] Redeploy `R__sp_data_profiler`, `R__sp_recommend_dq_rules`, `R__execute_dq_rules_master` (cost logging + pandas fix) and `V1.4.0` (task QUERY_TAG)
- [ ] Redeploy the app with `snow streamlit deploy --replace`
- [ ] Open `dashboard/dq-cost.dash`, save/share it in that account, and set `COST_DASHBOARD_URL` in `pages/home.py` to its artifact link
- [ ] Optionally fix V1.2 in the repo (`$$` wrapping, task warehouse) so both accounts deploy from identical scripts
