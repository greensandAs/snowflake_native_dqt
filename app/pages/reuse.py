# Reuse rules tab: apply a rule set or another dataset's rules to this dataset, with column mapping and preview
# Co-authored with CoCo

import json as json_lib
import pandas as pd
import streamlit as st
from shared.db import session, FQN
from shared.helpers import empty_state

STATUS_ICON = {"VALID": "\u2705", "WARN": "\u26a0\ufe0f", "NEEDS_MAPPING": "\U0001f9e9", "INVALID": "\u274c",
               "DUPLICATE": "\u267b\ufe0f", "SKIPPED": "\u23ed\ufe0f"}


def call_library(action, args):
    """Fixed CALL; action and args are bound parameters."""
    raw = session.sql(f"CALL {FQN}.SP_RULE_LIBRARY(?, PARSE_JSON(?)::OBJECT)",
                      params=[action, json_lib.dumps(args)]).collect()[0][0]
    return json_lib.loads(raw) if isinstance(raw, str) else raw


@st.cache_data(ttl=60)
def load_rule_sets():
    return session.sql(
        f"SELECT s.RULE_SET_ID, s.RULE_SET_NAME, COUNT(m.TEMPLATE_ID) AS TEMPLATES "
        f"FROM {FQN}.DQ_RULE_SET s LEFT JOIN {FQN}.DQ_RULE_SET_MEMBER m ON m.RULE_SET_ID = s.RULE_SET_ID "
        f"GROUP BY 1, 2 ORDER BY 2").to_pandas()


@st.cache_data(ttl=60)
def load_other_datasets(ds_id):
    return session.sql(
        f"SELECT d.DATASET_ID, d.DATASET_NAME, d.PROJECT_NAME, COUNT(r.RULE_CONFIG_ID) AS RULES "
        f"FROM {FQN}.DQ_DATASET d JOIN {FQN}.DQ_RULE_CONFIG r ON r.DATASET_ID = d.DATASET_ID AND r.IS_ACTIVE "
        f"WHERE d.DATASET_ID <> ? GROUP BY 1, 2, 3 ORDER BY 3, 2", params=[ds_id]).to_pandas()


def render_reuse_tab(ds_id, ds_name, on_change=None):
    st.caption("Reuse rules from a rule set or another dataset. Columns and source tables are re-pointed at "
               f"\u201c{ds_name}\u201d, every rule is validated and dry-run, and nothing is saved until you apply.")
    state_key = f"reuse_{ds_id}"
    c1, c2 = st.columns([1, 2])
    with c1:
        src_type = st.radio("Reuse from", ["Rule set", "Another dataset"], horizontal=True, key=f"{state_key}_type")
    with c2:
        if src_type == "Rule set":
            sets = load_rule_sets()
            if sets.empty:
                empty_state("\U0001f4da", "No rule sets yet",
                            "Create one on the Rule Library page, or save existing rules as templates.")
                return
            opts = {f"{r.RULE_SET_NAME} ({r.TEMPLATES} rules)": int(r.RULE_SET_ID) for r in sets.itertuples()}
            source_id = opts[st.selectbox("Rule set", list(opts), key=f"{state_key}_set")]
        else:
            others = load_other_datasets(ds_id)
            if others.empty:
                empty_state("\U0001f4e6", "No other dataset has rules yet")
                return
            opts = {f"{r.PROJECT_NAME} \u203a {r.DATASET_NAME} ({r.RULES} rules)": int(r.DATASET_ID)
                    for r in others.itertuples()}
            source_id = opts[st.selectbox("Dataset", list(opts), key=f"{state_key}_ds")]
    link = st.toggle("Keep linked to the template (updates sync)", value=True, key=f"{state_key}_link",
                     help="Linked rules follow later template edits. Off = independent copies. "
                          "Copying from a dataset links only rules that came from a template.")
    source = {"source_type": "RULE_SET" if src_type == "Rule set" else "DATASET", "source_id": source_id}

    if st.button("\U0001f50d  Preview", key=f"{state_key}_preview"):
        st.session_state[state_key] = {"source": source, "column_map": {}, "skip": []}
    ctx = st.session_state.get(state_key)
    if not ctx or ctx["source"] != source:
        return

    with st.spinner("Resolving and validating rules\u2026"):
        res = call_library("REUSE", {**ctx["source"], "target_dataset_id": ds_id, "column_map": ctx["column_map"],
                                     "skip": ctx["skip"], "link": link, "apply": False})
    if res.get("status") != "SUCCESS":
        st.error(f"Preview failed: {res.get('error') or res}")
        return
    rules = res["rules"]
    st.markdown(" \u00b7 ".join(f"{STATUS_ICON.get(k, '')} {k.replace('_', ' ').title()}: **{v}**"
                                for k, v in res["counts"].items()))

    # column mapping for rules that need it
    needs = {}
    for r in rules:
        for orig, cands in (r.get("candidates") or {}).items():
            needs.setdefault(orig, cands)
    new_map = dict(ctx["column_map"])
    if needs:
        st.markdown("**Map columns that don't exist in this dataset**")
        cols = st.columns(min(3, len(needs)))
        for i, (orig, cands) in enumerate(sorted(needs.items())):
            with cols[i % len(cols)]:
                choice = st.selectbox(orig, ["\u2014 not mapped \u2014"] + cands, key=f"{state_key}_map_{orig}",
                                      help="Only columns of a compatible type are listed")
                if choice != "\u2014 not mapped \u2014":
                    new_map[orig] = choice

    df = pd.DataFrame([{
        "INCLUDE": r["status"] in ("VALID", "WARN"),
        "STATUS": f"{STATUS_ICON.get(r['status'], '')} {r['status']}",
        "RULE": r["expectation"], "COLUMN": r.get("column"), "SEVERITY": r.get("severity"),
        "PASS_RATE": r.get("pass_rate"), "NOTES": "; ".join(r.get("messages") or []),
        "CONFIG": json_lib.dumps(r.get("kwargs")) if r.get("kwargs") else None, "KEY": r["key"],
    } for r in rules])
    edited = st.data_editor(
        df, hide_index=True, use_container_width=True, key=f"{state_key}_grid",
        disabled=[c for c in df.columns if c != "INCLUDE"],
        column_config={"KEY": None, "PASS_RATE": st.column_config.NumberColumn("Pass % today", format="%.1f"),
                       "INCLUDE": st.column_config.CheckboxColumn("Apply"),
                       "CONFIG": st.column_config.TextColumn("Resolved config", width="medium"),
                       "NOTES": st.column_config.TextColumn("Notes", width="large")})
    skip = [k for k, inc in zip(edited["KEY"], edited["INCLUDE"]) if not inc]

    b1, b2, _ = st.columns([1, 1, 3])
    with b1:
        if st.button("\U0001f504  Re-check", key=f"{state_key}_recheck", disabled=new_map == ctx["column_map"]):
            ctx.update({"column_map": new_map})
            st.rerun()
    with b2:
        ready = [r for r in rules if r["key"] not in skip and r["status"] in ("VALID", "WARN")]
        if st.button(f"\u2714\ufe0f  Apply {len(ready)} rule(s)", type="primary", key=f"{state_key}_apply",
                     disabled=not ready or new_map != ctx["column_map"]):
            with st.spinner("Creating rules\u2026"):
                out = call_library("REUSE", {**ctx["source"], "target_dataset_id": ds_id, "column_map": new_map,
                                             "skip": skip, "link": link, "apply": True})
            if out.get("status") == "SUCCESS":
                st.success(f"Created {out['applied']} rule(s) on \u201c{ds_name}\u201d.")
                st.session_state.pop(state_key, None)
                if on_change:
                    on_change()
            else:
                st.error(f"Apply failed: {out.get('error') or out}")
    if new_map != ctx["column_map"]:
        st.info("Column mapping changed \u2014 click Re-check to validate before applying.")
    blocked = [r for r in rules if r["status"] in ("NEEDS_MAPPING", "INVALID") and r["key"] not in skip]
    if blocked:
        st.caption(f"{len(blocked)} rule(s) can't be applied until mapped or fixed; untick them to skip.")
