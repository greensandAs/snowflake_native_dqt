# Rule recommendation tab: profile a dataset, get heuristic + AI rule suggestions, review and accept
# Co-authored with CoCo

import json as json_lib

import pandas as pd
import streamlit as st

from shared.db import session, FQN
from shared.helpers import empty_state

MODELS = ["claude-sonnet-4-5", "claude-sonnet-4-6", "llama3.3-70b", "mistral-large2"]  # verified in this account
SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW"]


def _latest_profile(ds_id):
    return session.sql(
        f"SELECT RUN_ID, TOTAL_ROWS, PROFILED_ROWS, IS_SAMPLED, TOTAL_COLUMNS, NULL_PERCENT, DUPLICATE_COUNT, PROFILED_AT "
        f"FROM {FQN}.PROFILER_DATASET_STATS WHERE DATASET_ID = ? ORDER BY PROFILED_AT DESC LIMIT 1",
        params=[ds_id]).to_pandas()


def _profile_columns(run_id):
    return session.sql(
        f"SELECT COLUMN_NAME, DATA_TYPE, COLUMN_GROUP, IS_PII, COLUMN_MISSING_PERCENTAGE, COLUMN_DISTINCT_COUNT, "
        f"COLUMN_IS_UNIQUE, COLUMN_MIN_VALUE, COLUMN_MAX_VALUE, COLUMN_COMMENT, COLUMN_ALERT "
        f"FROM {FQN}.PROFILER_ATTRIBUTE_STATS WHERE RUN_ID = ? ORDER BY COLUMN_ID", params=[run_id]).to_pandas()


def _pending(ds_id):
    return session.sql(
        f"SELECT RECOMMENDATION_ID, EXPECTATION_ID, EXPECTATION_NAME, COLUMN_NAME, KWARGS::VARCHAR AS KWARGS, "
        f"DIMENSION, SEVERITY, RATIONALE, CONFIDENCE, SOURCE, VALIDATION_STATUS, VALIDATION_MSG, PASS_RATE "
        f"FROM {FQN}.DQ_RULE_RECOMMENDATIONS WHERE DATASET_ID = ? AND STATUS = 'PENDING' "
        f"ORDER BY CASE SEVERITY WHEN 'CRITICAL' THEN 1 WHEN 'HIGH' THEN 2 WHEN 'MEDIUM' THEN 3 ELSE 4 END, "
        f"CONFIDENCE DESC", params=[ds_id]).to_pandas()


def _accept(ds_id, rows):
    created = []
    for _, r in rows.iterrows():
        kw = json_lib.loads(r["KWARGS"]) if r["KWARGS"] else {}
        chk = session.sql(f"SELECT CHECK_TYPE FROM {FQN}.DQ_EXPECTATION_MASTER WHERE EXPECTATION_ID = ?",
                          params=[int(r["EXPECTATION_ID"])]).to_pandas()
        check_type = str(chk["CHECK_TYPE"][0]).upper() if not chk.empty else None
        col = kw.get("column") or (",".join(v for k, v in kw.items() if k in ("column_A", "column_B") and v) or None)
        nid = int(session.sql(f"SELECT COALESCE(MAX(RULE_CONFIG_ID), 0) + 1 N FROM {FQN}.DQ_RULE_CONFIG")
                  .to_pandas()["N"][0])
        session.sql(
            f"INSERT INTO {FQN}.DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, "
            f"EXPECTATION_TYPE, CHECK_TYPE, KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, NATURAL_LANG_RULE, "
            f"SEVERITY, IS_ACTIVE, CREATED_BY, CREATED_TIMESTAMP) "
            f"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP())",
            params=[nid, int(r["EXPECTATION_ID"]), ds_id, r["EXPECTATION_NAME"].upper(), check_type, check_type,
                    json_lib.dumps(kw), r["DIMENSION"], col.upper() if col else None, r["RATIONALE"],
                    r["RATIONALE"], r["SEVERITY"]]).collect()
        session.sql(
            f"UPDATE {FQN}.DQ_RULE_RECOMMENDATIONS SET STATUS = 'ACCEPTED', RULE_CONFIG_ID = ?, KWARGS = PARSE_JSON(?), "
            f"SEVERITY = ?, REVIEWED_BY = CURRENT_USER(), REVIEWED_AT = CURRENT_TIMESTAMP() WHERE RECOMMENDATION_ID = ?",
            params=[nid, json_lib.dumps(kw), r["SEVERITY"], int(r["RECOMMENDATION_ID"])]).collect()
        created.append(nid)
    return created


def _reject(rows, reason):
    for rid in rows["RECOMMENDATION_ID"]:
        session.sql(
            f"UPDATE {FQN}.DQ_RULE_RECOMMENDATIONS SET STATUS = 'REJECTED', REJECT_REASON = ?, "
            f"REVIEWED_BY = CURRENT_USER(), REVIEWED_AT = CURRENT_TIMESTAMP() WHERE RECOMMENDATION_ID = ?",
            params=[reason or None, int(rid)]).collect()


def render_recommend_tab(ds_id, ds_name, on_change=None):
    st.caption("CoCo profiles the dataset, proposes rules from the statistics and column descriptions, "
               "and dry-runs each rule on current data. Nothing is created until you accept it.")

    c1, c2, c3, c4 = st.columns([1.2, 1.4, 1.2, 1.2])
    with c1:
        use_ai = st.toggle("Use AI (Cortex)", value=True, key="rec_ai",
                           help="Off = statistics-based suggestions only (no AI cost)")
    with c2:
        model = st.selectbox("Model", MODELS, key="rec_model", disabled=not use_ai, label_visibility="collapsed")
    with c3:
        do_profile = st.button("\U0001f50d  Profile", use_container_width=True, key="rec_profile")
    with c4:
        do_rec = st.button("\u2728  Recommend", type="primary", use_container_width=True, key="rec_go")

    if do_profile:
        with st.spinner("Profiling dataset\u2026"):
            res = json_lib.loads(session.sql(f"CALL {FQN}.SP_DATA_PROFILER(?)", params=[ds_id]).collect()[0][0])
        if res.get("status") == "SUCCESS":
            st.success(f"Profiled {res['columns']} columns over {res['profiled_rows']:,} rows"
                       + (" (sampled)" if res.get("sampled") else ""))
        else:
            st.error(f"Profiling failed: {res.get('error') or res.get('reason')}")
    if do_rec:
        with st.spinner("Generating recommendations\u2026" + (" (AI review can take ~30s)" if use_ai else "")):
            res = json_lib.loads(session.sql(f"CALL {FQN}.SP_RECOMMEND_DQ_RULES(?, ?, ?, FALSE)",
                                             params=[ds_id, use_ai, model]).collect()[0][0])
        if res.get("status") == "SUCCESS":
            src = ", ".join(f"{k}: {v}" for k, v in (res.get("by_source") or {}).items())
            st.success(f"{res['recommended']} recommendations ({src})"
                       + (f" \u00b7 {res['dropped_by_ai']} weak candidates dropped by AI" if res.get("dropped_by_ai") else ""))
            if res.get("note"):
                st.warning(res["note"])
        else:
            st.error(f"Recommendation failed: {res}")

    prof = _latest_profile(ds_id)
    if not prof.empty:
        p = prof.iloc[0]
        with st.expander(f"\U0001f4ca  Latest profile \u00b7 {int(p['TOTAL_ROWS']):,} rows \u00b7 "
                         f"{int(p['TOTAL_COLUMNS'])} columns \u00b7 {p['PROFILED_AT']:%Y-%m-%d %H:%M}", expanded=False):
            m1, m2, m3 = st.columns(3)
            m1.metric("Profiled rows", f"{int(p['PROFILED_ROWS']):,}", "sampled" if p["IS_SAMPLED"] else None)
            m2.metric("Null cells", f"{float(p['NULL_PERCENT']):.2f}%")
            m3.metric("Duplicate rows (approx.)", f"{int(p['DUPLICATE_COUNT']):,}")
            st.dataframe(_profile_columns(p["RUN_ID"]), use_container_width=True, hide_index=True)

    recs = _pending(ds_id)
    if recs.empty:
        empty_state("\u2728", "No pending recommendations",
                    f"Click \u2018Recommend\u2019 to get rule suggestions for \u201c{ds_name}\u201d.")
        return

    recs.insert(0, "SELECT", recs["VALIDATION_STATUS"] == "VALID")
    st.caption(f"{len(recs)} pending \u00b7 edit severity or arguments inline, tick rows, then accept or reject.")
    edited = st.data_editor(
        recs, use_container_width=True, hide_index=True, key=f"rec_editor_{ds_id}",
        disabled=[c for c in recs.columns if c not in ("SELECT", "SEVERITY", "KWARGS")],
        column_order=["SELECT", "EXPECTATION_NAME", "COLUMN_NAME", "KWARGS", "SEVERITY", "PASS_RATE",
                      "CONFIDENCE", "SOURCE", "VALIDATION_STATUS", "RATIONALE", "VALIDATION_MSG"],
        column_config={
            "SELECT": st.column_config.CheckboxColumn("\u2714", width=40),
            "EXPECTATION_NAME": st.column_config.TextColumn("Rule", width=230),
            "COLUMN_NAME": st.column_config.TextColumn("Column", width=130),
            "KWARGS": st.column_config.TextColumn("Arguments (JSON)", width=260),
            "SEVERITY": st.column_config.SelectboxColumn("Severity", options=SEVERITIES, width=95),
            "PASS_RATE": st.column_config.ProgressColumn("Pass today", min_value=0, max_value=100, format="%.0f%%", width=100),
            "CONFIDENCE": st.column_config.ProgressColumn("Confidence", min_value=0, max_value=1, format="%.2f", width=95),
            "SOURCE": st.column_config.TextColumn("Source", width=110),
            "VALIDATION_STATUS": st.column_config.TextColumn("Check", width=70),
            "RATIONALE": st.column_config.TextColumn("Why", width=340),
            "VALIDATION_MSG": st.column_config.TextColumn("Notes", width=200),
        })
    sel = edited[edited["SELECT"]]

    a1, a2, a3 = st.columns([1.2, 2.4, 1.2])
    with a1:
        if st.button(f"\u2705  Accept {len(sel)}", type="primary", use_container_width=True,
                     disabled=sel.empty, key="rec_accept"):
            bad = []
            for _, r in sel.iterrows():
                try:
                    json_lib.loads(r["KWARGS"] or "{}")
                except ValueError:
                    bad.append(r["EXPECTATION_NAME"])
            if bad:
                st.error(f"Invalid JSON in arguments for: {', '.join(bad)}")
            elif (sel["VALIDATION_STATUS"] == "INVALID").any():
                st.error("Untick INVALID rows before accepting.")
            else:
                ids = _accept(ds_id, sel)
                st.success(f"Created {len(ids)} rule(s): {', '.join(map(str, ids))}")
                if on_change:
                    on_change()
                st.rerun()
    with a2:
        reason = st.text_input("Reject reason", placeholder="Why these don't fit (helps the AI next time)",
                               label_visibility="collapsed", key="rec_reason")
    with a3:
        if st.button(f"\u274c  Reject {len(sel)}", use_container_width=True, disabled=sel.empty, key="rec_reject"):
            _reject(sel, reason)
            st.rerun()
