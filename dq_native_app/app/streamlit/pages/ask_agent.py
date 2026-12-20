# Ask DQ Agent page for DQ Framework app (V1.9.2): chat with the Cortex Agent DQ_BUSINESS_IMPACT_AGENT
# (ai/V3__business_impact_agent.sql) through SNOWFLAKE.CORTEX.DATA_AGENT_RUN. The same agent is available in
# Snowflake Intelligence. The response is parsed defensively: text, SQL from Analyst, tables and charts.
# Co-authored with CoCo

import streamlit as st
import json as json_lib
import re
import pandas as pd
from shared.db import session, DQ_DB, DQ_SCHEMA, agent_fqn, business_settings
from shared.helpers import empty_state, sticky_header

HISTORY_TURNS = 6
SAMPLES = [
    "Which data quality issues put the most money at risk this month?",
    "How do the current error records impact our business processes?",
    "Which KPIs are unhealthy right now, and who owns them?",
    "Show me examples of the bad records behind the top P1 issue.",
]


@st.cache_data(ttl=300)
def _agent_exists():
    name = (business_settings().get("AGENT_NAME") or "DQ_BUSINESS_IMPACT_AGENT").upper()
    name = re.sub(r"[^A-Z0-9_$]", "", name)
    try:
        rows = session.sql(f"SHOW AGENTS LIKE '{name}' IN SCHEMA \"{DQ_DB}\".\"{DQ_SCHEMA}\"").collect()
        return bool(rows), None
    except Exception as e:
        return False, str(e).splitlines()[0][:200]


def _parse(raw):
    """Agent response JSON -> {"text": str, "sql": [str], "tables": [DataFrame], "charts": [spec], "error": str|None}."""
    out = {"text": "", "sql": [], "tables": [], "charts": [], "error": None}
    try:
        resp = json_lib.loads(raw) if isinstance(raw, str) else (raw or {})
    except (TypeError, ValueError):
        out["text"] = str(raw)
        return out
    if isinstance(resp, dict) and resp.get("error") and not resp.get("content"):
        out["error"] = str(resp.get("error"))
        return out
    texts = []

    def _table(rs):
        try:
            cols = [c.get("name") for c in rs.get("resultSetMetaData", {}).get("rowType", [])]
            data = rs.get("data") or []
            if cols and data:
                out["tables"].append(pd.DataFrame(data, columns=cols))
        except Exception:
            pass

    for item in (resp.get("content") or []) if isinstance(resp, dict) else []:
        kind = item.get("type")
        if kind == "text":
            texts.append(item.get("text") or "")
        elif kind == "tool_result":
            for c in (item.get("tool_result") or {}).get("content") or []:
                js = c.get("json") if isinstance(c, dict) else None
                if isinstance(js, dict):
                    if js.get("sql"):
                        out["sql"].append(js["sql"])
                    if isinstance(js.get("result_set"), dict):
                        _table(js["result_set"])
        elif kind == "table":
            _table((item.get("table") or {}).get("result_set") or {})
        elif kind == "chart":
            spec = (item.get("chart") or {}).get("chart_spec")
            if spec:
                try:
                    out["charts"].append(json_lib.loads(spec) if isinstance(spec, str) else spec)
                except (TypeError, ValueError):
                    pass
    out["text"] = "\n\n".join(t for t in texts if t).strip()
    return out


def _ask(history, question):
    msgs = []
    for m in history[-HISTORY_TURNS:]:
        if m.get("text"):
            msgs.append({"role": m["role"], "content": [{"type": "text", "text": m["text"]}]})
    msgs.append({"role": "user", "content": [{"type": "text", "text": question}]})
    body = json_lib.dumps({"messages": msgs, "stream": False})
    try:
        raw = session.sql("SELECT SNOWFLAKE.CORTEX.DATA_AGENT_RUN(?, ?) AS R", params=[agent_fqn(), body]).collect()[0]["R"]
    except Exception as e:
        return {"text": "", "sql": [], "tables": [], "charts": [], "error": str(e).splitlines()[0][:400]}
    return _parse(raw)


def _render(m):
    if m.get("error"):
        st.error(m["error"])
    if m.get("text"):
        st.markdown(m["text"])
    for spec in m.get("charts") or []:
        try:
            st.vega_lite_chart(spec, use_container_width=True)
        except Exception:
            pass
    for df in m.get("tables") or []:
        st.dataframe(df, use_container_width=True, hide_index=True)
    if m.get("sql"):
        with st.expander("SQL used"):
            for s in m["sql"]:
                st.code(s, language="sql")


def page():
    sticky_header("Business &rsaquo; Ask DQ Agent", "Ask how data quality failures and error records impact the business")
    if not business_settings():
        empty_state("\U0001f916", "Business impact is not deployed", "Deploy V1.9.2 first (deploy.py --phase tables).")
        return
    ok, err = _agent_exists()
    if not ok:
        empty_state("\U0001f916", "The DQ business impact agent is not deployed",
                    "Run deploy.py --phase ai (semantic view, glossary search and agent). "
                    "In the Native App the agent is created by the consumer: see dq_native_app/README.md."
                    + (f" ({err})" if err else ""))
        return
    st.caption(f"Agent `{agent_fqn()}` \u00b7 also available in Snowflake Intelligence. "
               "Answers come from the business impact semantic view, the glossary and masked error records.")

    hist = st.session_state.setdefault("agent_chat", [])
    c1, c2 = st.columns([5, 1])
    if c2.button("Clear chat", use_container_width=True):
        st.session_state["agent_chat"] = []
        st.rerun()
    if not hist:
        cols = st.columns(len(SAMPLES))
        for i, q in enumerate(SAMPLES):
            if cols[i].button(q, key=f"agent_sample_{i}", use_container_width=True):
                st.session_state["agent_prompt"] = q
                st.rerun()

    for m in hist:
        with st.chat_message(m["role"]):
            _render(m) if m["role"] == "assistant" else st.markdown(m["text"])

    question = st.chat_input("Ask about business impact, KPIs, owners or error records")
    question = question or st.session_state.pop("agent_prompt", None)
    if question:
        with st.chat_message("user"):
            st.markdown(question)
        with st.chat_message("assistant"):
            with st.spinner("Thinking..."):
                ans = _ask(hist, question)
            _render(ans)
        hist.append({"role": "user", "text": question})
        hist.append({"role": "assistant", **ans})
