# Cost page (Native App only): credits and cost of profiling, AI recommendations and DQ runs.
# Mirrors dashboard/dq-cost.dash, which the Workspace app uses instead (Snowsight dashboards can't be packaged).
# Source lives in dq_native_app/streamlit_extra/; build.py copies it into the packaged app.

import datetime as dt

import altair as alt
import pandas as pd
import streamlit as st
from shared.charts import _alt_base
from shared.db import FQN, session
from shared.helpers import empty_state, sticky_header

COMPONENTS = [  # (component in V_DQ_COST_BY_COMPONENT, card label, help)
    ("PROFILER", "Profiler", "Warehouse credits used by SP_DATA_PROFILER runs."),
    ("AI_RECOMMEND", "AI recommend", "Warehouse credits for recommender dry runs plus AI_COMPLETE credits."),
    ("DQ_RUN", "DQ runs", "Warehouse credits used by EXECUTE_DQ_RULES_MASTER and its rule checks."),
    ("APP", "App queries", "Credits of queries tagged by this app. Date filter only."),
]
COLORS = {"PROFILER": "#F15A22", "AI_RECOMMEND": "#7C6DF0", "DQ_RUN": "#00E5A0", "APP": "#58A6FF"}
DEFAULT_RATE_USD = 3.00


@st.cache_data(ttl=600)
def load_scope() -> pd.DataFrame:
    return session.sql(
        f"SELECT DISTINCT PROJECT_NAME, DATASET_NAME FROM {FQN}.DQ_DATASET ORDER BY PROJECT_NAME, DATASET_NAME"
    ).to_pandas()


@st.cache_data(ttl=600)
def load_components(start: dt.date, end: dt.date) -> pd.DataFrame:
    # Small (days x datasets x components); scope filtering happens in Python so APP rows keep the date filter only
    return session.sql(
        f"""SELECT c.USAGE_DATE, c.COMPONENT, d.PROJECT_NAME, c.DATASET_NAME,
                   SUM(c.COMPUTE_CREDITS) AS COMPUTE_CREDITS, SUM(c.AI_CREDITS) AS AI_CREDITS
            FROM {FQN}.V_DQ_COST_BY_COMPONENT c
            LEFT JOIN {FQN}.DQ_DATASET d ON d.DATASET_ID = c.DATASET_ID
            WHERE c.USAGE_DATE BETWEEN ? AND ?
            GROUP BY ALL""",
        params=[start, end],
    ).to_pandas()


@st.cache_data(ttl=600)
def load_rules(start: dt.date, end: dt.date, project: str, dataset: str) -> pd.DataFrame:
    return session.sql(
        f"""SELECT c.DATASET_NAME, c.RULE_CONFIG_ID AS RULE_ID, c.EXPECTATION_NAME AS EXPECTATION,
                   COUNT(*) AS RUNS, SUM(c.COMPUTE_CREDITS) AS CREDITS, AVG(c.COMPUTE_CREDITS) AS AVG_PER_RUN
            FROM {FQN}.V_DQ_COST_BY_RULE c
            LEFT JOIN {FQN}.DQ_DATASET d ON d.DATASET_ID = c.DATASET_ID
            WHERE TO_DATE(c.START_TIME) BETWEEN ? AND ?
              AND (? = '' OR d.PROJECT_NAME = ?) AND (? = '' OR c.DATASET_NAME = ?)
            GROUP BY ALL
            ORDER BY CREDITS DESC NULLS LAST
            LIMIT 20""",
        params=[start, end, project, project, dataset, dataset],
    ).to_pandas()


@st.cache_data(ttl=600)
def load_ai(start: dt.date, end: dt.date, project: str, dataset: str) -> pd.DataFrame:
    return session.sql(
        f"""SELECT c.MODEL_NAME AS MODEL, c.DATASET_NAME, COUNT(*) AS CALLS,
                   SUM(c.INPUT_TOKENS) AS INPUT_TOKENS, SUM(c.OUTPUT_TOKENS) AS OUTPUT_TOKENS,
                   SUM(c.AI_CREDITS) AS AI_CREDITS
            FROM {FQN}.V_DQ_AI_USAGE c
            LEFT JOIN {FQN}.DQ_DATASET d ON d.DATASET_ID = c.DATASET_ID
            WHERE TO_DATE(c.START_TIME) BETWEEN ? AND ?
              AND (? = '' OR d.PROJECT_NAME = ?) AND (? = '' OR c.DATASET_NAME = ?)
            GROUP BY ALL
            ORDER BY AI_CREDITS DESC NULLS LAST""",
        params=[start, end, project, project, dataset, dataset],
    ).to_pandas()


@st.cache_data(ttl=600)
def load_pool(start: dt.date, end: dt.date) -> pd.DataFrame:
    return session.sql(
        f"""SELECT USAGE_DATE, SUM(CREDITS) AS CREDITS
            FROM {FQN}.V_DQ_APP_POOL_CREDITS
            WHERE USAGE_DATE BETWEEN ? AND ?
            GROUP BY USAGE_DATE ORDER BY USAGE_DATE""",
        params=[start, end],
    ).to_pandas()


@st.cache_data(ttl=3600)
def load_rate() -> float | None:
    """Latest compute rate (USD per credit) for this account, or None when ORGANIZATION_USAGE isn't readable."""
    try:
        rows = session.sql(
            """SELECT EFFECTIVE_RATE FROM SNOWFLAKE.ORGANIZATION_USAGE.RATE_SHEET_DAILY
               WHERE USAGE_TYPE = 'compute' AND ACCOUNT_LOCATOR = CURRENT_ACCOUNT()
               QUALIFY ROW_NUMBER() OVER (ORDER BY DATE DESC) = 1"""
        ).collect()
        return float(rows[0][0]) if rows else None
    except Exception:
        return None


def _daily_series(df: pd.DataFrame, days: pd.DatetimeIndex, value_col: str) -> list[float]:
    s = df.groupby("USAGE_DATE")[value_col].sum() if not df.empty else pd.Series(dtype=float)
    s.index = pd.to_datetime(s.index)
    return s.reindex(days, fill_value=0).astype(float).round(6).tolist()


def _metric(col, label: str, value: str, series: list[float], help_text: str) -> None:
    with col:
        try:
            st.metric(label, value, help=help_text, chart_data=series, chart_type="area", border=True)
        except TypeError:  # Streamlit without metric sparklines
            st.metric(label, value, help=help_text, border=True)


def _missing_views_notice(err: Exception) -> None:
    empty_state("\U0001f512", "Cost data isn't enabled yet",
                "The cost views read SNOWFLAKE.ACCOUNT_USAGE, which needs the USAGE_VIEWER role.")
    app = session.sql("SELECT CURRENT_DATABASE()").collect()[0][0]
    st.code(f"GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO APPLICATION {app};\n"
            f"CALL {app}.METADATA.SP_ENABLE_COST_VIEWS();", language="sql")
    st.caption(f"Details: {str(err)[:300]}")


def page():
    sticky_header("Observability &rsaquo; Cost", "Credits and cost of profiling, AI recommendations and DQ runs")

    # ── Filters (same as the dashboard: Project → Dataset, Date, Currency) ──
    scope = load_scope()
    today = dt.date.today()
    f1, f2, f3, f4 = st.columns([2, 2, 2, 2])
    with f1:
        projects = ["All projects"] + sorted(scope["PROJECT_NAME"].dropna().unique().tolist())
        project_sel = st.selectbox("Project", projects, key="cost_project")
    with f2:
        ds_pool = scope if project_sel == "All projects" else scope[scope["PROJECT_NAME"] == project_sel]
        datasets = ["All datasets"] + sorted(ds_pool["DATASET_NAME"].dropna().unique().tolist())
        dataset_sel = st.selectbox("Dataset", datasets, key="cost_dataset")
    with f3:
        rng = st.date_input("Date", (today - dt.timedelta(days=30), today), max_value=today, key="cost_dates")
    with f4:
        currency = st.segmented_control("Currency", ["USD", "INR"], default="USD", key="cost_currency") or "USD"
    # date_input returns a 1-tuple while the user is still picking the end date
    if isinstance(rng, tuple) and len(rng) == 2:
        start, end = rng
    else:
        start = end = rng[0] if isinstance(rng, tuple) and rng else today
    project = "" if project_sel == "All projects" else project_sel
    dataset = "" if dataset_sel == "All datasets" else dataset_sel
    scoped = bool(project or dataset)

    rate = load_rate()
    r1, r2, _ = st.columns([2, 2, 4])
    with r1:
        if rate is None:
            rate = st.number_input("USD per credit", min_value=0.0, value=DEFAULT_RATE_USD, step=0.05, format="%.2f",
                                   key="cost_rate", help="This account's compute rate isn't readable here; enter it.")
    with r2:
        fx = st.slider("INR per USD", 70.0, 100.0, 85.0, 0.01, key="cost_fx") if currency == "INR" else 1.0
    to_money = rate * fx

    # ── Data ──
    with st.spinner("Loading cost data..."):
        try:
            comp = load_components(start, end)
        except Exception as e:
            if "does not exist or not authorized" in str(e):
                _missing_views_notice(e)
                return
            raise
        rules = load_rules(start, end, project, dataset)
        ai = load_ai(start, end, project, dataset)
        try:
            pool = load_pool(start, end)
        except Exception:
            pool = pd.DataFrame(columns=["USAGE_DATE", "CREDITS"])

    comp["CREDITS"] = comp["COMPUTE_CREDITS"].fillna(0) + comp["AI_CREDITS"].fillna(0)
    in_scope = comp["COMPONENT"] != "APP"
    if project:
        in_scope &= comp["PROJECT_NAME"] == project
    if dataset:
        in_scope &= comp["DATASET_NAME"] == dataset
    comp_scoped = comp[in_scope | ((comp["COMPONENT"] == "APP") & (not scoped))]
    days = pd.date_range(start, end, freq="D")

    # ── Scorecards: credits, then cost ──
    app_rows = comp[comp["COMPONENT"] == "APP"]
    cards = [(c, label, h, app_rows if c == "APP" else comp_scoped[comp_scoped["COMPONENT"] == c])
             for c, label, h in COMPONENTS]
    credit_cols, cost_cols = st.columns(5), st.columns(5)
    for i, (c, label, h, df) in enumerate(cards):
        series = _daily_series(df, days, "COMPUTE_CREDITS" if c == "APP" else "CREDITS")
        total = sum(series)
        _metric(credit_cols[i], label, f"{total:,.4f} cr", series, h)
        _metric(cost_cols[i], f"{label} cost", f"{currency} {total * to_money:,.2f}",
                [v * to_money for v in series], h)
    pool_series = _daily_series(pool, days, "CREDITS")
    pool_help = "Credits of the app's compute pool. Date filter only."
    _metric(credit_cols[4], "App compute pool", f"{sum(pool_series):,.4f} cr", pool_series, pool_help)
    _metric(cost_cols[4], "App compute pool cost", f"{currency} {sum(pool_series) * to_money:,.2f}",
            [v * to_money for v in pool_series], pool_help)
    st.caption(f"Cost = credits × {rate:,.2f} USD/credit"
               + (" (from RATE_SHEET_DAILY)" if load_rate() is not None else " (entered)")
               + (f" × {fx:,.2f} INR/USD" if currency == "INR" else ""))

    # ── Daily credits by component + notes ──
    left, right = st.columns([2, 1])
    with left:
        st.markdown("**Daily credits by component**")
        daily = comp_scoped.groupby(["USAGE_DATE", "COMPONENT"], as_index=False)["CREDITS"].sum()
        if daily.empty:
            st.info("No DQ activity with attributed credits in this range.")
        else:
            chart = (alt.Chart(daily).mark_bar()
                     .encode(x=alt.X("USAGE_DATE:T", title=None),
                             y=alt.Y("sum(CREDITS):Q", title="Credits", stack="zero"),
                             color=alt.Color("COMPONENT:N", title=None, legend=alt.Legend(orient="top"),
                                             scale=alt.Scale(domain=list(COLORS), range=list(COLORS.values()))),
                             tooltip=["USAGE_DATE:T", "COMPONENT:N", alt.Tooltip("CREDITS:Q", format=",.4f")])
                     .properties(height=280))
            st.altair_chart(_alt_base(chart), use_container_width=True)
    with right:
        with st.expander("About this data", expanded=True):
            st.markdown(
                "**Data delay:** compute credits can take up to 8 hours to appear, AI credits a few minutes.\n\n"
                "**Not attributed:** warehouse idle time and cloud-services credits. App queries and the compute "
                "pool have no project or dataset, so they follow the date filter only.\n\n"
                "**Cost:** credits × the compute rate shown above (USD). INR multiplies by the *INR per USD* control.")

    # ── Top datasets ──
    st.markdown("**Top datasets by credits**")
    ds_df = comp_scoped[comp_scoped["DATASET_NAME"].notna()]
    if ds_df.empty:
        st.info("No dataset-level credits in this range.")
    else:
        top = (ds_df.pivot_table(index=["PROJECT_NAME", "DATASET_NAME"], columns="COMPONENT", values="CREDITS",
                                 aggfunc="sum", fill_value=0)
               .reindex(columns=["PROFILER", "AI_RECOMMEND", "DQ_RUN"], fill_value=0).reset_index())
        top["TOTAL"] = top[["PROFILER", "AI_RECOMMEND", "DQ_RUN"]].sum(axis=1)
        top["COST"] = top["TOTAL"] * to_money
        num = st.column_config.NumberColumn(format="%.4f")
        st.dataframe(top.sort_values("TOTAL", ascending=False), hide_index=True, use_container_width=True,
                     column_config={"PROFILER": num, "AI_RECOMMEND": num, "DQ_RUN": num, "TOTAL": num,
                                    "COST": st.column_config.NumberColumn(f"COST ({currency})", format="%.2f")})

    # ── Most expensive rules / AI usage by model ──
    t1, t2 = st.columns(2)
    with t1:
        st.markdown("**Most expensive rules**")
        if rules.empty:
            st.info("No rule-level credits yet (compute credits can lag up to 8 hours).")
        else:
            st.dataframe(rules, hide_index=True, use_container_width=True,
                         column_config={"CREDITS": st.column_config.NumberColumn(format="%.6f"),
                                        "AVG_PER_RUN": st.column_config.NumberColumn(format="%.6f")})
    with t2:
        st.markdown("**AI usage by model**")
        if ai.empty:
            st.info("No AI_COMPLETE calls in this range.")
        else:
            st.dataframe(ai, hide_index=True, use_container_width=True,
                         column_config={"AI_CREDITS": st.column_config.NumberColumn(format="%.6f")})

    # ── Compute pool trend ──
    st.markdown("**App compute pool credits**")
    if pool.empty:
        st.info("No compute-pool credits in this range.")
    else:
        line = (alt.Chart(pool).mark_line(point=True, color="#F15A22")
                .encode(x=alt.X("USAGE_DATE:T", title=None), y=alt.Y("CREDITS:Q", title="Credits"),
                        tooltip=["USAGE_DATE:T", alt.Tooltip("CREDITS:Q", format=",.4f")])
                .properties(height=220))
        st.altair_chart(_alt_base(line), use_container_width=True)
