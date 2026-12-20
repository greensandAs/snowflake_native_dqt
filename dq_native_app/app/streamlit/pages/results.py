# Rule Results page for DQ Framework app
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import pandas as pd
from shared.db import session, FQN, captured_counts, load_error_records, error_records_sql, ERROR_RECORD_LIMIT
from shared.helpers import empty_state, sev_badge, div, search_df, paginate, style_table, sticky_header, dialog
from shared.charts import chart_passfail


def page():
    sticky_header("Results &rsaquo; Rule Results", "Inspect DQ rule outcomes")

    @st.cache_data(ttl=60)
    def load_result_datasets():
        return session.sql(
            f"SELECT DISTINCT d.DATASET_ID, d.DATASET_NAME "
            f"FROM {FQN}.DQ_DATASET d "
            f"INNER JOIN {FQN}.DQ_DATASET_RUN_LOG l ON d.DATASET_ID = l.DATASET_ID "
            f"ORDER BY d.DATASET_NAME"
        ).to_pandas()

    @st.cache_data(ttl=30)
    def load_results(dsid, run_id=None):
        filt = f"AND r.DATASET_RUN_ID = {int(run_id)}" if run_id else ""
        if not run_id:
            filt = (f"AND r.DATASET_RUN_ID = "
                    f"(SELECT MAX(DATASET_RUN_ID) FROM {FQN}.DQ_RULE_RESULTS WHERE DATASET_ID = {int(dsid)})")
        return session.sql(f"""
            SELECT r.RULE_CONFIG_ID, r.DATASET_RUN_ID, r.EXPECTATION_NAME,
                   r.IS_SUCCESS, r.ELEMENT_COUNT, r.UNEXPECTED_COUNT,
                   r.UNEXPECTED_PERCENT, r.RUN_TIMESTAMP,
                   COALESCE(r.RUN_MODE, 'FULL') AS RUN_MODE, r.WINDOW_START, r.WINDOW_END,
                   COALESCE(r.NO_NEW_ROWS, FALSE) AS NO_NEW_ROWS, r.SKIP_REASON,
                   r.RESULTS:failed_rows_sql::STRING AS FAILED_ROWS_SQL,
                   r.DATASET_NAME, r.OBSERVED_VALUE::STRING AS OBSERVED_VALUE,
                   COALESCE(rc.ERROR_FLAG, TRUE) AS ERROR_FLAG,
                   TRY_PARSE_JSON(rc.KWARGS):failed_row_count::STRING AS FAILED_ROW_LIMIT,
                   COALESCE(em.CHECK_LEVEL, 'ROW') AS CHECK_LEVEL,
                   rc.COLUMN_NAME, rc.SEVERITY, rc.DIMENSION
            FROM {FQN}.DQ_RULE_RESULTS r
            LEFT JOIN {FQN}.DQ_RULE_CONFIG rc ON r.RULE_CONFIG_ID = rc.RULE_CONFIG_ID
            LEFT JOIN {FQN}.DQ_EXPECTATION_MASTER em ON em.EXPECTATION_ID = rc.EXPECTATION_ID
            WHERE r.DATASET_ID = {int(dsid)} {filt}
            ORDER BY r.IS_SUCCESS ASC, r.RULE_CONFIG_ID
        """).to_pandas()

    @st.cache_data(ttl=60)
    def load_runs_for_dataset(dsid):
        return session.sql(
            f"SELECT DATASET_RUN_ID, RUN_STATUS, SUCCESS_PERCENT, CREATED_TIMESTAMP, "
            f"COALESCE(RUN_MODE, 'FULL') AS RUN_MODE, WINDOW_START, WINDOW_END, ROWS_IN_WINDOW, "
            f"DRIFT_STATUS, DRIFT_SUMMARY "
            f"FROM {FQN}.DQ_DATASET_RUN_LOG WHERE DATASET_ID = {int(dsid)} "
            f"ORDER BY CREATED_TIMESTAMP DESC LIMIT 30"
        ).to_pandas()

    res_ds = load_result_datasets()
    if res_ds.empty:
        empty_state("\U0001f4ca", "No results yet", "Execute DQ rules to see results here.")
        return

    res_opts = dict(zip(res_ds["DATASET_NAME"], res_ds["DATASET_ID"]))
    sel_name = st.selectbox("Dataset", list(res_opts.keys()), key="res_ds_sel")
    sel_id = int(res_opts[sel_name])

    runs_df = load_runs_for_dataset(sel_id)
    run_labels = {}
    for _, r in runs_df.iterrows():
        ts = pd.to_datetime(r["CREATED_TIMESTAMP"]).strftime("%b %d %H:%M") if pd.notna(r["CREATED_TIMESTAMP"]) else "?"
        label = f"#{int(r['DATASET_RUN_ID'])} \u2014 {r['RUN_STATUS']} \u2014 {r['RUN_MODE']} \u2014 {ts}"
        run_labels[label] = int(r["DATASET_RUN_ID"])

    sel_run_label = st.selectbox("Run", list(run_labels.keys()), key="res_run_sel")
    sel_run_id = run_labels[sel_run_label]
    run_row = runs_df[runs_df["DATASET_RUN_ID"] == sel_run_id].iloc[0]
    if run_row.get("DRIFT_STATUS") == "BREAKING":
        _ds = json_lib.loads(run_row["DRIFT_SUMMARY"]) if run_row.get("DRIFT_SUMMARY") else {}
        _bc = ", ".join(f"{c.get('change_type')} {c.get('column_name') or ''}".strip()
                        for c in _ds.get("changes", []) if c.get("severity") == "BREAKING")
        st.error(f"\U0001f9ec  Schema drift at run start ({_bc}); policy {_ds.get('policy')} \u2014 "
                 f"{'run blocked' if _ds.get('blocked') else 'skipped rules: ' + str(_ds.get('skipped_rule_ids') or 'none')}.")
    elif run_row.get("DRIFT_STATUS") == "CHECK_FAILED":
        _ds = json_lib.loads(run_row["DRIFT_SUMMARY"]) if run_row.get("DRIFT_SUMMARY") else {}
        st.error(f"\U0001f9ec  Schema check failed at run start ({_ds.get('check_error') or 'unknown error'}); "
                 f"policy {_ds.get('policy')} \u2014 {'run blocked' if _ds.get('blocked') else 'rules ran anyway'}.")
    if run_row["RUN_MODE"] == "INCREMENTAL":
        rows_txt = int(run_row["ROWS_IN_WINDOW"]) if pd.notna(run_row["ROWS_IN_WINDOW"]) else "?"
        st.info(f"\u23f1\ufe0f  Incremental run \u2014 window ({run_row['WINDOW_START']}, {run_row['WINDOW_END']}], "
                f"{rows_txt} row(s). Row-level rule counts cover this window only; rules marked FULL "
                f"checked the whole table.")

    results_df = load_results(sel_id, sel_run_id)

    if results_df.empty:
        empty_state("\U0001f4cb", "No rule results for this run")
        return
    # Rows stored in DQ_ERRORS.<DATASET>_DQ_FAILURE per rule for this run (drill-down below)
    _captured = captured_counts(sel_name, sel_run_id)
    results_df["CAPTURED"] = results_df["RULE_CONFIG_ID"].apply(lambda x: _captured.get(int(x), 0))

    # Rules with no new rows in the window are shown but kept out of the pass rate
    no_new = int(results_df["NO_NEW_ROWS"].sum())
    drift_skipped = int((results_df["SKIP_REASON"] == "SCHEMA_DRIFT").sum())
    checked_df = results_df[~results_df["NO_NEW_ROWS"].astype(bool) & results_df["SKIP_REASON"].isna()]
    total = len(checked_df)
    passed = int(checked_df["IS_SUCCESS"].sum())
    failed = total - passed
    pass_pct = round(100 * passed / total) if total else 0

    k1, k2, k3, k4 = st.columns(4)
    _skip_help = "; ".join(x for x in [f"{no_new} rule(s) had no new rows" if no_new else "",
                                        f"{drift_skipped} rule(s) skipped by schema drift" if drift_skipped else ""] if x)
    with k1: st.metric("Rules Checked", total, help=_skip_help or None)
    with k2: st.metric("Passed", passed)
    with k3: st.metric("Failed", failed)
    with k4: st.metric("Pass Rate", f"{pass_pct}%" if total else "\u2014")

    div()

    tab_all, tab_failed, tab_chart = st.tabs(["\U0001f4cb  All Results", "\u274c  Failures Only", "\U0001f4ca  Charts"])

    with tab_all:
        disp = results_df.copy()
        disp["STATUS"] = disp.apply(lambda r: "SKIPPED (DRIFT)" if r["SKIP_REASON"] == "SCHEMA_DRIFT"
                                    else "NO NEW ROWS" if r["NO_NEW_ROWS"]
                                    else ("PASS" if r["IS_SUCCESS"] else "FAIL"), axis=1)
        disp["UNEXPECTED_%"] = disp["UNEXPECTED_PERCENT"].apply(
            lambda x: f"{float(x):.2f}%" if pd.notna(x) else "\u2014")
        srch = st.text_input("\U0001f50d  Search\u2026", key="res_search", label_visibility="collapsed")
        show_df = search_df(disp, srch)
        st.caption(f"{len(show_df)} results")
        page_df = paginate(show_df, "results_all")
        st.caption("Select a rule to see its error records.")
        event = st.dataframe(style_table(page_df[["RULE_CONFIG_ID", "EXPECTATION_NAME", "COLUMN_NAME",
                                          "DIMENSION", "SEVERITY", "STATUS", "RUN_MODE",
                                          "ELEMENT_COUNT", "UNEXPECTED_COUNT", "UNEXPECTED_%", "CAPTURED"]]),
                     use_container_width=True, hide_index=True,
                     on_select="rerun", selection_mode="single-row", key="res_all_table",
                     column_config={
                         "RULE_CONFIG_ID":  st.column_config.NumberColumn("Rule ID", width=65),
                         "EXPECTATION_NAME": st.column_config.TextColumn("Expectation", width=200),
                         "COLUMN_NAME":     st.column_config.TextColumn("Column", width=120),
                         "DIMENSION":       st.column_config.TextColumn("Dim", width=100),
                         "SEVERITY":        st.column_config.TextColumn("Sev", width=85),
                         "STATUS":          st.column_config.TextColumn("Result", width=90),
                         "RUN_MODE":        st.column_config.TextColumn("Scope", width=95),
                         "ELEMENT_COUNT":   st.column_config.NumberColumn("Rows", width=80),
                         "UNEXPECTED_COUNT": st.column_config.NumberColumn("Unexpected", width=95),
                         "UNEXPECTED_%":    st.column_config.TextColumn("Unexp %", width=75),
                         "CAPTURED":        st.column_config.NumberColumn("Captured", width=80,
                                                                          help="Failed rows stored for this run"),
                     })
        _sel_rows = event.selection.rows if event is not None and hasattr(event, "selection") else []
        if _sel_rows:
            div()
            _error_records_panel(page_df.iloc[_sel_rows[0]], sel_run_id, key="tbl")

    @dialog("Error records", width="large")
    def _records_dialog(rule_id):
        _error_records_panel(results_df[results_df["RULE_CONFIG_ID"] == rule_id].iloc[0], sel_run_id, key="dlg")

    with tab_failed:
        fail_df = results_df[results_df["IS_SUCCESS"] == False].copy()
        if fail_df.empty:
            empty_state("\u2705", "All rules passed!", "No failures in this run.")
        else:
            for _, r in fail_df.iterrows():
                ue_pct = f"{float(r['UNEXPECTED_PERCENT']):.2f}%" if pd.notna(r['UNEXPECTED_PERCENT']) else "\u2014"
                col_name = r['COLUMN_NAME'] or "\u2014"
                st.markdown(f"""
                <div style="background:var(--c-surface2);border:1px solid var(--c-border);
                            border-left:4px solid var(--c-red);border-radius:var(--r-md);
                            padding:.875rem 1rem;margin-bottom:.5rem">
                  <div style="display:flex;justify-content:space-between;align-items:center">
                    <span style="font-weight:700;font-size:.875rem">{r['EXPECTATION_NAME']}</span>
                    {sev_badge(str(r['SEVERITY']))}
                  </div>
                  <div style="display:flex;gap:1rem;margin-top:.375rem;
                              font-size:.8rem;color:var(--c-text-sub)">
                    <span>Column: <b>{col_name}</b></span>
                    <span>Unexpected: <b style="color:var(--c-red)">{int(r['UNEXPECTED_COUNT'] or 0)}</b></span>
                    <span>{ue_pct}</span>
                  </div>
                </div>""", unsafe_allow_html=True)
                # Custom SQL rules (V1.9.3) store the query that returns their failing rows instead of copying them
                _n = int(r["CAPTURED"] or 0)
                _lbl = (f"View {_n} error record{'s' if _n != 1 else ''}" if _n
                        else "View failing rows" if r.get("FAILED_ROWS_SQL") else "Details")
                if st.button(f"\U0001f50e  {_lbl}", key=f"rec_{int(r['RULE_CONFIG_ID'])}"):
                    _records_dialog(int(r["RULE_CONFIG_ID"]))

    with tab_chart:
        if "DIMENSION" in checked_df.columns:
            by_dim = checked_df.groupby("DIMENSION").agg(
                Passed=("IS_SUCCESS", "sum"),
                Total=("IS_SUCCESS", "count")
            ).reset_index()
            by_dim["Failed"] = by_dim["Total"] - by_dim["Passed"]
            if not by_dim.empty:
                st.markdown("### Pass / Fail by Dimension")
                st.altair_chart(chart_passfail(by_dim, "DIMENSION"), use_container_width=True)

        if "SEVERITY" in checked_df.columns:
            by_sev = checked_df.groupby("SEVERITY").agg(
                Passed=("IS_SUCCESS", "sum"),
                Total=("IS_SUCCESS", "count")
            ).reset_index()
            by_sev["Failed"] = by_sev["Total"] - by_sev["Passed"]
            if not by_sev.empty:
                st.markdown("### Pass / Fail by Severity")
                st.altair_chart(chart_passfail(by_sev, "SEVERITY", height=200), use_container_width=True)

        if run_row["RUN_MODE"] == "INCREMENTAL" or (results_df["RUN_MODE"] == "INCREMENTAL").any():
            st.markdown("### Since the last full run")
            st.caption("Totals of incremental results per rule since that rule's last whole-table check "
                       "(VW_DQ_RULE_RESULTS_CUMULATIVE). The look-back can count a few rows twice.")
            cum = session.sql(
                f"SELECT c.RULE_CONFIG_ID, rc.EXPECTATION_NAME, rc.COLUMN_NAME, c.LAST_FULL_RUN_AT, "
                f"c.INCREMENTAL_RUNS, c.INCREMENTAL_ELEMENT_COUNT, c.INCREMENTAL_UNEXPECTED_COUNT, "
                f"c.INCREMENTAL_UNEXPECTED_PERCENT, c.LAST_WINDOW_END "
                f"FROM {FQN}.VW_DQ_RULE_RESULTS_CUMULATIVE c "
                f"LEFT JOIN {FQN}.DQ_RULE_CONFIG rc ON rc.RULE_CONFIG_ID = c.RULE_CONFIG_ID "
                f"WHERE c.DATASET_ID = ? AND c.INCREMENTAL_RUNS > 0 ORDER BY c.RULE_CONFIG_ID",
                params=[sel_id]).to_pandas()
            if cum.empty:
                st.caption("No incremental results yet.")
            else:
                st.dataframe(cum, use_container_width=True, hide_index=True)


# ── Error records drill-down ─────────────────────────────────────────────────
def _int(v, default=0):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return default


def _error_records_panel(r, run_id, key):
    """Stored failed rows of one rule in one run (DQ_ERRORS.<DATASET>_DQ_FAILURE), or why there are none."""
    rid = int(r["RULE_CONFIG_ID"])
    dataset = r["DATASET_NAME"]
    unexpected = _int(r["UNEXPECTED_COUNT"])
    captured = _int(r.get("CAPTURED"))
    level = str(r.get("CHECK_LEVEL") or "ROW").upper()
    rule_cols = [c.strip().upper() for c in str(r["COLUMN_NAME"] or "").split(",") if c.strip()]

    dash = "\u2014"
    col_txt, dim_txt = r["COLUMN_NAME"] or dash, r["DIMENSION"] or dash
    st.markdown(
        f"**{r['EXPECTATION_NAME']}** &nbsp;\u00b7&nbsp; Rule {rid} &nbsp;\u00b7&nbsp; Run #{int(run_id)} "
        f"&nbsp;\u00b7&nbsp; Column: **{col_txt}** &nbsp;\u00b7&nbsp; "
        f"{dim_txt} &nbsp;{sev_badge(str(r['SEVERITY']))}", unsafe_allow_html=True)
    c1, c2, c3 = st.columns(3)
    c1.metric("Rows checked", f"{_int(r['ELEMENT_COUNT']):,}")
    c2.metric("Unexpected", f"{unexpected:,}")
    c3.metric("Captured", f"{captured:,}")

    if r.get("SKIP_REASON") == "SCHEMA_DRIFT" or bool(r.get("NO_NEW_ROWS")):
        st.info("This rule did not run in this run (schema drift or no new rows), so there are no error records.")
        return

    # Custom SQL: the failing rows are not copied; the stored query returns them
    if r.get("FAILED_ROWS_SQL"):
        st.caption("Custom SQL rules store the query that returns the failing rows instead of copying them. "
                   "It reflects the data now, not at run time.")
        st.code(r["FAILED_ROWS_SQL"], language="sql")
        if st.button("\u25b6  Run it (first 100 rows)", key=f"{key}_runsql_{rid}"):
            try:
                st.dataframe(session.sql(f"SELECT * FROM ({str(r['FAILED_ROWS_SQL']).strip().rstrip(';')}) LIMIT 100")
                             .to_pandas(), use_container_width=True, hide_index=True)
            except Exception as e:
                st.error(f"Query failed: {str(e).splitlines()[0][:300]}")
        return

    if level in ("AGGREGATE", "TABLE", "SCHEMA"):
        st.info(f"{level.title()}-level check: it measures the {'table structure' if level == 'SCHEMA' else 'whole column or table'}, "
                f"so there are no individual error records.")
        if r.get("OBSERVED_VALUE"):
            with st.expander("Observed value", expanded=True):
                try:
                    st.json(json_lib.loads(r["OBSERVED_VALUE"]))
                except (TypeError, ValueError):
                    st.code(str(r["OBSERVED_VALUE"]))
        return

    if unexpected == 0:
        st.success("No failing rows in this run.")
        return
    if r.get("ERROR_FLAG") in (False, "false", "FALSE", 0):
        st.info("Error record capture is switched off for this rule (ERROR_FLAG = FALSE). "
                "Turn it on in Rules to store failing rows on the next run.")
        return

    df, err = load_error_records(dataset, run_id, rid)
    if err:
        st.warning(f"No error records table for this dataset yet ({err}).")
        return
    if df.empty:
        st.info("No error records stored for this run. They may have been removed by the retention clean-up, "
                "or capture failed: see the audit log (step INSERT_FAILED_RECORDS) for this run.")
        return

    limit = _int(r.get("FAILED_ROW_LIMIT"), None)
    notes = []
    if captured < unexpected:
        notes.append(f"{captured:,} of {unexpected:,} failing rows were stored"
                     + (f" (failed_row_count = {limit})" if limit else ""))
    if len(df) >= ERROR_RECORD_LIMIT:
        notes.append(f"showing the first {ERROR_RECORD_LIMIT:,}")
    if notes:
        txt = "; ".join(notes)
        st.caption(txt[0].upper() + txt[1:] + ".")

    # Rule columns first and highlighted
    hl = [c for c in df.columns if c.upper() in rule_cols]
    df = df[hl + [c for c in df.columns if c not in hl]]
    srch = st.text_input("\U0001f50d  Search records\u2026", key=f"{key}_recsearch_{rid}", label_visibility="collapsed",
                         placeholder="Search records\u2026")
    show = search_df(df, srch)
    page = paginate(show, f"{key}_rec_{rid}", page_size=25)
    sty = page.style.set_properties(subset=hl, **{"background-color": "rgba(248,81,73,.18)", "font-weight": "700"}) \
        if hl else page
    st.dataframe(sty, use_container_width=True, hide_index=True)

    d1, d2 = st.columns([1, 3])
    with d1:
        st.download_button("\u2b07  Download CSV", show.to_csv(index=False).encode("utf-8"),
                           file_name=f"{dataset}_rule{rid}_run{int(run_id)}_errors.csv", mime="text/csv",
                           key=f"{key}_dl_{rid}", use_container_width=True)
    with d2:
        with st.expander("SQL"):
            st.code(error_records_sql(dataset, run_id, rid), language="sql")
