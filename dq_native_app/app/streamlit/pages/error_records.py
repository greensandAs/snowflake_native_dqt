# Error Records page for DQ Framework app: failed rows stored in DQ_ERRORS.<DATASET>_DQ_FAILURE,
# per rule or for every failed rule of a run. Opened from Results (st.session_state["er_ctx"]) or on its own.
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import pandas as pd
from shared.db import (session, FQN, captured_counts, load_error_records, load_run_error_records,
                       error_records_sql, ERROR_RECORD_LIMIT)
from shared.helpers import empty_state, sev_badge, div, search_df, paginate, sticky_header

PAGE_NAME = "\U0001f9fe Error Records"
RESULTS_PAGE = "\U0001f4ca Results"
ALL_RULES = "All failed rules"


@st.cache_data(ttl=60)
def _datasets():
    return session.sql(
        f"SELECT DISTINCT d.DATASET_ID, d.DATASET_NAME FROM {FQN}.DQ_DATASET d "
        f"INNER JOIN {FQN}.DQ_DATASET_RUN_LOG l ON d.DATASET_ID = l.DATASET_ID ORDER BY d.DATASET_NAME"
    ).to_pandas()


@st.cache_data(ttl=60)
def _runs(dsid):
    return session.sql(
        f"SELECT DATASET_RUN_ID, RUN_STATUS, COALESCE(RUN_MODE, 'FULL') AS RUN_MODE, CREATED_TIMESTAMP "
        f"FROM {FQN}.DQ_DATASET_RUN_LOG WHERE DATASET_ID = ? ORDER BY CREATED_TIMESTAMP DESC LIMIT 30",
        params=[int(dsid)]).to_pandas()


@st.cache_data(ttl=30)
def _failed_rules(dsid, run_id):
    """Failed rule results of one run, with the fields the records panel needs."""
    return session.sql(f"""
        SELECT r.RULE_CONFIG_ID, r.EXPECTATION_NAME, r.IS_SUCCESS, r.ELEMENT_COUNT, r.UNEXPECTED_COUNT,
               r.UNEXPECTED_PERCENT, COALESCE(r.NO_NEW_ROWS, FALSE) AS NO_NEW_ROWS, r.SKIP_REASON,
               r.RESULTS:failed_rows_sql::STRING AS FAILED_ROWS_SQL,
               r.DATASET_NAME, r.OBSERVED_VALUE::STRING AS OBSERVED_VALUE,
               COALESCE(rc.ERROR_FLAG, TRUE) AS ERROR_FLAG,
               TRY_PARSE_JSON(rc.KWARGS):failed_row_count::STRING AS FAILED_ROW_LIMIT,
               COALESCE(em.CHECK_LEVEL, 'ROW') AS CHECK_LEVEL,
               rc.COLUMN_NAME, rc.SEVERITY, rc.DIMENSION
        FROM {FQN}.DQ_RULE_RESULTS r
        LEFT JOIN {FQN}.DQ_RULE_CONFIG rc ON r.RULE_CONFIG_ID = rc.RULE_CONFIG_ID
        LEFT JOIN {FQN}.DQ_EXPECTATION_MASTER em ON em.EXPECTATION_ID = rc.EXPECTATION_ID
        WHERE r.DATASET_ID = ? AND r.DATASET_RUN_ID = ? AND r.IS_SUCCESS = FALSE
        ORDER BY r.RULE_CONFIG_ID
    """, params=[int(dsid), int(run_id)]).to_pandas()


def open_error_records(dataset_id, run_id, rule_id=None):
    """Called from Results: preselect dataset / run / rule and switch to this page."""
    st.session_state["er_ctx"] = {"dataset_id": int(dataset_id), "run_id": int(run_id),
                                  "rule_id": int(rule_id) if rule_id is not None else None}
    st.session_state.page = PAGE_NAME
    st.rerun()


def _pick(key, options, wanted):
    """Preselect `wanted` in a selectbox once (when arriving from Results); afterwards the user choice wins."""
    if wanted in options:
        st.session_state[key] = wanted
    elif st.session_state.get(key) not in options:
        st.session_state.pop(key, None)


def page():
    sticky_header("Results &rsaquo; Error Records", "Failed rows captured by DQ rules")
    ctx = st.session_state.pop("er_ctx", None) or {}

    ds = _datasets()
    if ds.empty:
        empty_state("\U0001f9fe", "No runs yet", "Execute DQ rules to capture error records.")
        return
    ds_opts = dict(zip(ds["DATASET_NAME"], ds["DATASET_ID"].astype(int)))
    by_id = {v: k for k, v in ds_opts.items()}

    f1, f2, f3 = st.columns([2, 2, 3])
    with f1:
        _pick("er_ds", list(ds_opts), by_id.get(ctx.get("dataset_id")))
        ds_name = st.selectbox("Dataset", list(ds_opts), key="er_ds")
    ds_id = ds_opts[ds_name]

    runs = _runs(ds_id)
    if runs.empty:
        empty_state("\U0001f4cb", "No runs for this dataset")
        return
    run_labels = {}
    for _, r in runs.iterrows():
        ts = pd.to_datetime(r["CREATED_TIMESTAMP"]).strftime("%b %d %H:%M") if pd.notna(r["CREATED_TIMESTAMP"]) else "?"
        run_labels[f"#{int(r['DATASET_RUN_ID'])} \u2014 {r['RUN_STATUS']} \u2014 {r['RUN_MODE']} \u2014 {ts}"] = int(r["DATASET_RUN_ID"])
    with f2:
        _pick("er_run", list(run_labels), next((k for k, v in run_labels.items() if v == ctx.get("run_id")), None))
        run_id = run_labels[st.selectbox("Run", list(run_labels), key="er_run")]

    failed = _failed_rules(ds_id, run_id)
    if failed.empty:
        with f3:
            st.selectbox("Rule", ["\u2014"], disabled=True, key="er_rule_none")
        empty_state("\u2705", "No failed rules in this run", "Pick another run, or go back to Results.")
        _back(ds_id, run_id)
        return
    captured = captured_counts(failed["DATASET_NAME"].iloc[0] or ds_name, run_id)
    failed["CAPTURED"] = failed["RULE_CONFIG_ID"].apply(lambda x: captured.get(int(x), 0))
    rule_labels = {ALL_RULES: None}
    for _, r in failed.iterrows():
        col = f" \u00b7 {r['COLUMN_NAME']}" if r["COLUMN_NAME"] else ""
        rule_labels[f"#{int(r['RULE_CONFIG_ID'])} \u00b7 {r['EXPECTATION_NAME']}{col} \u00b7 "
                    f"{int(r['CAPTURED'])} captured"] = int(r["RULE_CONFIG_ID"])
    with f3:
        _pick("er_rule", list(rule_labels),
              next((k for k, v in rule_labels.items() if v == ctx.get("rule_id")), ALL_RULES) if ctx else None)
        rule_id = rule_labels[st.selectbox("Rule", list(rule_labels), key="er_rule")]

    _back(ds_id, run_id)
    div()
    if rule_id is None:
        _all_rules(failed, ds_name, run_id)
    else:
        _business_impact_note(run_id, rule_id)
        _error_records_panel(failed[failed["RULE_CONFIG_ID"] == rule_id].iloc[0], run_id, key="er")


def _business_impact_note(run_id, rule_id):
    """What these records mean for the business (V1.9.2); silent when not scored or not deployed."""
    try:
        rows = session.sql(
            f"SELECT IMPACT_TIER, IMPACT_SCORE, IMPACT_AMOUNT::FLOAT AS AMT, CURRENCY, PROCESS_NAME, KPI_NAME, "
            f"CONSEQUENCE_TEXT, RECOMMENDED_ACTION, OWNER_NAME FROM {FQN}.VW_DQ_BUSINESS_IMPACT "
            f"WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ?", params=[int(run_id), int(rule_id)]).collect()
    except Exception:
        return
    if not rows:
        return
    b = rows[0]
    amt = f"{b['AMT']:,.0f} {b['CURRENCY']} at risk" if b["AMT"] is not None else "no amount configured"
    parts = [f"**{b['IMPACT_TIER']}** (score {b['IMPACT_SCORE']})", amt,
             f"process {b['PROCESS_NAME'] or 'unmapped'}" + (f", KPI {b['KPI_NAME']}" if b["KPI_NAME"] else "")]
    text = "\U0001f4bc  " + " \u00b7 ".join(parts)
    if b["CONSEQUENCE_TEXT"]:
        text += f"  \n{b['CONSEQUENCE_TEXT']}"
    if b["RECOMMENDED_ACTION"] or b["OWNER_NAME"]:
        text += f"  \n**Next:** {b['RECOMMENDED_ACTION'] or 'not set'} ({b['OWNER_NAME'] or 'no owner'})"
    st.warning(text)


def _back(ds_id, run_id):
    if st.button("\u2190  Back to Results", key="er_back"):
        st.session_state["res_ctx"] = {"dataset_id": int(ds_id), "run_id": int(run_id)}
        st.session_state.page = RESULTS_PAGE
        st.rerun()


def _all_rules(failed, ds_name, run_id):
    """Every stored error record of the run, tagged with its rule."""
    dataset = failed["DATASET_NAME"].iloc[0] or ds_name
    k1, k2, k3 = st.columns(3)
    k1.metric("Failed rules", len(failed))
    k2.metric("Rules with records", int((failed["CAPTURED"] > 0).sum()))
    k3.metric("Records captured", f"{int(failed['CAPTURED'].sum()):,}")
    no_rows = failed[failed["CAPTURED"] == 0]
    if not no_rows.empty:
        st.caption("No stored records (aggregate / table / schema checks, capture off or custom SQL): "
                   + ", ".join(f"#{int(x)}" for x in no_rows["RULE_CONFIG_ID"]) + ". Pick the rule to see why.")
    df, err = load_run_error_records(dataset, run_id)
    if err:
        st.warning(f"No error records table for this dataset yet ({err}).")
        return
    if df.empty:
        st.info("No error records stored for this run.")
        return
    names = dict(zip(failed["RULE_CONFIG_ID"].astype(int), failed["EXPECTATION_NAME"]))
    df.insert(1, "EXPECTATION", df["RULE_CONFIG_ID"].apply(lambda x: names.get(int(x), "")))
    df = df.rename(columns={"RULE_CONFIG_ID": "RULE"})
    if len(df) >= ERROR_RECORD_LIMIT:
        st.caption(f"Showing the first {ERROR_RECORD_LIMIT:,} records of this run. Pick a rule to see its own.")
    srch = st.text_input("Search records", key="er_all_search", label_visibility="collapsed",
                         placeholder="Search records\u2026")
    show = search_df(df, srch)
    st.dataframe(paginate(show, "er_all", page_size=25), use_container_width=True, hide_index=True,
                 column_config={"RULE": st.column_config.NumberColumn("Rule", width=70),
                                "EXPECTATION": st.column_config.TextColumn("Expectation", width=220)})
    st.download_button("\u2b07  Download CSV", show.to_csv(index=False).encode("utf-8"),
                       file_name=f"{dataset}_run{int(run_id)}_errors.csv", mime="text/csv", key="er_all_dl")


# ── Single-rule panel ────────────────────────────────────────────────────────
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
