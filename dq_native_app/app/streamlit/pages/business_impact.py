# Business Impact page for DQ Framework app (V1.9.2): failed rules valued in business terms
# (DQ_BUSINESS_IMPACT_RESULTS via VW_DQ_BUSINESS_IMPACT), KPI health, trend, run narrative and re-scoring.
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import pandas as pd
from shared.db import session, FQN, business_settings
from shared.helpers import empty_state, div, sticky_header, flush_toast
from shared.charts import chart_donut
from pages.error_records import open_error_records

ASK_PAGE = "\U0001f916 Ask DQ Agent"
CONTEXT_PAGE = "\U0001f3f7\ufe0f Business Context"
TIER_ICON = {"P1": "\U0001f534", "P2": "\U0001f7e0", "P3": "\U0001f7e1", "P4": "\U0001f7e2"}


@st.cache_data(ttl=60)
def _impact(days):
    return session.sql(f"""
        SELECT DATASET_RUN_ID, RULE_CONFIG_ID, RUN_TIMESTAMP, RUN_DATE, DATASET_ID, DATASET_NAME, PROJECT_NAME,
               COALESCE(DOMAIN_NAME, '(unmapped)') AS DOMAIN_NAME, COALESCE(PROCESS_NAME, '(unmapped)') AS PROCESS_NAME,
               KPI_NAME, IS_REGULATORY, EXPECTATION_NAME, COLUMN_NAME, BUSINESS_TERM, IS_CDE, SEVERITY,
               COALESCE(IMPACT_TYPE, '(none)') AS IMPACT_TYPE, IMPACT_MODEL, FAILED_RECORDS, IMPACTED_ENTITIES,
               IMPACT_AMOUNT::FLOAT AS IMPACT_AMOUNT, CURRENCY, AMOUNT_BASIS, IMPACT_SCORE::FLOAT AS IMPACT_SCORE,
               IMPACT_TIER, CONSEQUENCE_TEXT, RECOMMENDED_ACTION, OWNER_NAME, STATUS, STATUS_MESSAGE, IS_LATEST_FOR_RULE
        FROM {FQN}.VW_DQ_BUSINESS_IMPACT
        WHERE RUN_TIMESTAMP >= DATEADD(day, -?, CURRENT_TIMESTAMP())
        ORDER BY IMPACT_SCORE DESC, IMPACT_AMOUNT DESC NULLS LAST""", params=[int(days)]).to_pandas()


@st.cache_data(ttl=60)
def _kpi_health():
    return session.sql(f"""SELECT KPI_NAME, PROCESS_NAME, DOMAIN_NAME, IS_REGULATORY, RULES_CHECKED, RULES_FAILING,
                                  PASS_RATE::FLOAT AS PASS_RATE, AMOUNT_AT_RISK::FLOAT AS AMOUNT_AT_RISK,
                                  MAX_IMPACT_SCORE::FLOAT AS MAX_IMPACT_SCORE, LAST_CHECKED_AT
                           FROM {FQN}.VW_DQ_KPI_HEALTH ORDER BY RULES_FAILING DESC, AMOUNT_AT_RISK DESC NULLS LAST""").to_pandas()


@st.cache_data(ttl=60)
def _narrative(run_id):
    rows = session.sql(f"SELECT NARRATIVE, MODEL_NAME, CREATED_AT FROM {FQN}.DQ_BUSINESS_RUN_NARRATIVE WHERE DATASET_RUN_ID = ?",
                       params=[int(run_id)]).collect()
    return rows[0].as_dict() if rows else None


def _money(v, ccy):
    if v is None or pd.isna(v):
        return "\u2014"
    for div_, sfx in ((1e9, "B"), (1e6, "M"), (1e3, "K")):
        if abs(v) >= div_:
            return f"{v / div_:,.1f}{sfx} {ccy}"
    return f"{v:,.0f} {ccy}"


def _score_run(run_id, narrative):
    try:
        out = session.sql(f"CALL {FQN}.SP_SCORE_BUSINESS_IMPACT(?, ?)", params=[int(run_id), bool(narrative)]).collect()[0][0]
        out = json_lib.loads(out) if isinstance(out, str) else out
        return out, None
    except Exception as e:
        return None, str(e).splitlines()[0][:300]


def ask_agent(question):
    st.session_state["agent_prompt"] = question
    st.session_state.page = ASK_PAGE
    st.rerun()


def page():
    sticky_header("Business &rsaquo; Business Impact", "What data quality failures cost the business, and who should act")
    flush_toast()
    settings = business_settings()
    if not settings:
        empty_state("\U0001f4bc", "Business impact is not deployed",
                    "Deploy ddl_dml/V1.9.2__business_context.sql and the procedures (deploy.py --phase tables, procedures).")
        return
    ccy = settings.get("CURRENCY") or "USD"

    f1, f2, f3 = st.columns([1, 3, 1])
    days = f1.selectbox("Period", [7, 30, 90, 365], index=1, format_func=lambda d: f"Last {d} days")
    df = _impact(days)
    if df.empty:
        empty_state("\U0001f4bc", "No scored failures in this period",
                    "Failed rules are scored after each DQ run. Map datasets and configure rule impact in Business Context.")
        if st.button("Open Business Context"):
            st.session_state.page = CONTEXT_PAGE
            st.rerun()
        return
    domains = sorted(df["DOMAIN_NAME"].unique())
    sel_domains = f2.multiselect("Domain", domains, default=domains)
    latest = f3.toggle("Current issues only", value=True, help="Latest scored failure of each rule")
    view = df[df["DOMAIN_NAME"].isin(sel_domains)]
    if latest:
        view = view[view["IS_LATEST_FOR_RULE"]]
    if view.empty:
        st.info("No failures for this selection.")
        return

    ccys = sorted(view["CURRENCY"].dropna().unique())
    main_ccy = ccys[0] if len(ccys) == 1 else ccy
    k1, k2, k3, k4, k5 = st.columns(5)
    k1.metric("Amount at risk", _money(view[view["CURRENCY"] == main_ccy]["IMPACT_AMOUNT"].sum(), main_ccy),
              help="Sum of impact amounts" + (f"; other currencies: {', '.join(c for c in ccys if c != main_ccy)}" if len(ccys) > 1 else ""))
    k2.metric("P1 issues", int((view["IMPACT_TIER"] == "P1").sum()))
    k3.metric("Failed records", f"{int(view['FAILED_RECORDS'].fillna(0).sum()):,}")
    k4.metric("Entities affected", f"{int(view['IMPACTED_ENTITIES'].fillna(0).sum()):,}")
    k5.metric("KPIs affected", int(view["KPI_NAME"].dropna().nunique()))

    gaps = view[view["STATUS"].isin(["NO_MODEL", "UNMAPPED", "AMOUNT_FAILED"])]
    if not gaps.empty:
        st.warning(f"\U0001f3f7\ufe0f  {len(gaps)} failure(s) have no amount or no business mapping "
                   f"({', '.join(f'{s}: {n}' for s, n in gaps['STATUS'].value_counts().items())}). "
                   "Configure them in Business Context to value them.")

    div()
    c_l, c_r = st.columns([7, 5])
    with c_l:
        st.markdown("##### Impact by process")
        by_proc = (view.groupby(["DOMAIN_NAME", "PROCESS_NAME"], dropna=False)
                   .agg(AMOUNT=("IMPACT_AMOUNT", "sum"), FAILURES=("RULE_CONFIG_ID", "count"),
                        MAX_SCORE=("IMPACT_SCORE", "max"))
                   .reset_index().sort_values(["MAX_SCORE", "AMOUNT"], ascending=False))
        st.dataframe(by_proc, use_container_width=True, hide_index=True,
                     column_config={"AMOUNT": st.column_config.NumberColumn(f"Amount ({main_ccy})", format="%.0f"),
                                    "MAX_SCORE": st.column_config.ProgressColumn("Max score", min_value=0, max_value=100,
                                                                                format="%.0f")})
    with c_r:
        st.markdown("##### By impact type")
        by_type = view.groupby("IMPACT_TYPE").size().reset_index(name="N")
        st.altair_chart(chart_donut(by_type, "IMPACT_TYPE", "N"), use_container_width=True)

    div()
    st.markdown("##### Issues by business impact")
    top = view.assign(TIER=view["IMPACT_TIER"].map(lambda t: f"{TIER_ICON.get(t, '')} {t}"))
    cols = ["TIER", "IMPACT_SCORE", "IMPACT_AMOUNT", "CURRENCY", "PROCESS_NAME", "KPI_NAME", "DATASET_NAME",
            "RULE_CONFIG_ID", "COLUMN_NAME", "FAILED_RECORDS", "CONSEQUENCE_TEXT", "OWNER_NAME", "DATASET_RUN_ID", "STATUS"]
    event = st.dataframe(
        top[cols], use_container_width=True, hide_index=True, on_select="rerun", selection_mode="single-row",
        key="bi_top",
        column_config={"IMPACT_SCORE": st.column_config.ProgressColumn("Score", min_value=0, max_value=100, format="%.0f"),
                       "IMPACT_AMOUNT": st.column_config.NumberColumn("Amount", format="%.0f"),
                       "CONSEQUENCE_TEXT": st.column_config.TextColumn("Consequence", width="large"),
                       "DATASET_RUN_ID": st.column_config.NumberColumn("Run", format="%d"),
                       "RULE_CONFIG_ID": st.column_config.NumberColumn("Rule", format="%d")})
    sel = event.selection.rows if event and getattr(event, "selection", None) else []
    if sel:
        r = top.iloc[sel[0]]
        with st.container(border=True):
            st.markdown(f"**Rule {int(r.RULE_CONFIG_ID)}** \u00b7 {r.EXPECTATION_NAME} on `{r.COLUMN_NAME or 'table'}` "
                        f"\u00b7 {r.DATASET_NAME} \u00b7 run {int(r.DATASET_RUN_ID)}")
            st.markdown(f"**Consequence:** {r.CONSEQUENCE_TEXT or '_not described_'}  \n"
                        f"**Recommended action:** {r.RECOMMENDED_ACTION or '_not set_'}  \n"
                        f"**Owner:** {r.OWNER_NAME or '_not set_'} \u00b7 **Amount basis:** {r.AMOUNT_BASIS or 'n/a'}"
                        + (f"  \n_{r.STATUS_MESSAGE}_" if isinstance(r.STATUS_MESSAGE, str) and r.STATUS_MESSAGE else ""))
            b1, b2 = st.columns(2)
            if b1.button("\U0001f9fe Open error records", key="bi_open_er"):
                open_error_records(int(r.DATASET_ID), int(r.DATASET_RUN_ID), int(r.RULE_CONFIG_ID))
            if b2.button("\U0001f916 Ask the agent about this issue", key="bi_ask"):
                ask_agent(f"How do the error records of rule {int(r.RULE_CONFIG_ID)} in run {int(r.DATASET_RUN_ID)} "
                          f"impact the business? Show a few examples and tell me what to do first.")

    div()
    c_l, c_r = st.columns(2)
    with c_l:
        st.markdown("##### KPI health")
        kh = _kpi_health()
        if kh.empty:
            st.caption("No KPIs defined yet.")
        else:
            st.dataframe(kh, use_container_width=True, hide_index=True,
                         column_config={"PASS_RATE": st.column_config.ProgressColumn("Pass rate", min_value=0,
                                                                                    max_value=100, format="%.0f%%"),
                                        "AMOUNT_AT_RISK": st.column_config.NumberColumn("At risk", format="%.0f")})
    with c_r:
        st.markdown("##### Trend")
        trend = (df[df["DOMAIN_NAME"].isin(sel_domains)].groupby("RUN_DATE")
                 .agg(AMOUNT=("IMPACT_AMOUNT", "sum"), P1=("IMPACT_TIER", lambda s: int((s == "P1").sum())))
                 .reset_index().set_index("RUN_DATE"))
        st.line_chart(trend, height=240)

    div()
    st.markdown("##### Run briefing")
    runs = (view.groupby(["DATASET_RUN_ID", "DATASET_NAME"]).agg(TS=("RUN_TIMESTAMP", "max")).reset_index()
            .sort_values("TS", ascending=False))
    labels = {f"Run {int(r.DATASET_RUN_ID)} \u00b7 {r.DATASET_NAME} \u00b7 {r.TS}": int(r.DATASET_RUN_ID)
              for r in runs.itertuples()}
    run_label = st.selectbox("Run", list(labels), key="bi_run")
    run_id = labels[run_label]
    nar = _narrative(run_id)
    if nar:
        st.info(nar["NARRATIVE"])
        st.caption(f"Generated by {nar['MODEL_NAME']} at {nar['CREATED_AT']}")
    b1, b2, _ = st.columns([1, 1, 3])
    msg = None
    if b1.button("\u2728 Generate briefing", key="bi_nar", help="Re-scores the run and writes an AI_COMPLETE briefing"):
        with st.spinner("Writing briefing..."):
            msg = _score_run(run_id, True)
    if b2.button("\U0001f504 Re-score run", key="bi_rescore", help="Apply the current business context to this run"):
        msg = _score_run(run_id, False)
    if msg:
        out, err = msg
        if err:
            st.error(err)
        else:
            st.cache_data.clear()
            st.session_state["_toast_msg"] = f"Run {run_id} scored: {out.get('scored', 0)} failure(s)"
            st.rerun()
