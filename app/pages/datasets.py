# Datasets CRUD page for DQ Framework app
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import pandas as pd
from shared.db import (session, FQN, get_databases, get_schemas, get_tables, get_columns,
                       get_columns_with_types)
from shared.helpers import empty_state, search_df, paginate, sticky_header


def page():
    sticky_header("Configuration &rsaquo; Datasets", "Register and manage datasets")

    @st.cache_data(ttl=60)
    def load_datasets():
        return session.sql(
            f"SELECT d.DATASET_ID,d.PROJECT_ID,p.PROJECT_NAME,"
            f"d.DATASET_TYPE,d.DATASET_NAME,d.DATABASE_NAME,"
            f"d.SCHEMA_NAME,d.TABLE_NAME,d.CREATED_BY,d.CREATED_TIMESTAMP "
            f"FROM {FQN}.DQ_DATASET d "
            f"LEFT JOIN {FQN}.DQ_PROJECTS p ON d.PROJECT_ID = p.PROJECT_ID "
            f"ORDER BY d.CREATED_TIMESTAMP DESC"
        ).to_pandas()

    @st.cache_data(ttl=60)
    def load_projects_for_ds():
        return session.sql(
            f"SELECT PROJECT_ID,PROJECT_NAME FROM {FQN}.DQ_PROJECTS ORDER BY PROJECT_NAME"
        ).to_pandas()

    datasets_df = load_datasets()
    projects_df = load_projects_for_ds()
    proj_options = (dict(zip(projects_df["PROJECT_NAME"], projects_df["PROJECT_ID"]))
                    if not projects_df.empty else {})

    # Use session-state-driven view switching instead of st.tabs to prevent
    # the view from resetting to the dataset list when widgets on Create rerun.
    if "ds_view" not in st.session_state:
        st.session_state.ds_view = "list"

    col_list, col_new, col_incr, col_schema = st.columns([1, 1, 1, 1])
    with col_list:
        if st.button("\U0001f4cb  All Datasets", use_container_width=True,
                     type="primary" if st.session_state.ds_view == "list" else "secondary"):
            st.session_state.ds_view = "list"
            st.rerun()
    with col_new:
        if st.button("\u2795  Create New", use_container_width=True,
                     type="primary" if st.session_state.ds_view == "create" else "secondary"):
            st.session_state.ds_view = "create"
            st.rerun()
    with col_incr:
        if st.button("\u23f1\ufe0f  Incremental Settings", use_container_width=True,
                     type="primary" if st.session_state.ds_view == "incremental" else "secondary"):
            st.session_state.ds_view = "incremental"
            st.rerun()
    with col_schema:
        if st.button("\U0001f9ec  Schema", use_container_width=True,
                     type="primary" if st.session_state.ds_view == "schema" else "secondary"):
            st.session_state.ds_view = "schema"
            st.rerun()

    st.divider()

    if st.session_state.ds_view == "list":
        if datasets_df.empty:
            empty_state("\U0001f4e6", "No datasets yet",
                        "Link a table or SQL query to start writing rules.")
        else:
            srch = st.text_input("\U0001f50d  Search datasets\u2026", label_visibility="collapsed",
                                 key="ds_search", placeholder="Name, database, table\u2026")
            filtered = search_df(datasets_df, srch)
            st.caption(f"{len(filtered)} of {len(datasets_df)} datasets")
            page_df = paginate(filtered, "datasets")
            st.dataframe(page_df, use_container_width=True, hide_index=True,
                column_config={
                    "DATASET_ID":    st.column_config.NumberColumn("ID", width=55),
                    "PROJECT_NAME":  st.column_config.TextColumn("Project", width=130),
                    "DATASET_TYPE":  st.column_config.TextColumn("Type", width=80),
                    "DATASET_NAME":  st.column_config.TextColumn("Name", width=160),
                    "DATABASE_NAME": st.column_config.TextColumn("Database", width=120),
                    "SCHEMA_NAME":   st.column_config.TextColumn("Schema", width=120),
                    "TABLE_NAME":    st.column_config.TextColumn("Table", width=130),
                    "CREATED_TIMESTAMP": st.column_config.DatetimeColumn(
                        "Created", format="MMM DD, YYYY"),
                    "PROJECT_ID":    None,
                    "CREATED_BY":    None,
                })

    elif st.session_state.ds_view == "create":
        if not proj_options:
            st.warning("\u26a0\ufe0f  No projects found \u2014 create a project first.")
        else:
            st.markdown('<div class="card"><div class="card-title">\U0001f4e6  Dataset Details</div>',
                        unsafe_allow_html=True)

            d_project = st.selectbox("Project *", list(proj_options.keys()), key="ds_project")
            d_type = st.selectbox(
                "Dataset Type *", ["TABLE", "QUERY"],
                help="TABLE = direct table \u00b7 QUERY = custom SQL. "
                     "(Reconciliation is now a rule: add 'expect_table_row_count_to_equal_other_table'.)",
            )
            d_name = st.text_input("Dataset Name *", placeholder="e.g., Customer Master")
            d_desc = st.text_area("Description", placeholder="What data does this contain?",
                                  height=70)

            d_db = d_schema_val = d_table = d_custom_sql = None
            d_pk = []

            if d_type == "TABLE":
                st.markdown(
                    '<div class="card-title" style="margin-top:1rem">\U0001f5c4\ufe0f  Source Location</div>',
                    unsafe_allow_html=True)
                c1, c2, c3 = st.columns(3)
                with c1: d_db = st.selectbox("Database *", get_databases(), key="ds_db")
                with c2:
                    d_schema_val = st.selectbox("Schema *",
                        get_schemas(d_db) if d_db else [], key="ds_schema")
                with c3:
                    d_table = st.selectbox("Table *",
                        get_tables(d_db, d_schema_val) if d_db and d_schema_val else [],
                        key="ds_table")
                if d_db and d_schema_val and d_table:
                    d_pk = st.multiselect("Primary Key Columns",
                                          options=get_columns(d_db, d_schema_val, d_table),
                                          key="ds_pk",
                                          help="Columns that uniquely identify each row")

            elif d_type == "QUERY":
                d_custom_sql = st.text_area("Custom SQL Query *",
                    placeholder="SELECT * FROM schema.table WHERE \u2026", height=150, key="ds_sql")

            st.markdown('</div>', unsafe_allow_html=True)

            d_incr, d_incr_col, d_lookback, d_full_every = _incremental_inputs(
                "new", d_type, d_db, d_schema_val, d_table)
            d_policy = POLICY_OPTIONS[st.selectbox("If the source schema changes", list(POLICY_OPTIONS.keys()),
                                                   help=POLICY_HELP, key="ds_policy")]

            if st.button("\u2728  Create Dataset", use_container_width=True, type="primary"):
                if not d_name.strip():
                    st.error("\u274c  Dataset Name is required.")
                elif d_type == "TABLE" and not (d_db and d_schema_val and d_table):
                    st.error("\u274c  Database, Schema, and Table are all required.")
                elif d_type == "QUERY" and not d_custom_sql:
                    st.error("\u274c  Custom SQL is required.")
                elif d_incr and not d_incr_col:
                    st.error("\u274c  Pick the date / timestamp column for incremental checks.")
                else:
                    try:
                        pid = int(proj_options[d_project])
                        pk_json = json_lib.dumps({"primary_key": [k.upper() for k in d_pk]}) if d_pk else None
                        nid = int(session.sql(
                            f"SELECT COALESCE(MAX(DATASET_ID),0)+1 n FROM {FQN}.DQ_DATASET"
                        ).to_pandas()["N"][0])
                        ds_vals = {
                            "DATASET_NAME": d_name.strip().upper(), "DATASET_TYPE": d_type,
                            "DATABASE_NAME": (d_db or "").upper() or None,
                            "SCHEMA_NAME": (d_schema_val or "").upper() or None,
                            "TABLE_NAME": (d_table or "").upper() or None,
                            "CUSTOM_SQL": d_custom_sql or None,
                            "DATASET_DESCRIPTION": d_desc.strip().capitalize() or None,
                        }
                        # Final onboarding step: profile first; register the dataset only if profiling succeeds
                        prof = None
                        with st.spinner("Profiling dataset\u2026"):
                            try:
                                prof = json_lib.loads(session.sql(
                                    f"CALL {FQN}.SP_DATA_PROFILER(?, 1000000, PARSE_JSON(?))",
                                    params=[nid, json_lib.dumps(ds_vals)]).collect()[0][0])
                            except Exception as call_err:
                                st.error(f"\u274c  Profiling could not start \u2014 dataset not created: {call_err}")
                        if prof is None:
                            pass
                        elif prof.get("status") != "SUCCESS":
                            run_ref = prof.get("run_id") or "\u2014"
                            st.error(f"\u274c  Profiling failed at step **{prof.get('step', 'UNKNOWN')}** \u2014 "
                                     f"dataset not created: {prof.get('error') or prof.get('reason') or prof}"
                                     f"  \n`run_id: {run_ref}`")
                            if prof.get("run_id"):
                                with st.expander("Profiler audit log for this run"):
                                    st.dataframe(session.sql(
                                        f"SELECT STEP, STATUS, MESSAGE, LOG_TIMESTAMP "
                                        f"FROM {FQN}.PROFILER_AUDIT_LOGS WHERE RUN_ID = ? ORDER BY LOG_TIMESTAMP",
                                        params=[prof["run_id"]]).to_pandas(),
                                        use_container_width=True, hide_index=True)
                        else:
                            session.sql(
                                f"INSERT INTO {FQN}.DQ_DATASET "
                                f"(DATASET_ID,PROJECT_ID,DATASET_TYPE,DATASET_NAME,DATABASE_NAME,"
                                f"SCHEMA_NAME,TABLE_NAME,CUSTOM_SQL,PRIMARY_KEY_COLUMNS,"
                                f"DATASET_DESCRIPTION,IS_INCREMENTAL,INCR_DATE_COLUMN_1,INCR_LOOKBACK_MINUTES,"
                                f"FULL_RUN_EVERY_DAYS,DRIFT_POLICY,CREATED_BY,CREATED_TIMESTAMP) "
                                f"VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,CURRENT_USER(),CURRENT_TIMESTAMP())",
                                params=[nid, pid, d_type, ds_vals["DATASET_NAME"], ds_vals["DATABASE_NAME"],
                                        ds_vals["SCHEMA_NAME"], ds_vals["TABLE_NAME"], ds_vals["CUSTOM_SQL"],
                                        pk_json, ds_vals["DATASET_DESCRIPTION"],
                                        d_incr, d_incr_col if d_incr else None,
                                        d_lookback if d_incr else None,
                                        (d_full_every or None) if d_incr else None, d_policy],
                            ).collect()
                            # Schema baseline for drift detection (V1.9.0); a failure here doesn't block creation
                            try:
                                session.sql(f"CALL {FQN}.SP_ACCEPT_SCHEMA_BASELINE(?, NULL, 'CREATED')",
                                            params=[nid]).collect()
                            except Exception as base_err:
                                st.warning(f"\u26a0\ufe0f  Schema baseline not saved; the first run will create it: {base_err}")
                            st.success(f"\u2705  Dataset **{d_name.upper()}** created \u2014 ID {nid} \u00b7 "
                                       f"profiled {prof['columns']} columns over {prof['profiled_rows']:,} rows")
                            load_datasets.clear()
                            st.session_state.ds_view = "list"
                            st.rerun()
                    except Exception as e:
                        st.error(f"\u274c  {e}")

    elif st.session_state.ds_view == "incremental":
        _incremental_settings(datasets_df)

    elif st.session_state.ds_view == "schema":
        _schema_drift_view(datasets_df)


DATE_TYPES = ("DATE", "TIMESTAMP_NTZ", "TIMESTAMP_LTZ", "TIMESTAMP_TZ")

# DQ_DATASET.DRIFT_POLICY (V1.9.0): what a run does when a schema change breaks rules
POLICY_OPTIONS = {"Skip affected rules (recommended)": "SKIP_BROKEN", "Warn only, run all rules": "WARN",
                  "Block the whole run": "BLOCK"}
POLICY_HELP = ("Checked when every run starts. Skip: rules using a dropped, renamed or retyped column are skipped "
               "and the run is flagged SCHEMA_DRIFT; other rules still run. Warn: everything runs, the change is "
               "logged. Block: nothing runs until the change is accepted. A changed key or incremental column "
               "affects every rule. If the schema check itself fails, Skip and Block do not run any rule; "
               "Warn runs them anyway.")


def _incremental_inputs(key, ds_type, db, sch, tbl, current=None):
    """Incremental card shared by Create New and Incremental Settings (V1.8.0).
    Returns (enabled, date column, look-back minutes, full run every N days)."""
    current = current or {}
    st.markdown('<div class="card"><div class="card-title">\u23f1\ufe0f  Incremental checks</div>',
                unsafe_allow_html=True)
    st.caption("Row-level rules check only rows newer than the watermark (minus the look-back). "
               "Table-level rules (row count, schema, aggregates) keep checking the whole table. "
               "The first run always checks the whole table.")
    enabled = st.toggle("Incremental", value=bool(current.get("IS_INCREMENTAL")), key=f"incr_on_{key}")
    incr_col, lookback, full_every = None, 0, 0
    if enabled:
        current_col = current.get("INCR_DATE_COLUMN_1") or ""
        if ds_type == "TABLE":
            date_cols = []
            if db and sch and tbl:
                try:
                    types = get_columns_with_types(db, sch, tbl)
                    date_cols = [c for c, t in types.items() if t in DATE_TYPES]
                except Exception:
                    date_cols = []
            if current_col and current_col not in date_cols:
                date_cols.insert(0, current_col)
            if not (db and sch and tbl):
                st.caption("Pick the source table first.")
            elif not date_cols:
                st.warning("\u26a0\ufe0f  This table has no DATE or TIMESTAMP column, so it can't be checked incrementally.")
            else:
                incr_col = st.selectbox("Date / timestamp column *", date_cols,
                                        index=date_cols.index(current_col) if current_col in date_cols else 0,
                                        key=f"incr_col_{key}",
                                        help="Must increase as rows are loaded or updated, e.g. UPDATED_AT or LOAD_TS.")
        else:
            incr_col = st.text_input("Date / timestamp column of the query result *", value=current_col,
                                     key=f"incr_col_{key}").strip() or None
        c1, c2 = st.columns(2)
        with c1:
            lookback = st.number_input("Look-back (minutes)", min_value=0, step=60,
                                       value=int(current.get("INCR_LOOKBACK_MINUTES") or 0), key=f"incr_lb_{key}",
                                       help="Re-check this much before the watermark to catch late-arriving rows.")
        with c2:
            full_every = st.number_input("Force a full run every N days (0 = never)", min_value=0, step=1,
                                         value=int(current.get("FULL_RUN_EVERY_DAYS") or 0), key=f"incr_full_{key}")
    st.markdown('</div>', unsafe_allow_html=True)
    return enabled, incr_col, int(lookback), int(full_every)


def _incremental_settings(datasets_df):
    """Incremental settings for an existing dataset, plus its watermark (V1.8.0)."""
    if datasets_df.empty:
        empty_state("\u23f1\ufe0f", "No datasets yet", "Create a dataset first.")
        return
    labels = {f"{r.DATASET_ID} \u00b7 {r.DATASET_NAME}": int(r.DATASET_ID) for r in datasets_df.itertuples()}
    ds_id = labels[st.selectbox("Dataset", list(labels.keys()), key="incr_ds")]
    ds = session.sql(
        f"SELECT DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, IS_INCREMENTAL, INCR_DATE_COLUMN_1, "
        f"INCR_LOOKBACK_MINUTES, FULL_RUN_EVERY_DAYS FROM {FQN}.DQ_DATASET WHERE DATASET_ID = ?",
        params=[ds_id]).collect()[0].as_dict()
    wm = session.sql(
        f"SELECT INCR_COLUMN, WATERMARK_VALUE, LAST_RUN_ID, LAST_RUN_MODE, LAST_FULL_RUN_AT, UPDATED_AT "
        f"FROM {FQN}.DQ_DATASET_WATERMARK WHERE DATASET_ID = ?", params=[ds_id]).to_pandas()

    st.caption("Change incremental settings of an existing dataset. New datasets set this on Create New.")
    enabled, incr_col, lookback, full_every = _incremental_inputs(
        str(ds_id), ds["DATASET_TYPE"], ds["DATABASE_NAME"], ds["SCHEMA_NAME"], ds["TABLE_NAME"], ds)

    if st.button("\U0001f4be  Save incremental settings", type="primary", use_container_width=True):
        if enabled and not incr_col:
            st.error("\u274c  Pick the date / timestamp column.")
        else:
            session.sql(
                f"UPDATE {FQN}.DQ_DATASET SET IS_INCREMENTAL = ?, INCR_DATE_COLUMN_1 = ?, "
                f"INCR_LOOKBACK_MINUTES = ?, FULL_RUN_EVERY_DAYS = ? WHERE DATASET_ID = ?",
                params=[enabled, incr_col,
                        int(lookback), int(full_every) or None, ds_id]).collect()
            st.success("\u2705  Saved. The next run with no watermark checks the whole table and sets it.")

    st.markdown("**Watermark**")
    if wm.empty or wm["WATERMARK_VALUE"].isna().all():
        st.caption("No watermark yet \u2014 the first run will check the whole table and set it.")
    else:
        st.dataframe(wm, use_container_width=True, hide_index=True)
        confirm = st.checkbox("I understand the next run will re-check the whole table", key=f"incr_rst_ok_{ds_id}")
        if st.button("\u267b\ufe0f  Reset watermark", disabled=not confirm):
            session.sql(f"DELETE FROM {FQN}.DQ_DATASET_WATERMARK WHERE DATASET_ID = ?", params=[ds_id]).collect()
            st.success("\u2705  Watermark reset.")
            st.rerun()


def _schema_drift_view(datasets_df):
    """Baseline vs live schema, drift policy, accept-new-schema with rule fix-up, drift history (V1.9.0)."""
    if datasets_df.empty:
        empty_state("\U0001f9ec", "No datasets yet", "Create a dataset first.")
        return
    labels = {f"{r.DATASET_ID} \u00b7 {r.DATASET_NAME}": int(r.DATASET_ID) for r in datasets_df.itertuples()}
    ds_id = labels[st.selectbox("Dataset", list(labels.keys()), key="drift_ds")]
    try:
        res = json_lib.loads(session.sql(f"CALL {FQN}.SP_CHECK_SCHEMA_DRIFT(?, FALSE, 'PREFLIGHT', NULL)",
                                         params=[ds_id]).collect()[0][0])
    except Exception as e:
        st.error(f"\u274c  Schema check failed: {e}")
        return
    status, changes = res.get("status"), res.get("changes") or []
    if status == "BREAKING":
        st.error(f"\U0001f6a8  Breaking schema change \u2014 rules affected: {res.get('broken_rule_ids') or 'all'}. "
                 f"Policy: **{res.get('policy')}**.")
    elif status == "INFO":
        st.warning("\u26a0\ufe0f  The schema changed, but no rule depends on the changed columns. "
                   "If auto-accept is on, the next run or scan makes it the new baseline.")
    elif status == "BASELINE_CREATED":
        st.info("\u2139\ufe0f  No baseline existed \u2014 the current schema was saved as the baseline.")
    elif status == "CHECK_FAILED":
        st.error(f"\u274c  The schema check failed: {res.get('error')}. Runs are blocked until it works again "
                 f"(policy WARN runs the rules anyway).")
    else:
        st.success("\u2705  No schema drift: the source matches the baseline.")

    if changes:
        st.dataframe(pd.DataFrame([{
            "Change": c.get("change_type"), "Column": c.get("column_name"), "New name": c.get("new_column_name"),
            "Old type": c.get("old_type"), "New type": c.get("new_type"), "Severity": c.get("severity"),
            "Rules affected": ", ".join(str(x) for x in c.get("affected_rule_ids") or []),
            "Also affects": ", ".join(c.get("affects") or []), "Detail": c.get("detail")} for c in changes]),
            use_container_width=True, hide_index=True)

    cur = session.sql(f"SELECT COALESCE(DRIFT_POLICY, 'SKIP_BROKEN') AS P, COALESCE(AUTO_ACCEPT_INFO_DRIFT, TRUE) AS A "
                      f"FROM {FQN}.DQ_DATASET WHERE DATASET_ID = ?", params=[ds_id]).collect()[0]
    cur_policy = cur["P"]
    p1, p2 = st.columns([3, 1])
    with p1:
        new_policy = POLICY_OPTIONS[st.selectbox(
            "If the source schema changes", list(POLICY_OPTIONS.keys()), help=POLICY_HELP, key=f"drift_pol_{ds_id}",
            index=list(POLICY_OPTIONS.values()).index(cur_policy) if cur_policy in POLICY_OPTIONS.values() else 0)]
        new_auto = st.toggle(
            "Auto-accept changes that affect no rule", value=bool(cur["A"]), key=f"drift_auto_{ds_id}",
            help="When a run or the daily scan finds only INFO changes (e.g. a new column), the current schema "
                 "becomes the baseline and the changes are closed as accepted by AUTO_INFO.")
    with p2:
        st.write("")
        if st.button("Save policy", key=f"drift_pol_save_{ds_id}", use_container_width=True):
            session.sql(f"UPDATE {FQN}.DQ_DATASET SET DRIFT_POLICY = ?, AUTO_ACCEPT_INFO_DRIFT = ? WHERE DATASET_ID = ?",
                        params=[new_policy, new_auto, ds_id]).collect()
            st.success("\u2705  Policy saved.")

    if changes and status != "CHECK_FAILED":
        st.markdown("**Accept the new schema**")
        st.caption("Makes the current source schema the baseline and closes the open changes. "
                   "Optionally point rules, key columns and the incremental column at renamed columns.")
        live_names = [c["name"] for c in res.get("live_columns") or []]
        col_map = {}
        for c in changes:
            if c.get("change_type") == "RENAMED":
                col_map[c["column_name"]] = st.text_input(
                    f"Rules on {c['column_name']} should now use", value=c.get("new_column_name") or "",
                    key=f"drift_map_{ds_id}_{c['column_name']}")
            elif c.get("change_type") == "DROPPED" and (c.get("affected_rule_ids") or c.get("affects")):
                pick = st.selectbox(f"Replacement for dropped column {c['column_name']}",
                                    ["(no replacement)"] + live_names, key=f"drift_map_{ds_id}_{c['column_name']}")
                if pick != "(no replacement)":
                    col_map[c["column_name"]] = pick
        col_map = {k: v.strip() for k, v in col_map.items() if v and v.strip()}
        ok = st.checkbox("I reviewed the changes above", key=f"drift_ok_{ds_id}")
        if st.button("\u2705  Accept new schema", type="primary", disabled=not ok, key=f"drift_accept_{ds_id}"):
            out = json_lib.loads(session.sql(f"CALL {FQN}.SP_ACCEPT_SCHEMA_BASELINE(?, ?, 'ACCEPTED')",
                                             params=[ds_id, json_lib.dumps(col_map) if col_map else None]
                                             ).collect()[0][0])
            if out.get("status") == "BASELINE_ACCEPTED":
                st.success(f"\u2705  Baseline updated ({out.get('columns')} columns). "
                           f"Rules updated: {out.get('rules_updated') or 'none'}.")
            else:
                st.error(f"\u274c  {out.get('error') or out}")

    with st.expander("Baseline vs current columns"):
        base = session.sql(f"SELECT ORDINAL_POSITION AS POS, COLUMN_NAME, DATA_TYPE, BASELINE_SOURCE, CAPTURED_AT "
                           f"FROM {FQN}.DQ_DATASET_SCHEMA_BASELINE WHERE DATASET_ID = ? ORDER BY ORDINAL_POSITION",
                           params=[ds_id]).to_pandas()
        b1, b2 = st.columns(2)
        with b1:
            st.caption("Baseline")
            st.dataframe(base, use_container_width=True, hide_index=True)
        with b2:
            st.caption("Current source")
            st.dataframe(pd.DataFrame(res.get("live_columns") or []), use_container_width=True, hide_index=True)
    with st.expander("Drift history"):
        st.dataframe(session.sql(
            f"SELECT DRIFT_ID, CHANGE_TYPE, COLUMN_NAME, NEW_COLUMN_NAME, OLD_TYPE, NEW_TYPE, SEVERITY, STATUS, "
            f"FIRST_SEEN_AT, LAST_SEEN_AT, SEEN_COUNT, ALERTED_AT, RESOLVED_BY, RESOLVED_AT FROM {FQN}.DQ_SCHEMA_DRIFT_LOG "
            f"WHERE DATASET_ID = ? ORDER BY DRIFT_ID DESC LIMIT 100", params=[ds_id]).to_pandas(),
            use_container_width=True, hide_index=True)
