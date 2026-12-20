# Shared database connection and Snowflake helper functions for DQ Framework
# Co-authored with CoCo

import streamlit as st
import os
import json as json_lib

conn = st.connection("snowflake", ttl=os.getenv("SNOWFLAKE_CONNECTION_TTL", 3600))
session = conn.session()

# Label app-issued queries for cost attribution (V_DQ_COST_BY_COMPONENT, component = APP)
try:
    session.sql("""ALTER SESSION SET QUERY_TAG = '{"app":"DQ_FRAMEWORK","component":"APP"}'""").collect()
except Exception:
    pass

# Read framework location from config table (single source of truth)
# Falls back to defaults if config table is unreachable (e.g., first deploy)
_DEFAULT_DB = session.sql("SELECT CURRENT_DATABASE()").collect()[0][0]
_DEFAULT_SCHEMA = "METADATA"
try:
    _cfg = session.sql(
        f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME "
        f"FROM {_DEFAULT_DB}.{_DEFAULT_SCHEMA}.DQ_JOB_EXEC_CONFIG LIMIT 1"
    ).to_pandas()
    DQ_DB = str(_cfg["DQ_DB_NAME"][0])
    DQ_SCHEMA = str(_cfg["DQ_SCHEMA_NAME"][0])
except Exception:
    DQ_DB = _DEFAULT_DB
    DQ_SCHEMA = _DEFAULT_SCHEMA
FQN = f"{DQ_DB}.{DQ_SCHEMA}"


@st.cache_data(ttl=120)
def get_columns(db, sch, tbl):
    df = session.sql(f'SHOW COLUMNS IN "{db}"."{sch}"."{tbl}"').to_pandas()
    return df[df.columns[2]].tolist()


@st.cache_data(ttl=120)
def get_columns_with_types(db, sch, tbl):
    df = session.sql(f'SHOW COLUMNS IN "{db}"."{sch}"."{tbl}"').to_pandas()
    result = {}
    for _, row in df.iterrows():
        col = row[df.columns[2]]
        try:
            sf_type = json_lib.loads(row[df.columns[3]]).get("type", "TEXT").upper()
        except Exception:
            sf_type = "TEXT"
        result[col] = sf_type
    return result


def filter_cols_by_type(col_type_map, expected_datatype):
    if not expected_datatype or expected_datatype.strip().upper() in ("", "ALL"):
        return list(col_type_map.keys())
    allowed = [t.strip().upper() for t in expected_datatype.split(",")]
    mapping = {
        "NUMBER": ["FIXED", "REAL"], "FLOAT": ["FIXED", "REAL"],
        "TEXT": ["TEXT"], "VARCHAR": ["TEXT"],
        "TIMESTAMP_LTZ": ["TIMESTAMP_LTZ", "TIMESTAMP_NTZ", "TIMESTAMP_TZ"],
        "TIMESTAMP_NTZ": ["TIMESTAMP_LTZ", "TIMESTAMP_NTZ", "TIMESTAMP_TZ"],
        "DATE": ["DATE"],
    }
    sf_ok = set()
    for a in allowed:
        sf_ok.update(mapping.get(a, [a]))
    return [c for c, t in col_type_map.items() if t in sf_ok]


@st.cache_data(ttl=120)
def get_databases():
    df = session.sql("SHOW DATABASES").to_pandas()
    return sorted([n for n in df[df.columns[1]].tolist()
                   if n not in (DQ_DB, "SNOWFLAKE", "COST_MANAGEMENT") and not n.startswith("USER$")])


@st.cache_data(ttl=120)
def get_schemas(db):
    df = session.sql(f'SHOW SCHEMAS IN DATABASE "{db}"').to_pandas()
    return sorted([n for n in df[df.columns[1]].tolist() if n != "INFORMATION_SCHEMA"])


@st.cache_data(ttl=120)
def get_tables(db, schema):
    df = session.sql(f'SHOW TABLES IN "{db}"."{schema}"').to_pandas()
    return sorted(df[df.columns[1]].tolist())


# ── Error records (DQ_ERRORS.<DATASET>_DQ_FAILURE) ────────────────────────────
# Same name the engine, handlers and SP_CAPTURE_FAILED_ROWS write to; one table per dataset,
# rows tagged with DATASET_RUN_ID and RULE_CONFIG_ID.
ERROR_RECORD_LIMIT = 1000
_FAILURE_META = ("DATASET_RUN_ID", "DATASET_ID", "RULE_CONFIG_ID", "DQ_LOAD_TIMESTAMP")


def _qi(name):
    return '"' + str(name).replace('"', '""') + '"'


def failure_table(dataset_name):
    import re
    name = re.sub(r"[^a-zA-Z0-9]", "_", str(dataset_name or "DATASET")) + "_DQ_FAILURE"
    return f'{_qi(DQ_DB)}."DQ_ERRORS".{_qi(name)}'


@st.cache_data(ttl=30)
def captured_counts(dataset_name, run_id):
    """{rule_config_id: rows stored} for one run; {} when the failure table does not exist."""
    try:
        rows = session.sql(
            f"SELECT RULE_CONFIG_ID, COUNT(*) AS N FROM {failure_table(dataset_name)} "
            f"WHERE DATASET_RUN_ID = ? GROUP BY RULE_CONFIG_ID", params=[int(run_id)]).collect()
        return {int(r["RULE_CONFIG_ID"]): int(r["N"]) for r in rows}
    except Exception:
        return {}


@st.cache_data(ttl=30)
def load_error_records(dataset_name, run_id, rule_id, limit=ERROR_RECORD_LIMIT):
    """Stored failed rows of one rule in one run -> (DataFrame, error message or None).
    Rows written only as DQ_RECORD (fallback capture after a schema change) are expanded from the JSON."""
    import pandas as pd
    sql = (f"SELECT * FROM {failure_table(dataset_name)} WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ? "
           f"ORDER BY DQ_LOAD_TIMESTAMP LIMIT {int(limit)}")
    try:
        df = session.sql(sql, params=[int(run_id), int(rule_id)]).to_pandas()
    except Exception as e:
        return pd.DataFrame(), str(e).splitlines()[0][:300]
    return _clean_records(df, keep_rule=False), None


@st.cache_data(ttl=30)
def load_run_error_records(dataset_name, run_id, limit=ERROR_RECORD_LIMIT):
    """Stored failed rows of every rule in one run -> (DataFrame with RULE_CONFIG_ID first, error or None)."""
    import pandas as pd
    sql = (f"SELECT * FROM {failure_table(dataset_name)} WHERE DATASET_RUN_ID = ? "
           f"ORDER BY RULE_CONFIG_ID, DQ_LOAD_TIMESTAMP LIMIT {int(limit)}")
    try:
        df = session.sql(sql, params=[int(run_id)]).to_pandas()
    except Exception as e:
        return pd.DataFrame(), str(e).splitlines()[0][:300]
    return _clean_records(df, keep_rule=True), None


def _clean_records(df, keep_rule):
    """Hide audit columns; rows written only as DQ_RECORD (fallback capture after a schema change) are
    expanded from the JSON."""
    import pandas as pd
    if df.empty:
        return df
    src_cols = [c for c in df.columns if c not in _FAILURE_META and c != "DQ_RECORD"]
    if "DQ_RECORD" in df.columns:
        fallback = (df[src_cols].isna().all(axis=1) if src_cols else True) & df["DQ_RECORD"].notna()
        if fallback.any():
            parsed = pd.json_normalize([json_lib.loads(v) if isinstance(v, str) else (v or {})
                                        for v in df.loc[fallback, "DQ_RECORD"]])
            parsed.index = df.index[fallback]
            df = df.copy()
            for c in parsed.columns:
                if c not in df.columns:
                    df[c] = None
                df.loc[fallback, c] = parsed[c]
        df = df.drop(columns=["DQ_RECORD"])
    drop = [c for c in _FAILURE_META if c in df.columns and not (keep_rule and c == "RULE_CONFIG_ID")]
    df = df.drop(columns=drop)
    if keep_rule:
        df = df[["RULE_CONFIG_ID"] + [c for c in df.columns if c != "RULE_CONFIG_ID"]]
    return df


def error_records_sql(dataset_name, run_id, rule_id):
    return (f"SELECT * FROM {failure_table(dataset_name)}\n"
            f"WHERE DATASET_RUN_ID = {int(run_id)} AND RULE_CONFIG_ID = {int(rule_id)};")


# ── Business-aware DQ (V1.9.2) ──
@st.cache_data(ttl=60)
def business_settings():
    """DQ_BUSINESS_SETTINGS as {key: value}; {} before V1.9.2 is deployed."""
    try:
        rows = session.sql(f"SELECT SETTING_KEY, SETTING_VALUE FROM {FQN}.DQ_BUSINESS_SETTINGS").collect()
        return {r["SETTING_KEY"]: r["SETTING_VALUE"] for r in rows}
    except Exception:
        return {}


def agent_fqn():
    """Fully qualified name of the business impact agent (created in the framework schema by deploy.py --phase ai)."""
    name = business_settings().get("AGENT_NAME") or "DQ_BUSINESS_IMPACT_AGENT"
    return f"{_qi(DQ_DB)}.{_qi(DQ_SCHEMA)}.{_qi(name.upper())}"
