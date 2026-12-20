# Business Context page for DQ Framework app (V1.9.2): business domains, processes, KPIs, dataset / column mapping,
# rule impact models, documents for the glossary search, and AI suggestions (SP_SUGGEST_BUSINESS_CONTEXT).
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import pandas as pd
from shared.db import session, FQN, get_columns, business_settings
from shared.helpers import empty_state, div, sticky_header, flush_toast

IMPACT_TYPES = ["REVENUE", "COST", "COMPLIANCE", "CUSTOMER_EXPERIENCE", "OPERATIONAL"]
IMPACT_MODELS = ["NONE", "FIXED_PER_RECORD", "SUM_OF_COLUMN", "FIXED_PER_FAILURE", "CUSTOM_SQL"]
DOC_TYPES = ["POLICY", "DATA_CONTRACT", "SLA", "RUNBOOK", "OTHER"]


def _df(sql, params=None):
    return session.sql(sql, params=params or []).to_pandas()


def _run(sql, params=None):
    session.sql(sql, params=params or []).collect()


def _done(msg):
    st.cache_data.clear()
    st.session_state["_toast_msg"] = msg
    st.rerun()


def _nz(v):
    """pandas NaN / empty string -> None for bound parameters."""
    if v is None or (isinstance(v, float) and pd.isna(v)) or (isinstance(v, str) and not v.strip()):
        return None
    return v.item() if hasattr(v, "item") else v


@st.cache_data(ttl=60)
def _domains():
    return _df(f"SELECT DOMAIN_ID, DOMAIN_NAME, DESCRIPTION, OWNER_NAME, OWNER_EMAIL FROM {FQN}.DQ_BUSINESS_DOMAIN ORDER BY DOMAIN_NAME")


@st.cache_data(ttl=60)
def _processes():
    return _df(f"""SELECT p.PROCESS_ID, p.PROCESS_NAME, d.DOMAIN_NAME, p.CRITICALITY, p.OWNER_NAME, p.OWNER_EMAIL,
                          p.SLA_DESCRIPTION, p.DESCRIPTION, p.DOMAIN_ID
                   FROM {FQN}.DQ_BUSINESS_PROCESS p LEFT JOIN {FQN}.DQ_BUSINESS_DOMAIN d ON d.DOMAIN_ID = p.DOMAIN_ID
                   ORDER BY d.DOMAIN_NAME, p.PROCESS_NAME""")


@st.cache_data(ttl=60)
def _kpis():
    return _df(f"""SELECT k.KPI_ID, k.KPI_NAME, p.PROCESS_NAME, k.IS_REGULATORY, k.REGULATION, k.CONSUMERS, k.DESCRIPTION
                   FROM {FQN}.DQ_BUSINESS_KPI k LEFT JOIN {FQN}.DQ_BUSINESS_PROCESS p ON p.PROCESS_ID = k.PROCESS_ID
                   ORDER BY p.PROCESS_NAME, k.KPI_NAME""")


@st.cache_data(ttl=60)
def _datasets():
    return _df(f"""SELECT DATASET_ID, DATASET_NAME, DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME
                   FROM {FQN}.DQ_DATASET ORDER BY DATASET_NAME""")


def _pick_dataset(key):
    ds = _datasets()
    if ds.empty:
        empty_state("\U0001f4e6", "No datasets", "Create a dataset first.")
        return None
    opts = dict(zip(ds["DATASET_NAME"], ds["DATASET_ID"].astype(int)))
    name = st.selectbox("Dataset", list(opts), key=key)
    return ds[ds["DATASET_ID"] == opts[name]].iloc[0]


def _delete_picker(df, id_col, label_col, table, key):
    if df.empty:
        return
    with st.expander("Delete"):
        opts = dict(zip(df[label_col].astype(str), df[id_col].astype(int)))
        sel = st.selectbox("Item", list(opts), key=f"{key}_del")
        if st.button("Delete", key=f"{key}_del_btn", type="secondary"):
            _run(f"DELETE FROM {FQN}.{table} WHERE {id_col} = ?", [opts[sel]])
            _done(f"Deleted {sel}")


def _tab_domains():
    st.markdown("##### Business domains")
    dom = _domains()
    with st.form("bc_dom_add", clear_on_submit=True):
        c1, c2 = st.columns(2)
        name = c1.text_input("Domain name *", placeholder="Finance")
        owner = c2.text_input("Owner (team or person)")
        desc = c1.text_area("Description", height=80)
        email = c2.text_input("Owner email")
        if st.form_submit_button("Add domain", type="primary") and name.strip():
            _run(f"INSERT INTO {FQN}.DQ_BUSINESS_DOMAIN (DOMAIN_NAME, DESCRIPTION, OWNER_NAME, OWNER_EMAIL) VALUES (?, ?, ?, ?)",
                 [name.strip(), _nz(desc), _nz(owner), _nz(email)])
            _done(f"Domain {name} added")
    st.dataframe(dom.drop(columns=["DOMAIN_ID"]), use_container_width=True, hide_index=True)
    _delete_picker(dom, "DOMAIN_ID", "DOMAIN_NAME", "DQ_BUSINESS_DOMAIN", "bc_dom")

    div()
    st.markdown("##### Business processes")
    proc = _processes()
    if dom.empty:
        st.info("Add a domain first.")
        return
    dom_opts = dict(zip(dom["DOMAIN_NAME"], dom["DOMAIN_ID"].astype(int)))
    with st.form("bc_proc_add", clear_on_submit=True):
        c1, c2 = st.columns(2)
        dname = c1.selectbox("Domain *", list(dom_opts))
        pname = c2.text_input("Process name *", placeholder="Order-to-Cash")
        crit = c1.slider("Criticality", 1, 5, 3, help="1 = low, 5 = business critical. Weighs the Business Impact Score.")
        sla = c2.text_input("SLA", placeholder="Invoices sent within 24 h of shipment")
        owner = c1.text_input("Owner (empty = domain owner)")
        email = c2.text_input("Owner email")
        desc = st.text_area("Description", height=80)
        if st.form_submit_button("Add process", type="primary") and pname.strip():
            _run(f"""INSERT INTO {FQN}.DQ_BUSINESS_PROCESS (DOMAIN_ID, PROCESS_NAME, DESCRIPTION, CRITICALITY, OWNER_NAME,
                     OWNER_EMAIL, SLA_DESCRIPTION) VALUES (?, ?, ?, ?, ?, ?, ?)""",
                 [dom_opts[dname], pname.strip(), _nz(desc), int(crit), _nz(owner), _nz(email), _nz(sla)])
            _done(f"Process {pname} added")
    st.dataframe(proc.drop(columns=["PROCESS_ID", "DOMAIN_ID"]), use_container_width=True, hide_index=True)
    _delete_picker(proc, "PROCESS_ID", "PROCESS_NAME", "DQ_BUSINESS_PROCESS", "bc_proc")


def _tab_kpis():
    st.markdown("##### KPIs, reports and data products")
    proc = _processes()
    if proc.empty:
        st.info("Add a business process first.")
        return
    p_opts = dict(zip(proc["PROCESS_NAME"], proc["PROCESS_ID"].astype(int)))
    with st.form("bc_kpi_add", clear_on_submit=True):
        c1, c2 = st.columns(2)
        pname = c1.selectbox("Process *", list(p_opts))
        kname = c2.text_input("KPI name *", placeholder="Days Sales Outstanding")
        consumers = c1.text_input("Used by", placeholder="CFO dashboard, monthly close pack")
        reg = c2.checkbox("Regulatory reporting")
        regulation = c2.text_input("Regulation", placeholder="SOX")
        desc = st.text_area("Description", height=80)
        if st.form_submit_button("Add KPI", type="primary") and kname.strip():
            _run(f"""INSERT INTO {FQN}.DQ_BUSINESS_KPI (PROCESS_ID, KPI_NAME, DESCRIPTION, CONSUMERS, IS_REGULATORY, REGULATION)
                     VALUES (?, ?, ?, ?, ?, ?)""",
                 [p_opts[pname], kname.strip(), _nz(desc), _nz(consumers), bool(reg), _nz(regulation)])
            _done(f"KPI {kname} added")
    kpi = _kpis()
    st.dataframe(kpi.drop(columns=["KPI_ID"]), use_container_width=True, hide_index=True)
    _delete_picker(kpi, "KPI_ID", "KPI_NAME", "DQ_BUSINESS_KPI", "bc_kpi")


def _tab_dataset_map():
    st.markdown("##### Which business process uses each dataset")
    ds = _pick_dataset("bc_map_ds")
    proc = _processes()
    if ds is None:
        return
    if proc.empty:
        st.info("Add a business process first.")
        return
    ds_id = int(ds["DATASET_ID"])
    cur = _df(f"""SELECT m.PROCESS_ID, p.PROCESS_NAME, k.KPI_NAME, m.BUSINESS_ENTITY, m.DOWNSTREAM_CONSUMERS, m.IS_PRIMARY
                  FROM {FQN}.DQ_DATASET_BUSINESS_MAP m
                  LEFT JOIN {FQN}.DQ_BUSINESS_PROCESS p ON p.PROCESS_ID = m.PROCESS_ID
                  LEFT JOIN {FQN}.DQ_BUSINESS_KPI k ON k.KPI_ID = m.KPI_ID
                  WHERE m.DATASET_ID = ?""", [ds_id])
    if cur.empty:
        st.warning("Not mapped: failures of this dataset are scored with default criticality and no owner.")
    else:
        st.dataframe(cur.drop(columns=["PROCESS_ID"]), use_container_width=True, hide_index=True)

    p_opts = dict(zip(proc["PROCESS_NAME"], proc["PROCESS_ID"].astype(int)))
    kpi = _kpis()
    with st.form("bc_map_add", clear_on_submit=True):
        c1, c2 = st.columns(2)
        pname = c1.selectbox("Process *", list(p_opts))
        k_opts = {"(none)": None}
        k_opts.update({r.KPI_NAME: int(r.KPI_ID) for r in kpi[kpi["PROCESS_NAME"] == pname].itertuples()} if not kpi.empty else {})
        kname = c2.selectbox("KPI", list(k_opts), help="KPIs of the selected process; save to refresh the list")
        entity = c1.text_input("Business entity", placeholder="Order")
        consumers = c2.text_input("Downstream consumers", placeholder="Billing, Finance mart")
        primary = st.checkbox("Primary process (used for scoring)", value=cur.empty)
        if st.form_submit_button("Save mapping", type="primary"):
            if primary:
                _run(f"UPDATE {FQN}.DQ_DATASET_BUSINESS_MAP SET IS_PRIMARY = FALSE WHERE DATASET_ID = ?", [ds_id])
            _run(f"DELETE FROM {FQN}.DQ_DATASET_BUSINESS_MAP WHERE DATASET_ID = ? AND PROCESS_ID = ?", [ds_id, p_opts[pname]])
            _run(f"""INSERT INTO {FQN}.DQ_DATASET_BUSINESS_MAP (DATASET_ID, PROCESS_ID, KPI_ID, BUSINESS_ENTITY,
                     DOWNSTREAM_CONSUMERS, IS_PRIMARY) VALUES (?, ?, ?, ?, ?, ?)""",
                 [ds_id, p_opts[pname], k_opts[kname], _nz(entity), _nz(consumers), bool(primary)])
            _done(f"{ds['DATASET_NAME']} mapped to {pname}")
    if not cur.empty:
        with st.expander("Remove a mapping"):
            rm = st.selectbox("Process", cur["PROCESS_NAME"].tolist(), key="bc_map_rm")
            if st.button("Remove", key="bc_map_rm_btn"):
                pid = int(cur[cur["PROCESS_NAME"] == rm].iloc[0]["PROCESS_ID"])
                _run(f"DELETE FROM {FQN}.DQ_DATASET_BUSINESS_MAP WHERE DATASET_ID = ? AND PROCESS_ID = ?", [ds_id, pid])
                _done("Mapping removed")


def _dataset_columns(ds):
    cols = []
    if ds["TABLE_NAME"]:
        try:
            cols = get_columns(ds["DATABASE_NAME"], ds["SCHEMA_NAME"], ds["TABLE_NAME"])
        except Exception:
            cols = []
    if not cols:
        cols = _df(f"SELECT DISTINCT COLUMN_NAME FROM {FQN}.DQ_RULE_CONFIG WHERE DATASET_ID = ? AND COLUMN_NAME IS NOT NULL",
                   [int(ds["DATASET_ID"])])["COLUMN_NAME"].tolist()
    return [str(c).upper() for c in cols]


def _tab_columns():
    st.markdown("##### Business meaning of columns")
    ds = _pick_dataset("bc_col_ds")
    if ds is None:
        return
    ds_id = int(ds["DATASET_ID"])
    cur = _df(f"""SELECT UPPER(COLUMN_NAME) AS COLUMN_NAME, BUSINESS_TERM, DEFINITION, IS_CDE, IS_PII, IS_VALUE_COLUMN, SOURCE
                  FROM {FQN}.DQ_COLUMN_BUSINESS_MAP WHERE DATASET_ID = ?""", [ds_id])
    base = pd.DataFrame({"COLUMN_NAME": _dataset_columns(ds)})
    grid = base.merge(cur, on="COLUMN_NAME", how="outer") if not base.empty else cur
    for c in ("IS_CDE", "IS_PII", "IS_VALUE_COLUMN"):
        grid[c] = grid[c].fillna(False).astype(bool)
    st.caption("CDE = critical data element (raises the score). Value column = monetary amount for the SUM_OF_COLUMN "
               "impact model. PII columns are masked in agent answers.")
    edited = st.data_editor(
        grid, key=f"bc_col_grid_{ds_id}", hide_index=True, use_container_width=True,
        disabled=["COLUMN_NAME", "SOURCE"],
        column_config={"DEFINITION": st.column_config.TextColumn(width="large"),
                       "IS_CDE": st.column_config.CheckboxColumn("CDE"),
                       "IS_PII": st.column_config.CheckboxColumn("PII"),
                       "IS_VALUE_COLUMN": st.column_config.CheckboxColumn("Value column")})
    if st.button("Save columns", type="primary", key="bc_col_save"):
        n = 0
        for r in edited.itertuples(index=False):
            if not (_nz(r.BUSINESS_TERM) or _nz(r.DEFINITION) or r.IS_CDE or r.IS_PII or r.IS_VALUE_COLUMN):
                continue
            _run(f"""MERGE INTO {FQN}.DQ_COLUMN_BUSINESS_MAP t
                     USING (SELECT ?::NUMBER AS DATASET_ID, ?::VARCHAR AS COLUMN_NAME) s
                     ON t.DATASET_ID = s.DATASET_ID AND UPPER(t.COLUMN_NAME) = s.COLUMN_NAME
                     WHEN MATCHED THEN UPDATE SET BUSINESS_TERM = ?, DEFINITION = ?, IS_CDE = ?, IS_PII = ?, IS_VALUE_COLUMN = ?,
                          SOURCE = 'MANUAL', UPDATED_BY = CURRENT_USER(), UPDATED_AT = CURRENT_TIMESTAMP()
                     WHEN NOT MATCHED THEN INSERT (DATASET_ID, COLUMN_NAME, BUSINESS_TERM, DEFINITION, IS_CDE, IS_PII, IS_VALUE_COLUMN)
                          VALUES (s.DATASET_ID, s.COLUMN_NAME, ?, ?, ?, ?, ?)""",
                 [ds_id, r.COLUMN_NAME] + [_nz(r.BUSINESS_TERM), _nz(r.DEFINITION), bool(r.IS_CDE), bool(r.IS_PII),
                                           bool(r.IS_VALUE_COLUMN)] * 2)
            n += 1
        _done(f"Saved {n} column(s)")
    div()
    _suggestions(ds_id)


def _suggestions(ds_id):
    st.markdown("##### AI suggestions")
    st.caption("AI_COMPLETE reads column names, types, profile groups and rules only, not data values. "
               "Accepting overwrites terms, flags, impact type and consequence; costs and value columns are kept.")
    if st.button("\u2728 Suggest business context", key="bc_ai"):
        with st.spinner("Asking the model..."):
            try:
                out = session.sql(f"CALL {FQN}.SP_SUGGEST_BUSINESS_CONTEXT(?)", params=[ds_id]).collect()[0][0]
                out = json_lib.loads(out) if isinstance(out, str) else out
            except Exception as e:
                out = {"status": "ERROR", "note": str(e).splitlines()[0][:300]}
        if out.get("status") == "OK":
            _done(f"{out.get('columns', 0)} column and {out.get('rules', 0)} rule suggestions")
        st.error(out.get("note") or out.get("status"))
    sug = _df(f"""SELECT TARGET_TYPE, TARGET_KEY, SUGGESTION, MODEL_NAME, CREATED_AT
                  FROM {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS WHERE DATASET_ID = ? AND STATUS = 'PENDING'
                  ORDER BY TARGET_TYPE, TARGET_KEY""", [ds_id])
    if sug.empty:
        return
    st.dataframe(sug, use_container_width=True, hide_index=True)
    c1, c2, c3 = st.columns(3)
    if c1.button("Accept column suggestions", key="bc_ai_cols"):
        _run(f"""MERGE INTO {FQN}.DQ_COLUMN_BUSINESS_MAP t
                 USING (SELECT DATASET_ID, TARGET_KEY AS COLUMN_NAME, SUGGESTION:business_term::STRING AS BT,
                               SUGGESTION:definition::STRING AS DEF, SUGGESTION:is_cde::BOOLEAN AS CDE,
                               SUGGESTION:is_pii::BOOLEAN AS PII, SUGGESTION:is_value_column::BOOLEAN AS VAL
                        FROM {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS
                        WHERE DATASET_ID = ? AND TARGET_TYPE = 'COLUMN' AND STATUS = 'PENDING') s
                 ON t.DATASET_ID = s.DATASET_ID AND UPPER(t.COLUMN_NAME) = s.COLUMN_NAME
                 WHEN MATCHED THEN UPDATE SET BUSINESS_TERM = s.BT, DEFINITION = s.DEF, IS_CDE = s.CDE, IS_PII = s.PII,
                      IS_VALUE_COLUMN = s.VAL, SOURCE = 'AI', UPDATED_BY = CURRENT_USER(), UPDATED_AT = CURRENT_TIMESTAMP()
                 WHEN NOT MATCHED THEN INSERT (DATASET_ID, COLUMN_NAME, BUSINESS_TERM, DEFINITION, IS_CDE, IS_PII, IS_VALUE_COLUMN, SOURCE)
                      VALUES (s.DATASET_ID, s.COLUMN_NAME, s.BT, s.DEF, s.CDE, s.PII, s.VAL, 'AI')""", [ds_id])
        _run(f"UPDATE {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS SET STATUS = 'ACCEPTED' WHERE DATASET_ID = ? AND TARGET_TYPE = 'COLUMN' AND STATUS = 'PENDING'", [ds_id])
        _done("Column suggestions accepted")
    if c2.button("Accept rule suggestions", key="bc_ai_rules"):
        _run(f"""MERGE INTO {FQN}.DQ_RULE_BUSINESS_IMPACT t
                 USING (SELECT TARGET_KEY::NUMBER AS RULE_CONFIG_ID, SUGGESTION:impact_type::STRING AS IT,
                               SUGGESTION:impact_model::STRING AS IM, SUGGESTION:consequence_text::STRING AS CT,
                               SUGGESTION:recommended_action::STRING AS RA
                        FROM {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS
                        WHERE DATASET_ID = ? AND TARGET_TYPE = 'RULE' AND STATUS = 'PENDING') s
                 ON t.RULE_CONFIG_ID = s.RULE_CONFIG_ID
                 WHEN MATCHED THEN UPDATE SET IMPACT_TYPE = s.IT, CONSEQUENCE_TEXT = s.CT, RECOMMENDED_ACTION = s.RA,
                      IMPACT_MODEL = IFF(t.IMPACT_MODEL IS NULL OR t.IMPACT_MODEL = 'NONE', s.IM, t.IMPACT_MODEL),
                      SOURCE = 'AI', UPDATED_BY = CURRENT_USER(), UPDATED_AT = CURRENT_TIMESTAMP()
                 WHEN NOT MATCHED THEN INSERT (RULE_CONFIG_ID, IMPACT_TYPE, IMPACT_MODEL, CONSEQUENCE_TEXT, RECOMMENDED_ACTION, SOURCE)
                      VALUES (s.RULE_CONFIG_ID, s.IT, s.IM, s.CT, s.RA, 'AI')""", [ds_id])
        _run(f"UPDATE {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS SET STATUS = 'ACCEPTED' WHERE DATASET_ID = ? AND TARGET_TYPE = 'RULE' AND STATUS = 'PENDING'", [ds_id])
        _done("Rule suggestions accepted: set costs or value columns in Rule impact")
    if c3.button("Reject all", key="bc_ai_reject"):
        _run(f"UPDATE {FQN}.DQ_BUSINESS_CONTEXT_SUGGESTIONS SET STATUS = 'REJECTED' WHERE DATASET_ID = ? AND STATUS = 'PENDING'", [ds_id])
        _done("Suggestions rejected")


def _tab_rule_impact():
    st.markdown("##### How a failure of each rule is valued")
    ds = _pick_dataset("bc_rule_ds")
    if ds is None:
        return
    ds_id = int(ds["DATASET_ID"])
    grid = _df(f"""
        SELECT rc.RULE_CONFIG_ID, rc.EXPECTATION_NAME, rc.COLUMN_NAME, rc.SEVERITY,
               COALESCE(bi.IMPACT_TYPE, 'OPERATIONAL') AS IMPACT_TYPE, COALESCE(bi.IMPACT_MODEL, 'NONE') AS IMPACT_MODEL,
               bi.COST_PER_RECORD::FLOAT AS COST_PER_RECORD, bi.VALUE_COLUMN,
               bi.FIXED_COST_PER_FAILURE::FLOAT AS FIXED_COST_PER_FAILURE, bi.CURRENCY,
               bi.CONSEQUENCE_TEXT, bi.RECOMMENDED_ACTION, bi.CUSTOM_IMPACT_SQL, bi.SOURCE
        FROM {FQN}.DQ_RULE_CONFIG rc
        LEFT JOIN {FQN}.DQ_RULE_BUSINESS_IMPACT bi ON bi.RULE_CONFIG_ID = rc.RULE_CONFIG_ID
        WHERE rc.DATASET_ID = ? ORDER BY rc.RULE_CONFIG_ID""", [ds_id])
    if grid.empty:
        empty_state("\u2699\ufe0f", "No rules", "Add rules to this dataset first.")
        return
    with st.expander("Impact models"):
        st.markdown(
            "- **FIXED_PER_RECORD**: failed records \u00d7 *cost per record* (manual fix effort, returned mail, ...)\n"
            "- **SUM_OF_COLUMN**: sum of the *value column* over the captured failed rows (order amount, invoice "
            "total); extrapolated when capture was capped. Empty value column = the dataset column flagged as value column\n"
            "- **FIXED_PER_FAILURE**: *fixed cost per failure* once per failed run (aggregate, table and schema checks)\n"
            "- **CUSTOM_SQL**: a `SELECT` returning one number; `{FAILED_ROWS}` is replaced by the failed rows of the rule. "
            "Runs as the framework owner: trusted SQL only\n"
            "- **NONE**: scored for priority only, no amount")
    edited = st.data_editor(
        grid, key=f"bc_rule_grid_{ds_id}", hide_index=True, use_container_width=True,
        disabled=["RULE_CONFIG_ID", "EXPECTATION_NAME", "COLUMN_NAME", "SEVERITY", "SOURCE"],
        column_config={
            "IMPACT_TYPE": st.column_config.SelectboxColumn(options=IMPACT_TYPES, required=True),
            "IMPACT_MODEL": st.column_config.SelectboxColumn(options=IMPACT_MODELS, required=True),
            "COST_PER_RECORD": st.column_config.NumberColumn(min_value=0.0, format="%.2f"),
            "FIXED_COST_PER_FAILURE": st.column_config.NumberColumn(min_value=0.0, format="%.2f"),
            "CURRENCY": st.column_config.TextColumn(max_chars=3, help="Empty = default currency in Settings"),
            "CONSEQUENCE_TEXT": st.column_config.TextColumn("Consequence (business language)", width="large"),
            "RECOMMENDED_ACTION": st.column_config.TextColumn(width="medium"),
        })
    if st.button("Save rule impact", type="primary", key="bc_rule_save"):
        n = 0
        for r in edited.itertuples(index=False):
            vals = [r.IMPACT_TYPE, r.IMPACT_MODEL, _nz(r.COST_PER_RECORD), _nz(r.VALUE_COLUMN), _nz(r.FIXED_COST_PER_FAILURE),
                    _nz(r.CUSTOM_IMPACT_SQL), (_nz(r.CURRENCY) or "").upper() or None, _nz(r.CONSEQUENCE_TEXT),
                    _nz(r.RECOMMENDED_ACTION)]
            if r.IMPACT_MODEL == "NONE" and not (vals[7] or vals[8]) and pd.isna(r.SOURCE):
                continue
            _run(f"""MERGE INTO {FQN}.DQ_RULE_BUSINESS_IMPACT t USING (SELECT ?::NUMBER AS RULE_CONFIG_ID) s
                     ON t.RULE_CONFIG_ID = s.RULE_CONFIG_ID
                     WHEN MATCHED THEN UPDATE SET IMPACT_TYPE = ?, IMPACT_MODEL = ?, COST_PER_RECORD = ?, VALUE_COLUMN = ?,
                          FIXED_COST_PER_FAILURE = ?, CUSTOM_IMPACT_SQL = ?, CURRENCY = ?, CONSEQUENCE_TEXT = ?,
                          RECOMMENDED_ACTION = ?, SOURCE = 'MANUAL', UPDATED_BY = CURRENT_USER(), UPDATED_AT = CURRENT_TIMESTAMP()
                     WHEN NOT MATCHED THEN INSERT (RULE_CONFIG_ID, IMPACT_TYPE, IMPACT_MODEL, COST_PER_RECORD, VALUE_COLUMN,
                          FIXED_COST_PER_FAILURE, CUSTOM_IMPACT_SQL, CURRENCY, CONSEQUENCE_TEXT, RECOMMENDED_ACTION)
                          VALUES (s.RULE_CONFIG_ID, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                 [int(r.RULE_CONFIG_ID)] + vals * 2)
            n += 1
        _done(f"Saved impact for {n} rule(s). New runs are scored with it; re-score older runs in Business Impact.")


def _tab_docs():
    st.markdown("##### Policies, data contracts and SLAs")
    st.caption("Indexed by the glossary search service (refresh lag 1 hour), so the agent can cite them.")
    dom = _domains()
    d_opts = {"(none)": None}
    d_opts.update(dict(zip(dom["DOMAIN_NAME"], dom["DOMAIN_ID"].astype(int))) if not dom.empty else {})
    with st.form("bc_doc_add", clear_on_submit=True):
        c1, c2, c3 = st.columns([3, 1, 1])
        title = c1.text_input("Title *")
        dtype = c2.selectbox("Type", DOC_TYPES)
        dname = c3.selectbox("Domain", list(d_opts))
        content = st.text_area("Content *", height=180)
        if st.form_submit_button("Add document", type="primary") and title.strip() and content.strip():
            _run(f"INSERT INTO {FQN}.DQ_BUSINESS_DOCS (TITLE, DOC_TYPE, DOMAIN_ID, CONTENT) VALUES (?, ?, ?, ?)",
                 [title.strip(), dtype, d_opts[dname], content.strip()])
            _done(f"Document {title} added")
    docs = _df(f"""SELECT dc.DOC_ID, dc.TITLE, dc.DOC_TYPE, d.DOMAIN_NAME, LEFT(dc.CONTENT, 200) AS PREVIEW, dc.CREATED_AT
                   FROM {FQN}.DQ_BUSINESS_DOCS dc LEFT JOIN {FQN}.DQ_BUSINESS_DOMAIN d ON d.DOMAIN_ID = dc.DOMAIN_ID
                   ORDER BY dc.CREATED_AT DESC""")
    st.dataframe(docs.drop(columns=["DOC_ID"]), use_container_width=True, hide_index=True)
    _delete_picker(docs, "DOC_ID", "TITLE", "DQ_BUSINESS_DOCS", "bc_doc")


def _tab_settings():
    st.markdown("##### Scoring and agent settings")
    st.caption("Business Impact Score = 100 \u00d7 (severity, process criticality, failure breadth and CDE, weighted), "
               "\u00d7 the regulatory multiplier for regulatory KPIs, capped at 100.")
    cur = _df(f"SELECT SETTING_KEY, SETTING_VALUE, DESCRIPTION FROM {FQN}.DQ_BUSINESS_SETTINGS ORDER BY SETTING_KEY")
    edited = st.data_editor(cur, key="bc_settings", hide_index=True, use_container_width=True,
                            disabled=["SETTING_KEY", "DESCRIPTION"])
    if st.button("Save settings", type="primary", key="bc_settings_save"):
        for r in edited.itertuples(index=False):
            if r.SETTING_KEY in ("SCORE_WEIGHTS", "TIER_THRESHOLDS"):
                try:
                    json_lib.loads(r.SETTING_VALUE)
                except (TypeError, ValueError):
                    st.error(f"{r.SETTING_KEY} must be JSON")
                    return
            _run(f"UPDATE {FQN}.DQ_BUSINESS_SETTINGS SET SETTING_VALUE = ?, UPDATED_AT = CURRENT_TIMESTAMP() WHERE SETTING_KEY = ?",
                 [_nz(r.SETTING_VALUE), r.SETTING_KEY])
        _done("Settings saved")


def page():
    sticky_header("Business &rsaquo; Business Context", "What the data means to the business, who owns it, what a failure costs")
    flush_toast()
    if not business_settings():
        empty_state("\U0001f3f7\ufe0f", "Business context is not deployed",
                    "Deploy ddl_dml/V1.9.2__business_context.sql (deploy.py --phase tables).")
        return
    tabs = st.tabs(["Domains & processes", "KPIs", "Dataset mapping", "Columns", "Rule impact", "Documents", "Settings"])
    with tabs[0]:
        _tab_domains()
    with tabs[1]:
        _tab_kpis()
    with tabs[2]:
        _tab_dataset_map()
    with tabs[3]:
        _tab_columns()
    with tabs[4]:
        _tab_rule_impact()
    with tabs[5]:
        _tab_docs()
    with tabs[6]:
        _tab_settings()
