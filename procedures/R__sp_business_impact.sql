-- Business-aware DQ (V1.9.2)
--   SP_SCORE_BUSINESS_IMPACT(run_id [, with_narrative])  values every failed rule of a dataset run in business terms:
--       impact amount (rule impact model), impacted entities, Business Impact Score 0-100 and tier P1-P4, owner,
--       consequence text -> DQ_BUSINESS_IMPACT_RESULTS (re-scoring a run replaces its rows). Optional AI narrative.
--       Called best-effort at the end of EXECUTE_DQ_RULES_MASTER; a scoring problem never fails the DQ run.
--   SP_SUGGEST_BUSINESS_CONTEXT(dataset_id [, model])     AI_COMPLETE suggestions (business terms, CDE / PII / value
--       columns, rule impact type and consequence) from metadata only (no data values) -> DQ_BUSINESS_CONTEXT_SUGGESTIONS
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE PROCEDURE SP_SCORE_BUSINESS_IMPACT("P_DATASET_RUN_ID" NUMBER(38, 0), "P_WITH_NARRATIVE" BOOLEAN DEFAULT NULL)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json
import re

SEVERITY_W = {"CRITICAL": 1.0, "HIGH": 0.75, "MEDIUM": 0.5, "LOW": 0.25}
DEFAULT_WEIGHTS = {"severity": 0.35, "criticality": 0.30, "breadth": 0.25, "cde": 0.10}
DEFAULT_TIERS = {"P1": 75, "P2": 50, "P3": 25}


def q_ident(name):
    if name is None:
        return "NULL"
    name = str(name).strip('"')
    return '"' + name.replace('"', '""') + '"'


def col_ident(name):
    """Unquoted names resolve upper-cased in Snowflake; a name typed with quotes keeps its case."""
    name = str(name).strip()
    if name.startswith('"') and name.endswith('"'):
        return q_ident(name[1:-1]), name[1:-1]
    return q_ident(name.upper()), name.upper()


def _f(v, default=None):
    try:
        return float(v) if v is not None and str(v).strip() != "" else default
    except (TypeError, ValueError):
        return default


def impact_score(severity, criticality, unexpected_pct, is_cde, is_regulatory, settings):
    """Business Impact Score 0..100 and the factors behind it."""
    w = dict(DEFAULT_WEIGHTS)
    try:
        w.update(json.loads(settings.get("SCORE_WEIGHTS") or "{}"))
    except (TypeError, ValueError):
        pass
    full_pct = _f(settings.get("BREADTH_FULL_PCT"), 10.0) or 10.0
    sev = SEVERITY_W.get(str(severity or "").upper(), 0.5)
    crit = min(max(_f(criticality, 3.0), 1.0), 5.0) / 5.0
    breadth = min(max(_f(unexpected_pct, 0.0), 0.0) / full_pct, 1.0)
    cde = 1.0 if is_cde else 0.0
    raw = 100.0 * (w["severity"] * sev + w["criticality"] * crit + w["breadth"] * breadth + w["cde"] * cde)
    mult = (_f(settings.get("REGULATORY_MULTIPLIER"), 1.2) or 1.0) if is_regulatory else 1.0
    score = round(min(raw * mult, 100.0), 1)
    factors = {"severity": sev, "criticality": round(crit, 2), "breadth": round(breadth, 3), "cde": cde,
               "regulatory_multiplier": mult, "weights": w}
    return score, factors


def impact_tier(score, amount, settings):
    t = dict(DEFAULT_TIERS)
    try:
        t.update(json.loads(settings.get("TIER_THRESHOLDS") or "{}"))
    except (TypeError, ValueError):
        pass
    p1_amount = _f(settings.get("P1_AMOUNT"))
    if amount is not None and p1_amount is not None and amount >= p1_amount:
        return "P1"
    for tier in ("P1", "P2", "P3"):
        if score >= float(t[tier]):
            return tier
    return "P4"


def extrapolate(amount, failed, captured):
    """Captured rows can be capped by failed_row_count: scale the captured sum to all failed rows."""
    if amount is None:
        return None, None
    if captured and failed and failed > captured:
        return amount * failed / captured, "EXTRAPOLATED"
    return amount, "CAPTURED_ROWS"


def main(session, P_DATASET_RUN_ID, P_WITH_NARRATIVE=None):
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        FRAMEWORK_DB = q_ident(cfg["DQ_DB_NAME"])
        FRAMEWORK_SCHEMA = q_ident(cfg["DQ_SCHEMA_NAME"])
    except Exception:
        FRAMEWORK_DB = q_ident("DQ_FRAMEWORK")
        FRAMEWORK_SCHEMA = q_ident("METADATA")
    fw = f"{FRAMEWORK_DB}.{FRAMEWORK_SCHEMA}"
    run_id = int(P_DATASET_RUN_ID)

    settings = {r["SETTING_KEY"]: r["SETTING_VALUE"]
                for r in session.sql(f"SELECT SETTING_KEY, SETTING_VALUE FROM {fw}.DQ_BUSINESS_SETTINGS").collect()}
    default_ccy = settings.get("CURRENCY") or "USD"

    head = session.sql(f"""
        SELECT r.DATASET_ID, MAX(r.RUN_TIMESTAMP) AS RUN_TS, MAX(d.DATASET_NAME) AS DATASET_NAME
        FROM {fw}.DQ_RULE_RESULTS r LEFT JOIN {fw}.DQ_DATASET d ON d.DATASET_ID = r.DATASET_ID
        WHERE r.DATASET_RUN_ID = ? GROUP BY r.DATASET_ID""", params=[run_id]).collect()
    if not head:
        return {"run_id": run_id, "status": "NO_RESULTS", "scored": 0}
    ds_id, run_ts, ds_name = int(head[0]["DATASET_ID"]), head[0]["RUN_TS"], head[0]["DATASET_NAME"]
    fail_tbl = f'{FRAMEWORK_DB}."DQ_ERRORS".' + q_ident(re.sub(r"[^a-zA-Z0-9]", "_", str(ds_name or "DATASET")) + "_DQ_FAILURE")

    mp = session.sql(f"""
        SELECT m.PROCESS_ID, m.KPI_ID, bp.DOMAIN_ID, bp.CRITICALITY,
               COALESCE(bp.OWNER_NAME, bd.OWNER_NAME) AS OWNER_NAME, COALESCE(bp.OWNER_EMAIL, bd.OWNER_EMAIL) AS OWNER_EMAIL
        FROM {fw}.DQ_DATASET_BUSINESS_MAP m
        LEFT JOIN {fw}.DQ_BUSINESS_PROCESS bp ON bp.PROCESS_ID = m.PROCESS_ID
        LEFT JOIN {fw}.DQ_BUSINESS_DOMAIN bd ON bd.DOMAIN_ID = bp.DOMAIN_ID
        WHERE m.DATASET_ID = ? ORDER BY COALESCE(m.IS_PRIMARY, TRUE) DESC, m.PROCESS_ID LIMIT 1""", params=[ds_id]).collect()
    mp = mp[0].as_dict() if mp else {}

    value_cols = [r["COLUMN_NAME"] for r in session.sql(
        f"SELECT COLUMN_NAME FROM {fw}.DQ_COLUMN_BUSINESS_MAP WHERE DATASET_ID = ? AND IS_VALUE_COLUMN ORDER BY COLUMN_NAME",
        params=[ds_id]).collect()]

    rules = session.sql(f"""
        SELECT r.RULE_CONFIG_ID, r.UNEXPECTED_COUNT, r.UNEXPECTED_PERCENT, r.ELEMENT_COUNT,
               rc.SEVERITY, rc.COLUMN_NAME, rc.EXPECTATION_NAME,
               bi.RULE_CONFIG_ID AS HAS_MODEL, bi.IMPACT_TYPE, bi.IMPACT_MODEL, bi.COST_PER_RECORD, bi.VALUE_COLUMN,
               bi.FIXED_COST_PER_FAILURE, bi.CUSTOM_IMPACT_SQL, bi.CURRENCY, bi.CONSEQUENCE_TEXT, bi.RECOMMENDED_ACTION,
               COALESCE(bi.KPI_ID, ?) AS KPI_ID, COALESCE(k.IS_REGULATORY, FALSE) AS IS_REGULATORY,
               COALESCE(cm.IS_CDE, FALSE) AS IS_CDE
        FROM {fw}.DQ_RULE_RESULTS r
        LEFT JOIN {fw}.DQ_RULE_CONFIG rc ON rc.RULE_CONFIG_ID = r.RULE_CONFIG_ID
        LEFT JOIN {fw}.DQ_RULE_BUSINESS_IMPACT bi ON bi.RULE_CONFIG_ID = r.RULE_CONFIG_ID
        LEFT JOIN {fw}.DQ_BUSINESS_KPI k ON k.KPI_ID = COALESCE(bi.KPI_ID, ?)
        LEFT JOIN {fw}.DQ_COLUMN_BUSINESS_MAP cm
               ON cm.DATASET_ID = r.DATASET_ID AND UPPER(cm.COLUMN_NAME) = UPPER(rc.COLUMN_NAME)
        WHERE r.DATASET_RUN_ID = ? AND r.IS_SUCCESS = FALSE
          AND r.SKIP_REASON IS NULL AND NOT COALESCE(r.NO_NEW_ROWS, FALSE)
        ORDER BY r.RULE_CONFIG_ID""", params=[mp.get("KPI_ID"), mp.get("KPI_ID"), run_id]).collect()

    try:
        captured = {int(r["RULE_CONFIG_ID"]): int(r["N"]) for r in session.sql(
            f"SELECT RULE_CONFIG_ID, COUNT(*) AS N FROM {fail_tbl} WHERE DATASET_RUN_ID = ? GROUP BY RULE_CONFIG_ID",
            params=[run_id]).collect()}
    except Exception:
        captured = {}
    try:
        keys = {int(r["RULE_CONFIG_ID"]): int(r["N"]) for r in session.sql(
            f"SELECT RULE_CONFIG_ID, COUNT(DISTINCT FAILED_KEY) AS N FROM {fw}.DQ_FAILED_ROW_KEYS "
            f"WHERE DATASET_RUN_ID = ? GROUP BY RULE_CONFIG_ID", params=[run_id]).collect()}
    except Exception:
        keys = {}

    def sum_of_column(rule_id, col):
        ident, key = col_ident(col)
        base = f"FROM {fail_tbl} WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ?"
        attempts = [
            # Rows stored only as DQ_RECORD (fallback capture after a schema change) carry the value in the JSON
            (f"SELECT SUM(COALESCE(TRY_TO_DOUBLE(TO_VARCHAR({ident})), TRY_TO_DOUBLE(GET(DQ_RECORD, ?)::STRING))) AS S {base}",
             [key, run_id, rule_id]),
            (f"SELECT SUM(TRY_TO_DOUBLE(TO_VARCHAR({ident}))) AS S {base}", [run_id, rule_id]),
        ]
        last = None
        for sql, params in attempts:
            try:
                v = session.sql(sql, params=params).collect()[0]["S"]
                return (float(v) if v is not None else 0.0), None
            except Exception as e:
                last = str(e).splitlines()[0][:200]
        return None, last

    def custom_sql(rule_id, sql_text):
        txt = (sql_text or "").strip().rstrip(";")
        if not re.match(r"(?is)^(SELECT|WITH)\b", txt):
            return None, "CUSTOM_IMPACT_SQL must be a SELECT"
        failed_rows = f"(SELECT * FROM {fail_tbl} WHERE DATASET_RUN_ID = {run_id} AND RULE_CONFIG_ID = {int(rule_id)})"
        try:
            row = session.sql(txt.replace("{FAILED_ROWS}", failed_rows)).collect()
            return (float(row[0][0]) if row and row[0][0] is not None else 0.0), None
        except Exception as e:
            return None, str(e).splitlines()[0][:200]

    out = []
    for r in rules:
        rid = int(r["RULE_CONFIG_ID"])
        failed = int(r["UNEXPECTED_COUNT"] or 0)
        cap = captured.get(rid, 0)
        model = (r["IMPACT_MODEL"] or "NONE").upper() if r["HAS_MODEL"] is not None else None
        amount, basis, msg = None, None, None
        status = "SCORED"
        if not mp:
            status, msg = "UNMAPPED", "Dataset is not mapped to a business process; default criticality used"
        if model is None:
            status = "NO_MODEL" if status == "SCORED" else status
            msg = (msg + "; " if msg else "") + "No impact model configured for this rule"
        elif model == "FIXED_PER_RECORD":
            cpr = _f(r["COST_PER_RECORD"])
            if cpr is not None:
                amount, basis = failed * cpr, "PER_RECORD"
        elif model == "FIXED_PER_FAILURE":
            fx = _f(r["FIXED_COST_PER_FAILURE"])
            if fx is not None:
                amount, basis = fx, "PER_FAILURE"
        elif model == "SUM_OF_COLUMN":
            col = r["VALUE_COLUMN"] or (value_cols[0] if value_cols else None)
            if not col:
                status, msg = "AMOUNT_FAILED", "SUM_OF_COLUMN needs VALUE_COLUMN or a column flagged IS_VALUE_COLUMN"
            elif cap == 0:
                fx = _f(r["FIXED_COST_PER_FAILURE"])
                if fx is not None:
                    amount, basis = fx, "PER_FAILURE"
                else:
                    status = "AMOUNT_FAILED"
                    msg = "No captured rows to sum (aggregate or schema check, ERROR_FLAG off, or removed by retention)"
            else:
                s, err = sum_of_column(rid, col)
                if err:
                    status, msg = "AMOUNT_FAILED", f"Sum of {col} failed: {err}"
                else:
                    amount, basis = extrapolate(s, failed, cap)
        elif model == "CUSTOM_SQL":
            v, err = custom_sql(rid, r["CUSTOM_IMPACT_SQL"])
            if err:
                status, msg = "AMOUNT_FAILED", err
            else:
                amount, basis = v, "CUSTOM_SQL"

        score, factors = impact_score(r["SEVERITY"], mp.get("CRITICALITY"), r["UNEXPECTED_PERCENT"],
                                      bool(r["IS_CDE"]), bool(r["IS_REGULATORY"]), settings)
        out.append([
            run_id, ds_id, rid, str(run_ts) if run_ts is not None else None,
            mp.get("DOMAIN_ID"), mp.get("PROCESS_ID"), r["KPI_ID"],
            r["IMPACT_TYPE"] if model else None, model or "NONE", failed, cap, keys.get(rid) or cap,
            round(amount, 2) if amount is not None else None, (r["CURRENCY"] or default_ccy) if amount is not None else None,
            basis, score, impact_tier(score, amount, settings), json.dumps(factors),
            r["CONSEQUENCE_TEXT"], r["RECOMMENDED_ACTION"], mp.get("OWNER_NAME"), mp.get("OWNER_EMAIL"),
            status, msg,
        ])

    session.sql(f"DELETE FROM {fw}.DQ_BUSINESS_IMPACT_RESULTS WHERE DATASET_RUN_ID = ?", params=[run_id]).collect()
    if out:
        n = len(out[0])
        values = ", ".join("(" + ", ".join(["?"] * n) + ")" for _ in out)
        session.sql(f"""
            INSERT INTO {fw}.DQ_BUSINESS_IMPACT_RESULTS
              (DATASET_RUN_ID, DATASET_ID, RULE_CONFIG_ID, RUN_TIMESTAMP, DOMAIN_ID, PROCESS_ID, KPI_ID, IMPACT_TYPE,
               IMPACT_MODEL, FAILED_RECORDS, CAPTURED_RECORDS, IMPACTED_ENTITIES, IMPACT_AMOUNT, CURRENCY, AMOUNT_BASIS,
               IMPACT_SCORE, IMPACT_TIER, SCORE_FACTORS, CONSEQUENCE_TEXT, RECOMMENDED_ACTION, OWNER_NAME, OWNER_EMAIL,
               STATUS, STATUS_MESSAGE)
            SELECT column1, column2, column3, TRY_TO_TIMESTAMP_NTZ(column4), column5, column6, column7, column8,
                   column9, column10, column11, column12, column13, column14, column15,
                   column16, column17, PARSE_JSON(column18), column19, column20, column21, column22, column23, column24
            FROM VALUES {values}""", params=[v for row in out for v in row]).collect()

    summary = {
        "run_id": run_id, "dataset_id": ds_id, "dataset_name": ds_name, "scored": len(out),
        "amount_at_risk": round(sum(row[12] or 0 for row in out), 2), "currency": default_ccy,
        "tiers": {t: sum(1 for row in out if row[16] == t) for t in ("P1", "P2", "P3", "P4")},
        "max_score": max((row[15] for row in out), default=0),
        "unmapped": not mp,
    }

    want_narrative = P_WITH_NARRATIVE if P_WITH_NARRATIVE is not None else \
        str(settings.get("NARRATIVE_ON_RUN") or "").upper() == "TRUE"
    if want_narrative and out:
        summary["narrative"] = _narrative(session, fw, run_id, ds_name, summary, settings)
    return summary


def _narrative(session, fw, run_id, ds_name, summary, settings):
    """Plain-language summary of the scored run (AI_COMPLETE). Best-effort: returns a note on failure."""
    model = settings.get("AI_MODEL") or "claude-sonnet-4-5"
    try:
        rows = session.sql(f"""
            SELECT RULE_CONFIG_ID, EXPECTATION_NAME, COLUMN_NAME, BUSINESS_TERM, PROCESS_NAME, KPI_NAME, IMPACT_TYPE,
                   FAILED_RECORDS, IMPACTED_ENTITIES, IMPACT_AMOUNT, CURRENCY, IMPACT_SCORE, IMPACT_TIER,
                   CONSEQUENCE_TEXT, RECOMMENDED_ACTION, OWNER_NAME
            FROM {fw}.VW_DQ_BUSINESS_IMPACT WHERE DATASET_RUN_ID = ? ORDER BY IMPACT_SCORE DESC LIMIT 15""",
            params=[run_id]).to_pandas().to_dict(orient="records")
        prompt = (
            "You write short business briefings about data quality for business owners, not engineers. "
            f"Dataset {ds_name}, run {run_id}. Totals: {json.dumps(summary, default=str)}. "
            f"Failed rules with business context: {json.dumps(rows, default=str)}. "
            "Write at most 150 words: what is at risk in business terms (process, KPI, amount and currency), "
            "who should act and what to do first. Cite rule ids in brackets like [rule 123]. "
            "Do not invent amounts; if an amount is missing say that no impact model is configured."
        )
        text = session.sql("SELECT AI_COMPLETE(model => ?, prompt => ?, model_parameters => {'temperature': 0.2}) AS R",
                           params=[model, prompt]).collect()[0]["R"]
        text = json.loads(text) if isinstance(text, str) and text.startswith('"') else text
        session.sql(f"DELETE FROM {fw}.DQ_BUSINESS_RUN_NARRATIVE WHERE DATASET_RUN_ID = ?", params=[run_id]).collect()
        session.sql(f"INSERT INTO {fw}.DQ_BUSINESS_RUN_NARRATIVE (DATASET_RUN_ID, NARRATIVE, MODEL_NAME) VALUES (?, ?, ?)",
                    params=[run_id, text, model]).collect()
        return text
    except Exception as e:
        return f"Narrative skipped: {str(e).splitlines()[0][:200]}"
$$;

CREATE OR REPLACE PROCEDURE SP_SUGGEST_BUSINESS_CONTEXT("P_DATASET_ID" NUMBER(38, 0), "P_MODEL" VARCHAR DEFAULT NULL)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json

IMPACT_TYPES = ["REVENUE", "COST", "COMPLIANCE", "CUSTOMER_EXPERIENCE", "OPERATIONAL"]
IMPACT_MODELS = ["FIXED_PER_RECORD", "SUM_OF_COLUMN", "FIXED_PER_FAILURE", "NONE"]


def q_ident(name):
    if name is None:
        return "NULL"
    name = str(name).strip('"')
    return '"' + name.replace('"', '""') + '"'


def main(session, P_DATASET_ID, P_MODEL=None):
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        FRAMEWORK_DB = q_ident(cfg["DQ_DB_NAME"])
        FRAMEWORK_SCHEMA = q_ident(cfg["DQ_SCHEMA_NAME"])
    except Exception:
        FRAMEWORK_DB = q_ident("DQ_FRAMEWORK")
        FRAMEWORK_SCHEMA = q_ident("METADATA")
    fw = f"{FRAMEWORK_DB}.{FRAMEWORK_SCHEMA}"
    ds_id = int(P_DATASET_ID)

    settings = {r["SETTING_KEY"]: r["SETTING_VALUE"]
                for r in session.sql(f"SELECT SETTING_KEY, SETTING_VALUE FROM {fw}.DQ_BUSINESS_SETTINGS").collect()}
    model = P_MODEL or settings.get("AI_MODEL") or "claude-sonnet-4-5"

    ds = session.sql(f"""SELECT DATASET_NAME, DATASET_DESCRIPTION, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, LAYER,
                                PRIMARY_KEY_COLUMNS FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?""", params=[ds_id]).collect()
    if not ds:
        return {"dataset_id": ds_id, "status": "NOT_FOUND"}
    ds = ds[0].as_dict()

    # Metadata only: names, types, profile groups and flags. No data values are sent to the model.
    cols = session.sql(f"""
        SELECT COLUMN_NAME, DATA_TYPE, COLUMN_GROUP, IS_PII, COLUMN_COMMENT
        FROM {fw}.PROFILER_ATTRIBUTE_STATS
        WHERE DATASET_ID = ? QUALIFY RUN_ID = MAX(RUN_ID) OVER () ORDER BY COLUMN_ID""", params=[ds_id]).to_pandas()
    if cols.empty and ds.get("TABLE_NAME"):
        try:
            d = session.sql(f"DESCRIBE TABLE {q_ident(ds['DATABASE_NAME'])}.{q_ident(ds['SCHEMA_NAME'])}."
                            f"{q_ident(ds['TABLE_NAME'])}").collect()
            cols = [{"COLUMN_NAME": r["name"], "DATA_TYPE": r["type"], "COLUMN_COMMENT": r["comment"]} for r in d]
        except Exception:
            cols = []
    else:
        cols = cols.to_dict(orient="records")

    rules = session.sql(f"""SELECT RULE_CONFIG_ID, EXPECTATION_NAME, COLUMN_NAME, DIMENSION, SEVERITY
                            FROM {fw}.DQ_RULE_CONFIG WHERE DATASET_ID = ? AND COALESCE(IS_ACTIVE, TRUE)
                            ORDER BY RULE_CONFIG_ID""", params=[ds_id]).to_pandas().to_dict(orient="records")
    processes = [r["PROCESS_NAME"] for r in session.sql(
        f"SELECT PROCESS_NAME FROM {fw}.DQ_BUSINESS_PROCESS ORDER BY PROCESS_NAME").collect()]

    schema = {"type": "json", "schema": {"type": "object", "properties": {
        "dataset": {"type": "object", "properties": {
            "business_entity": {"type": "string"}, "process_name": {"type": "string"},
            "rationale": {"type": "string"}}, "required": ["business_entity", "process_name", "rationale"]},
        "columns": {"type": "array", "items": {"type": "object", "properties": {
            "column": {"type": "string"}, "business_term": {"type": "string"}, "definition": {"type": "string"},
            "is_cde": {"type": "boolean"}, "is_pii": {"type": "boolean"}, "is_value_column": {"type": "boolean"}},
            "required": ["column", "business_term", "definition", "is_cde", "is_pii", "is_value_column"]}},
        "rules": {"type": "array", "items": {"type": "object", "properties": {
            "rule_config_id": {"type": "integer"}, "impact_type": {"type": "string", "enum": IMPACT_TYPES},
            "impact_model": {"type": "string", "enum": IMPACT_MODELS}, "consequence_text": {"type": "string"},
            "recommended_action": {"type": "string"}},
            "required": ["rule_config_id", "impact_type", "impact_model", "consequence_text", "recommended_action"]}}},
        "required": ["dataset", "columns", "rules"]}}
    prompt = (
        "You map technical data to business meaning for a data quality tool. "
        f"Dataset: {json.dumps(ds, default=str)}. Columns: {json.dumps(cols, default=str)}. "
        f"DQ rules on the dataset: {json.dumps(rules, default=str)}. "
        f"Known business processes (prefer one of these, or propose a new name): {json.dumps(processes)}. "
        "For each column give a short business term and a one-sentence definition; flag critical data elements "
        "(keys, amounts, dates and identifiers that downstream processes depend on), personal data, and monetary "
        "amount columns. For each rule say which kind of business impact a failure causes, which impact model fits "
        "(SUM_OF_COLUMN only when a monetary column exists on the same row), a one-sentence consequence in business "
        "language, and the first action an owner should take. Use only the given column names and rule ids."
    )
    try:
        job = session.sql("SELECT AI_COMPLETE(model => ?, prompt => ?, model_parameters => {'temperature': 0, 'max_tokens': 8192}, "
                          "response_format => PARSE_JSON(?)) AS R", params=[model, prompt, json.dumps(schema)]).collect_nowait()
        raw = job.result()[0]["R"]
        out = json.loads(raw) if isinstance(raw, str) else raw
    except Exception as e:
        return {"dataset_id": ds_id, "status": "AI_FAILED", "note": str(e).splitlines()[0][:300]}

    known_cols = {str(c.get("COLUMN_NAME")).upper() for c in cols}
    known_rules = {int(r["RULE_CONFIG_ID"]) for r in rules}
    rows = [[ds_id, "DATASET", str(ds_id), json.dumps(out.get("dataset") or {}), model]]
    rows += [[ds_id, "COLUMN", c["column"].upper(), json.dumps(c), model]
             for c in out.get("columns") or [] if str(c.get("column", "")).upper() in known_cols]
    rows += [[ds_id, "RULE", str(int(r["rule_config_id"])), json.dumps(r), model]
             for r in out.get("rules") or [] if int(r.get("rule_config_id", -1)) in known_rules]

    session.sql(f"DELETE FROM {fw}.DQ_BUSINESS_CONTEXT_SUGGESTIONS WHERE DATASET_ID = ? AND STATUS = 'PENDING'",
                params=[ds_id]).collect()
    values = ", ".join("(?, ?, ?, ?, ?)" for _ in rows)
    session.sql(f"""INSERT INTO {fw}.DQ_BUSINESS_CONTEXT_SUGGESTIONS (DATASET_ID, TARGET_TYPE, TARGET_KEY, SUGGESTION, MODEL_NAME)
                    SELECT column1, column2, column3, PARSE_JSON(column4), column5 FROM VALUES {values}""",
                params=[v for row in rows for v in row]).collect()
    return {"dataset_id": ds_id, "status": "OK", "model": model,
            "columns": len(rows) - 1 - sum(1 for r in rows if r[1] == "RULE"),
            "rules": sum(1 for r in rows if r[1] == "RULE")}
$$;
