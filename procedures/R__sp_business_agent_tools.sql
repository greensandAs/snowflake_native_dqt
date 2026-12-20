-- Business-aware DQ (V1.9.2): custom tools for the Cortex Agent DQ_BUSINESS_IMPACT_AGENT (ai/V3__business_impact_agent.sql)
--   SP_AGENT_GET_ERROR_RECORDS(run_id, rule_config_id [, max_rows])  sample of the failed rows of one rule in one run
--       (at most 50), with the rule, its business impact and capture counts. Columns flagged IS_PII in
--       DQ_COLUMN_BUSINESS_MAP or PROFILER_ATTRIBUTE_STATS are masked while DQ_BUSINESS_SETTINGS.MASK_PII is TRUE.
--   SP_AGENT_EXPLAIN_RULE_IMPACT(rule_config_id [, run_id])         rule, check description, dataset, business mapping,
--       impact model, impact result (run or latest), last 10 outcomes, downstream lineage (Enterprise Edition, best-effort)
-- Both run with owner rights so agent users need no access to DQ_ERRORS; masking is enforced here.
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE PROCEDURE SP_AGENT_GET_ERROR_RECORDS("RUN_ID" NUMBER(38, 0), "RULE_CONFIG_ID" NUMBER(38, 0), "MAX_ROWS" NUMBER(38, 0) DEFAULT 20)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python', 'pandas')
HANDLER = 'main'
EXECUTE AS OWNER
AS $$
import json
import re

MAX_CAP = 50
META = ("DATASET_RUN_ID", "DATASET_ID", "RULE_CONFIG_ID", "DQ_LOAD_TIMESTAMP")
MASK = "***MASKED***"


def q_ident(name):
    if name is None:
        return "NULL"
    name = str(name).strip('"')
    return '"' + name.replace('"', '""') + '"'


def framework(session):
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        FRAMEWORK_DB = q_ident(cfg["DQ_DB_NAME"])
        FRAMEWORK_SCHEMA = q_ident(cfg["DQ_SCHEMA_NAME"])
    except Exception:
        FRAMEWORK_DB = q_ident("DQ_FRAMEWORK")
        FRAMEWORK_SCHEMA = q_ident("METADATA")
    return FRAMEWORK_DB, f"{FRAMEWORK_DB}.{FRAMEWORK_SCHEMA}"


def clean(records, pii):
    """Drop audit columns, expand DQ_RECORD-only rows, mask PII columns."""
    out = []
    for rec in records:
        src = {k: v for k, v in rec.items() if k not in META and k != "DQ_RECORD"}
        raw = rec.get("DQ_RECORD")
        if raw is not None and all(v is None for v in src.values()):
            try:
                src = json.loads(raw) if isinstance(raw, str) else dict(raw)
            except (TypeError, ValueError):
                pass
        out.append({k: (MASK if str(k).upper() in pii and v is not None else v) for k, v in src.items()})
    return out


def main(session, RUN_ID, RULE_CONFIG_ID, MAX_ROWS=20):
    fw_db, fw = framework(session)
    run_id, rule_id = int(RUN_ID), int(RULE_CONFIG_ID)
    limit = max(1, min(int(MAX_ROWS or 20), MAX_CAP))

    res = session.sql(f"""
        SELECT r.DATASET_ID, d.DATASET_NAME, r.EXPECTATION_NAME, rc.COLUMN_NAME, rc.SEVERITY, r.IS_SUCCESS,
               r.ELEMENT_COUNT, r.UNEXPECTED_COUNT, r.UNEXPECTED_PERCENT, r.SKIP_REASON,
               COALESCE(rc.ERROR_FLAG, TRUE) AS ERROR_FLAG, COALESCE(em.CHECK_LEVEL, 'ROW') AS CHECK_LEVEL,
               r.RESULTS:failed_rows_sql::STRING AS FAILED_ROWS_SQL
        FROM {fw}.DQ_RULE_RESULTS r
        LEFT JOIN {fw}.DQ_DATASET d ON d.DATASET_ID = r.DATASET_ID
        LEFT JOIN {fw}.DQ_RULE_CONFIG rc ON rc.RULE_CONFIG_ID = r.RULE_CONFIG_ID
        LEFT JOIN {fw}.DQ_EXPECTATION_MASTER em ON em.EXPECTATION_ID = rc.EXPECTATION_ID
        WHERE r.DATASET_RUN_ID = ? AND r.RULE_CONFIG_ID = ? LIMIT 1""", params=[run_id, rule_id]).collect()
    if not res:
        return {"run_id": run_id, "rule_config_id": rule_id, "status": "NOT_FOUND",
                "note": "No result for this rule in this run. Check the run id and rule id."}
    res = res[0].as_dict()
    ds_id = int(res["DATASET_ID"])

    settings = {r["SETTING_KEY"]: r["SETTING_VALUE"]
                for r in session.sql(f"SELECT SETTING_KEY, SETTING_VALUE FROM {fw}.DQ_BUSINESS_SETTINGS").collect()}
    pii = set()
    if str(settings.get("MASK_PII", "TRUE")).upper() != "FALSE":
        pii = {str(r["C"]).upper() for r in session.sql(f"""
            SELECT COLUMN_NAME AS C FROM {fw}.DQ_COLUMN_BUSINESS_MAP WHERE DATASET_ID = ? AND IS_PII
            UNION SELECT COLUMN_NAME FROM {fw}.PROFILER_ATTRIBUTE_STATS WHERE DATASET_ID = ? AND IS_PII""",
            params=[ds_id, ds_id]).collect()}

    impact = session.sql(f"""
        SELECT IMPACT_TYPE, IMPACT_MODEL, IMPACT_AMOUNT, CURRENCY, AMOUNT_BASIS, IMPACT_SCORE, IMPACT_TIER,
               IMPACTED_ENTITIES, CONSEQUENCE_TEXT, RECOMMENDED_ACTION, PROCESS_NAME, KPI_NAME, OWNER_NAME, STATUS, STATUS_MESSAGE
        FROM {fw}.VW_DQ_BUSINESS_IMPACT WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ?""",
        params=[run_id, rule_id]).collect()

    fail_tbl = f'{fw_db}."DQ_ERRORS".' + q_ident(re.sub(r"[^a-zA-Z0-9]", "_", str(res["DATASET_NAME"] or "DATASET")) + "_DQ_FAILURE")
    records, captured, note = [], 0, None
    try:
        captured = int(session.sql(f"SELECT COUNT(*) AS N FROM {fail_tbl} WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ?",
                                   params=[run_id, rule_id]).collect()[0]["N"])
        df = session.sql(f"SELECT * FROM {fail_tbl} WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID = ? "
                         f"ORDER BY DQ_LOAD_TIMESTAMP LIMIT {limit}", params=[run_id, rule_id]).to_pandas()
        records = clean(json.loads(df.to_json(orient="records", date_format="iso")), pii)
    except Exception as e:
        note = "No failure table for this dataset: " + str(e).splitlines()[0][:150]
    if not records and note is None:
        if res["IS_SUCCESS"]:
            note = "The rule passed in this run, so there are no error records."
        elif res["SKIP_REASON"]:
            note = f"The rule was skipped ({res['SKIP_REASON']})."
        elif res["CHECK_LEVEL"] != "ROW":
            note = f"{res['CHECK_LEVEL']} checks measure the whole table or column and capture no rows."
        elif not res["ERROR_FLAG"]:
            note = "Failed-row capture is off for this rule (ERROR_FLAG = FALSE)."
        elif res["FAILED_ROWS_SQL"]:
            note = "Custom unexpected_rows rule: failing rows are not copied; the stored query returns them."
        else:
            note = "No rows stored (removed by retention or capture failed)."

    return json.loads(json.dumps({
        "run_id": run_id, "rule_config_id": rule_id, "dataset": res["DATASET_NAME"],
        "rule": {k: res[k] for k in ("EXPECTATION_NAME", "COLUMN_NAME", "SEVERITY", "IS_SUCCESS", "ELEMENT_COUNT",
                                     "UNEXPECTED_COUNT", "UNEXPECTED_PERCENT", "CHECK_LEVEL")},
        "business_impact": impact[0].as_dict() if impact else None,
        "captured_records": captured, "returned_records": len(records),
        "masked_columns": sorted(pii), "records": records, "note": note,
    }, default=str))
$$;

CREATE OR REPLACE PROCEDURE SP_AGENT_EXPLAIN_RULE_IMPACT("RULE_CONFIG_ID" NUMBER(38, 0), "RUN_ID" NUMBER(38, 0) DEFAULT NULL)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS OWNER
AS $$
import json


def q_ident(name):
    if name is None:
        return "NULL"
    name = str(name).strip('"')
    return '"' + name.replace('"', '""') + '"'


def main(session, RULE_CONFIG_ID, RUN_ID=None):
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        FRAMEWORK_DB = q_ident(cfg["DQ_DB_NAME"])
        FRAMEWORK_SCHEMA = q_ident(cfg["DQ_SCHEMA_NAME"])
    except Exception:
        FRAMEWORK_DB = q_ident("DQ_FRAMEWORK")
        FRAMEWORK_SCHEMA = q_ident("METADATA")
    fw = f"{FRAMEWORK_DB}.{FRAMEWORK_SCHEMA}"
    rule_id = int(RULE_CONFIG_ID)

    def one(sql, params):
        rows = session.sql(sql, params=params).collect()
        return rows[0].as_dict() if rows else None

    rule = one(f"""
        SELECT rc.RULE_CONFIG_ID, rc.DATASET_ID, rc.EXPECTATION_NAME, rc.COLUMN_NAME, rc.KWARGS, rc.SEVERITY, rc.DIMENSION,
               rc.RULE_DESCRIPTION, rc.IS_ACTIVE, em.DESCRIPTION AS CHECK_DESCRIPTION, em.CHECK_LEVEL
        FROM {fw}.DQ_RULE_CONFIG rc LEFT JOIN {fw}.DQ_EXPECTATION_MASTER em ON em.EXPECTATION_ID = rc.EXPECTATION_ID
        WHERE rc.RULE_CONFIG_ID = ?""", [rule_id])
    if not rule:
        return {"rule_config_id": rule_id, "status": "NOT_FOUND"}
    ds_id = int(rule["DATASET_ID"])
    dataset = one(f"""SELECT d.DATASET_NAME, d.DATASET_TYPE, d.DATABASE_NAME, d.SCHEMA_NAME, d.TABLE_NAME, d.LAYER,
                             d.DATASET_DESCRIPTION, p.PROJECT_NAME, p.BU_NAME
                      FROM {fw}.DQ_DATASET d LEFT JOIN {fw}.DQ_PROJECTS p ON p.PROJECT_ID = d.PROJECT_ID
                      WHERE d.DATASET_ID = ?""", [ds_id]) or {}
    business = [r.as_dict() for r in session.sql(f"""
        SELECT bd.DOMAIN_NAME, bp.PROCESS_NAME, bp.CRITICALITY, bp.SLA_DESCRIPTION,
               COALESCE(bp.OWNER_NAME, bd.OWNER_NAME) AS OWNER_NAME, COALESCE(bp.OWNER_EMAIL, bd.OWNER_EMAIL) AS OWNER_EMAIL,
               k.KPI_NAME, k.CONSUMERS AS KPI_CONSUMERS, k.IS_REGULATORY, k.REGULATION,
               m.BUSINESS_ENTITY, m.DOWNSTREAM_CONSUMERS, m.IS_PRIMARY
        FROM {fw}.DQ_DATASET_BUSINESS_MAP m
        LEFT JOIN {fw}.DQ_BUSINESS_PROCESS bp ON bp.PROCESS_ID = m.PROCESS_ID
        LEFT JOIN {fw}.DQ_BUSINESS_DOMAIN bd ON bd.DOMAIN_ID = bp.DOMAIN_ID
        LEFT JOIN {fw}.DQ_BUSINESS_KPI k ON k.KPI_ID = m.KPI_ID
        WHERE m.DATASET_ID = ?""", params=[ds_id]).collect()]
    column = one(f"""SELECT BUSINESS_TERM, DEFINITION, IS_CDE, IS_PII, IS_VALUE_COLUMN FROM {fw}.DQ_COLUMN_BUSINESS_MAP
                     WHERE DATASET_ID = ? AND UPPER(COLUMN_NAME) = UPPER(?)""", [ds_id, rule["COLUMN_NAME"] or ""])
    model = one(f"""SELECT IMPACT_TYPE, IMPACT_MODEL, COST_PER_RECORD, VALUE_COLUMN, FIXED_COST_PER_FAILURE, CURRENCY,
                           CONSEQUENCE_TEXT, RECOMMENDED_ACTION FROM {fw}.DQ_RULE_BUSINESS_IMPACT WHERE RULE_CONFIG_ID = ?""",
                [rule_id])
    if RUN_ID is not None:
        impact = one(f"SELECT * EXCLUDE (SCORE_FACTORS) FROM {fw}.VW_DQ_BUSINESS_IMPACT WHERE RULE_CONFIG_ID = ? AND DATASET_RUN_ID = ?",
                     [rule_id, int(RUN_ID)])
    else:
        impact = one(f"SELECT * EXCLUDE (SCORE_FACTORS) FROM {fw}.VW_DQ_BUSINESS_IMPACT WHERE RULE_CONFIG_ID = ? AND IS_LATEST_FOR_RULE",
                     [rule_id])
    history = [r.as_dict() for r in session.sql(f"""
        SELECT DATASET_RUN_ID, RUN_TIMESTAMP, IS_SUCCESS, UNEXPECTED_COUNT, UNEXPECTED_PERCENT
        FROM {fw}.DQ_RULE_RESULTS WHERE RULE_CONFIG_ID = ? AND SKIP_REASON IS NULL
        ORDER BY DATASET_RUN_ID DESC LIMIT 10""", params=[rule_id]).collect()]

    lineage, lineage_note = [], None
    if dataset.get("TABLE_NAME"):
        fq = ".".join(q_ident(dataset[k]) for k in ("DATABASE_NAME", "SCHEMA_NAME", "TABLE_NAME"))
        try:
            lineage = [r.as_dict() for r in session.sql(
                "SELECT DISTINCT TARGET_OBJECT_DATABASE || '.' || TARGET_OBJECT_SCHEMA || '.' || TARGET_OBJECT_NAME AS OBJECT, "
                "TARGET_OBJECT_DOMAIN AS DOMAIN, DISTANCE "
                "FROM TABLE(SNOWFLAKE.CORE.GET_LINEAGE(?, 'TABLE', 'DOWNSTREAM', 3)) "
                "WHERE TARGET_STATUS = 'ACTIVE' ORDER BY DISTANCE LIMIT 25", params=[fq]).collect()]
        except Exception as e:
            lineage_note = "Lineage not available: " + str(e).splitlines()[0][:150]
    else:
        lineage_note = "Query-type dataset: no table lineage."

    return json.loads(json.dumps({
        "rule": rule, "dataset": dataset, "business_context": business, "column_business_meaning": column,
        "impact_model": model, "impact_result": impact, "recent_outcomes": history,
        "downstream_objects": lineage, "lineage_note": lineage_note,
        "gaps": [g for g, missing in (("dataset not mapped to a business process", not business),
                                      ("no impact model for this rule", model is None),
                                      ("column has no business term", column is None and rule["COLUMN_NAME"])) if missing],
    }, default=str))
$$;
