-- Rule recommender: profile-driven heuristics + catalog-constrained AI_COMPLETE review,
-- validated and dry-run on the data, written to DQ_RULE_RECOMMENDATIONS for human review.
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
CREATE OR REPLACE PROCEDURE SP_RECOMMEND_DQ_RULES(
    "P_DATASET_ID" NUMBER(38,0),
    "P_USE_AI" BOOLEAN DEFAULT TRUE,
    "P_MODEL" VARCHAR DEFAULT 'claude-sonnet-4-5',
    "P_REPROFILE" BOOLEAN DEFAULT FALSE)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json
import math
import re
import uuid

# Expectations the recommender may propose (recon/source-file/custom SQL are configured explicitly)
AI_EXCLUDED = {"expect_table_row_count_to_equal_source_file", "unexpected_rows_expectation",
               "expect_column_values_to_exist_in_parent_table"}  # parent table is not in the profile
SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW"]
PASS_RATE_WARN = 90.0
DRY_RUN_SAMPLE = 100000
FLAG_VALUES = {"Y", "N", "1", "0", "TRUE", "FALSE", "T", "F"}
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]*$")
EMAIL_REGEX = r"^[^@\s]+@[^@\s]+\.[^@\s]+$"


def q_ident(name):
    return '"' + str(name).strip('"').replace('"', '""') + '"'


def num(v):
    try:
        f = float(v)
        return None if math.isnan(f) else f
    except (TypeError, ValueError):
        return None


def clean(v):
    """Round floats and drop trailing .0 so kwargs read naturally."""
    if isinstance(v, float):
        return int(v) if v.is_integer() else round(v, 4)
    return v


def _cost_log(session, fw, anchor_type, component, dataset_id=None, run_id=None, rule_config_id=None, query_id=None):
    """Best-effort: record an anchor query id for cost attribution (V1.6.0 views). Never raises."""
    try:
        if not query_id:
            job = session.sql("SELECT 1").collect_nowait()
            job.result()
            query_id = job.query_id
        session.sql(f"INSERT INTO {fw}.DQ_COST_QUERY_LOG (QUERY_ID, ANCHOR_TYPE, COMPONENT, DATASET_ID, RUN_ID, RULE_CONFIG_ID) "
                    f"VALUES (?, ?, ?, TRY_TO_NUMBER(?), NULLIF(?, ''), TRY_TO_NUMBER(?))",
                    params=[query_id, anchor_type, component, "" if dataset_id is None else str(dataset_id),
                            "" if run_id is None else str(run_id), "" if rule_config_id is None else str(rule_config_id)]).collect()
    except Exception as e:
        print(f"cost log skipped: {e}")


def _quota_note(session, err):
    """Return a user-facing message if the AI call failed because the caller's AI quota is exhausted, else None."""
    blocked = []
    try:
        # Runs as caller, so this returns the calling user's own quota rows
        blocked = session.sql("SELECT CYCLE, TO_VARCHAR(CONVERT_TIMEZONE('UTC', END_TIME), 'YYYY-MM-DD HH24:MI') AS RESETS "
                              "FROM TABLE(SNOWFLAKE.LOCAL.MY_BUDGET_SUMMARY()) WHERE STATUS = 'BLOCKED' "
                              "ORDER BY END_TIME DESC").collect()
    except Exception:
        pass
    if not blocked and "quota" not in err.lower():
        return None
    when = f" until {blocked[0]['RESETS']} UTC ({blocked[0]['CYCLE'].lower()} limit)" if blocked else ""
    return (f"Your AI quota is exhausted{when}, so the AI review was skipped. "
            "The rules below come from profiling heuristics only. Ask your Snowflake admin to raise your limit, "
            "or run the recommender again after the quota resets.")


def main(session, P_DATASET_ID, P_USE_AI=True, P_MODEL="claude-sonnet-4-5", P_REPROFILE=False):
    ds_id = int(P_DATASET_ID)
    batch_id = uuid.uuid4().hex
    cfg = session.sql("SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM DQ_FRAMEWORK.METADATA.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()
    fw = f"{q_ident(cfg[0]['DQ_DB_NAME'])}.{q_ident(cfg[0]['DQ_SCHEMA_NAME'])}" if cfg else '"DQ_FRAMEWORK"."METADATA"'

    _cost_log(session, fw, "ROOT", "AI_RECOMMEND", ds_id, batch_id)

    # ── 1. Latest profile (profile first if missing or requested) ──
    def latest_run():
        r = session.sql(f"SELECT RUN_ID FROM {fw}.PROFILER_DATASET_STATS WHERE DATASET_ID = ? "
                        f"ORDER BY PROFILED_AT DESC LIMIT 1", params=[ds_id]).collect()
        return r[0]["RUN_ID"] if r else None

    run_id = None if P_REPROFILE else latest_run()
    if not run_id:
        res = json.loads(session.sql(f"CALL {fw}.SP_DATA_PROFILER(?)", params=[ds_id]).collect()[0][0])
        if res.get("status") != "SUCCESS":
            return {"status": "ERROR", "step": "PROFILE", "detail": res}
        run_id = res["run_id"]

    dstat = session.sql(f"SELECT * FROM {fw}.PROFILER_DATASET_STATS WHERE RUN_ID = ?", params=[run_id]).collect()[0].as_dict()
    cols = [r.as_dict() for r in session.sql(
        f"SELECT * FROM {fw}.PROFILER_ATTRIBUTE_STATS WHERE RUN_ID = ? ORDER BY COLUMN_ID", params=[run_id]).collect()]
    for c in cols:
        for k in ("COLUMN_TOP_VALUES", "COLUMN_FIRST_FEW_ROWS"):
            c[k] = json.loads(c[k]) if isinstance(c[k], str) else c[k]
    by_col = {c["COLUMN_NAME"].upper(): c for c in cols}
    ds = session.sql(f"SELECT DATASET_NAME, DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, CUSTOM_SQL, "
                     f"DATASET_DESCRIPTION FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?", params=[ds_id]).collect()[0]
    is_table = (ds["DATASET_TYPE"] or "TABLE").upper() != "QUERY" and ds["TABLE_NAME"]
    src = f"{q_ident(ds['DATABASE_NAME'])}.{q_ident(ds['SCHEMA_NAME'])}.{q_ident(ds['TABLE_NAME'])}" if is_table \
        else f"({ds['CUSTOM_SQL']})"
    n_rows = int(dstat["PROFILED_ROWS"] or 0)

    # ── 2. Catalog: only expectations with an active handler ──
    catalog = {}
    for r in session.sql(
            f"SELECT m.EXPECTATION_ID, m.VALIDATION_NAME, m.DIMENSION, m.CHECK_LEVEL, m.INSTRUCTION_TEXT, "
            f"a.ARGUMENT_NAME, a.IS_MANDATORY, a.ARGUMENT_DESC "
            f"FROM {fw}.DQ_EXPECTATION_MASTER m "
            f"JOIN {fw}.DQ_EXPECTATION_HANDLER_MAPPING h ON UPPER(h.EXPECTATION_TYPE) = UPPER(m.VALIDATION_NAME) AND h.IS_ACTIVE "
            f"LEFT JOIN {fw}.DQ_EXPECTATION_ARGUMENTS a ON a.EXPECTATION_ID = m.EXPECTATION_ID "
            f"WHERE m.IS_ACTIVE = 'Y'").collect():
        e = catalog.setdefault(r["VALIDATION_NAME"].lower(), {
            "id": r["EXPECTATION_ID"], "dimension": r["DIMENSION"], "level": r["CHECK_LEVEL"],
            "instruction": r["INSTRUCTION_TEXT"], "args": {}, "mandatory": set()})
        if r["ARGUMENT_NAME"]:
            e["args"][r["ARGUMENT_NAME"]] = r["ARGUMENT_DESC"]
            if r["IS_MANDATORY"]:
                e["mandatory"].add(r["ARGUMENT_NAME"])

    existing = {(r["EXPECTATION_ID"], (r["COLUMN_NAME"] or "").upper()) for r in session.sql(
        f"SELECT EXPECTATION_ID, COLUMN_NAME FROM {fw}.DQ_RULE_CONFIG WHERE DATASET_ID = ? AND IS_ACTIVE",
        params=[ds_id]).collect()}

    # ── 3. Heuristic candidates ──
    cands = []

    def add(exp, column, kwargs, severity, rationale, confidence):
        if exp in catalog:
            cands.append({"expectation_name": exp, "column": column, "kwargs": kwargs, "severity": severity,
                          "rationale": rationale, "confidence": confidence, "source": "HEURISTIC"})

    small = n_rows < 100
    conf_adj = 0.15 if small else 0.0   # trust profile statistics less on tiny datasets
    for c in cols:
        name, grp, nn = c["COLUMN_NAME"], c["COLUMN_GROUP"], int(c["COLUMN_NON_NULL_COUNT"] or 0)
        miss, dc = float(c["COLUMN_MISSING_PERCENTAGE"] or 0), int(c["COLUMN_DISTINCT_COUNT"] or 0)
        top = c["COLUMN_TOP_VALUES"] or {}
        if nn == 0:
            continue
        if miss == 0:
            add("expect_column_values_to_not_be_null", name, {"column": name},
                "HIGH" if grp == "ID" else "MEDIUM", f"{name} had no nulls in {n_rows} profiled rows.", 0.9 - conf_adj)
        elif miss < 5:
            add("expect_column_values_to_not_be_null", name, {"column": name, "mostly": round(1 - miss / 100 - 0.01, 2)},
                "LOW", f"{name} is {miss:.2f}% null; tolerate up to that level.", 0.6 - conf_adj)
        if c["COLUMN_IS_UNIQUE"] and grp == "ID":
            add("expect_column_values_to_be_unique", name, {"column": name}, "HIGH",
                f"{name} looks like an identifier and every value is unique.", 0.9 - conf_adj)
        if grp in ("CATEGORICAL", "BOOLEAN") and top and 1 < dc <= 20 and not c["IS_PII"]:
            add("expect_column_values_to_be_in_set", name, {"column": name, "value_set": sorted(top.keys())}, "MEDIUM",
                f"{name} has {dc} distinct values; restrict to the observed set.", 0.75 - conf_adj)
        if grp == "MEASURE" and num(c["COLUMN_MIN_VALUE"]) is not None and num(c["COLUMN_MAX_VALUE"]) is not None:
            lo, hi = num(c["COLUMN_MIN_VALUE"]), num(c["COLUMN_MAX_VALUE"])
            pad = (hi - lo) * 0.1 or abs(hi) * 0.1 or 1
            lo_b = 0 if lo >= 0 and lo - pad < 0 else lo - pad
            add("expect_column_values_to_be_between", name,
                {"column": name, "min_value": clean(math.floor(lo_b)), "max_value": clean(math.ceil(hi + pad))}, "MEDIUM",
                f"{name} ranged {clean(lo)}..{clean(hi)}; allow a 10% margin.", 0.6 - conf_adj)
        if grp in ("CATEGORICAL", "TEXT", "ID") and any(t in c["DATA_TYPE"].upper() for t in ("CHAR", "TEXT", "STRING")):
            mn, mx = c["COLUMN_MIN_LENGTH"], c["COLUMN_MAX_LENGTH"]
            if mn is not None and mn == mx and mn > 0 and not c["IS_PII"]:
                add("expect_column_value_lengths_to_be_between", name,
                    {"column": name, "min_value": int(mn), "max_value": int(mx)}, "MEDIUM",
                    f"Every {name} value is exactly {int(mn)} characters.", 0.7 - conf_adj)
        if (c["COLUMN_EMAIL_LIKE_COUNT"] or 0) >= 0.95 * nn:
            add("expect_column_values_to_match_regex", name, {"column": name, "regex": EMAIL_REGEX}, "MEDIUM",
                f"{name} values look like email addresses.", 0.8)
        if grp == "TEMPORAL" and re.search(r"(UPDATE|INSERT|LOAD|CREATED|MODIFIED|EFFECTIVE)", name, re.I):
            age = session.sql(f"SELECT DATEDIFF('hour', MAX({q_ident(name)}), CURRENT_TIMESTAMP()) AS H FROM {src}").collect()[0]["H"]
            if age is not None:
                thr = max(24, int(math.ceil(age * 1.25 / 24.0)) * 24)
                add("expect_column_values_to_be_recent", name,
                    {"column": name, "freshness_threshold_value": thr, "freshness_threshold_unit": "hours"}, "MEDIUM",
                    f"Latest {name} is {age}h old; alert if no new data within {thr}h. Tune to the load SLA.", 0.5)
    if n_rows:
        add("expect_table_row_count_to_be_between", None,
            {"min_value": int(n_rows * 0.5), "max_value": int(math.ceil(n_rows * 2))}, "MEDIUM",
            f"Table had {n_rows} rows; flag a drop below 50% or growth above 200%.", 0.5)

    # SCD recon: look for a CORE-like sibling table sharing most columns
    flag_col = next((c["COLUMN_NAME"] for c in cols if c["COLUMN_TOP_VALUES"]
                     and set(map(str.upper, c["COLUMN_TOP_VALUES"].keys())) <= FLAG_VALUES
                     and re.search(r"(ACTIVE|CURRENT|FLAG)", c["COLUMN_NAME"], re.I)), None)
    conf_upd = next((c["COLUMN_NAME"] for c in cols if c["COLUMN_GROUP"] == "TEMPORAL"
                     and re.search(r"UPDATE|MODIFIED", c["COLUMN_NAME"], re.I)), None)
    if is_table and conf_upd:
        meta = {"INSERT_DATE_TIME", "UPDATE_DATE_TIME", flag_col}
        tgt = {c["COLUMN_NAME"].upper() for c in cols if c["COLUMN_GROUP"] != "TEMPORAL"
               and not re.search(r"_SK$", c["COLUMN_NAME"], re.I)} - {x for x in meta if x}
        best = None
        for r in session.sql(
                f"SELECT TABLE_SCHEMA, TABLE_NAME, ARRAY_AGG(UPPER(COLUMN_NAME)) AS COLS, "
                f"ARRAY_AGG(IFF(DATA_TYPE LIKE 'TIMESTAMP%' OR DATA_TYPE = 'DATE', UPPER(COLUMN_NAME), NULL)) AS DATES "
                f"FROM {q_ident(ds['DATABASE_NAME'])}.INFORMATION_SCHEMA.COLUMNS "
                f"WHERE TABLE_SCHEMA <> 'INFORMATION_SCHEMA' AND NOT (TABLE_SCHEMA = ? AND TABLE_NAME = ?) "
                f"GROUP BY 1, 2", params=[ds["SCHEMA_NAME"], ds["TABLE_NAME"]]).collect():
            scols, sdates = set(json.loads(r["COLS"])), [d for d in json.loads(r["DATES"]) if d]
            overlap = tgt & scols
            if len(overlap) >= 2 and len(overlap) >= 0.6 * len(tgt) and sdates:
                score = len(overlap) / len(tgt) + (0.2 if re.search(r"CORE|STAGE|RAW", r["TABLE_SCHEMA"], re.I) else 0)
                if not best or score > best[0]:
                    best = (score, r["TABLE_SCHEMA"], r["TABLE_NAME"], overlap, sdates)
        if best:
            _, s_sch, s_tbl, overlap, sdates = best
            keys = [c["COLUMN_NAME"] for c in cols if c["COLUMN_NAME"].upper() in overlap]
            core_date = next((d for d in sdates if re.search(r"INSERT|LOAD|CREATE", d)), sdates[0])
            bid = next((k for k in keys if re.search(r"_ID$", k, re.I)), keys[0])
            kw = {"scd_type": 2 if flag_col else 1, "recon_mode": "latest_load",
                  "source_database": ds["DATABASE_NAME"], "source_schema": s_sch, "source_table": s_tbl,
                  "partition_keys": keys, "business_id_cols": [bid],
                  "core_insert_date_col": core_date, "conformed_update_date_col": conf_upd}
            if flag_col:
                kw.update({"active_flag_col": flag_col, "active_value": "Y", "inactive_value": "N"})
            add("expect_table_row_count_to_equal_other_table", None, kw, "HIGH",
                f"{s_sch}.{s_tbl} shares {len(overlap)} of {len(tgt)} business columns; reconcile it to this "
                f"{'SCD2 (flag ' + flag_col + ')' if flag_col else 'SCD1'} table on the latest load.", 0.8)

    for i, cnd in enumerate(cands):
        cnd["candidate_id"] = i + 1

    # ── 4. AI review: keep/drop candidates, add catalog rules informed by descriptions ──
    ai_note = None
    if P_USE_AI:
        allowed = sorted(k for k in catalog if k not in AI_EXCLUDED and k != "expect_table_row_count_to_equal_other_table")
        profile_view = []
        for c in cols:
            p = {"column": c["COLUMN_NAME"], "type": c["DATA_TYPE"], "group": c["COLUMN_GROUP"],
                 "description": c["COLUMN_COMMENT"], "pii": c["IS_PII"],
                 "null_pct": c["COLUMN_MISSING_PERCENTAGE"], "distinct": c["COLUMN_DISTINCT_COUNT"],
                 "unique": c["COLUMN_IS_UNIQUE"], "alerts": c["COLUMN_ALERT"]}
            if not c["IS_PII"]:
                p.update({"min": c["COLUMN_MIN_VALUE"], "max": c["COLUMN_MAX_VALUE"], "p05": c["COLUMN_PERCENTILE_5"],
                          "p95": c["COLUMN_PERCENTILE_95"], "min_len": c["COLUMN_MIN_LENGTH"],
                          "max_len": c["COLUMN_MAX_LENGTH"], "top_values": c["COLUMN_TOP_VALUES"],
                          "samples": c["COLUMN_FIRST_FEW_ROWS"]})
            profile_view.append({k: v for k, v in p.items() if v not in (None, "", [], {})})
        rejected = [{"rule": r["EXPECTATION_NAME"], "column": r["COLUMN_NAME"], "reason": r["REJECT_REASON"]}
                    for r in session.sql(f"SELECT EXPECTATION_NAME, COLUMN_NAME, REJECT_REASON FROM {fw}.DQ_RULE_RECOMMENDATIONS "
                                         f"WHERE DATASET_ID = ? AND STATUS = 'REJECTED' ORDER BY REVIEWED_AT DESC LIMIT 20",
                                         params=[ds_id]).collect()]
        prompt = (
            "You are a senior data quality engineer. Review rule candidates for one Snowflake table and add any "
            "missing high-value rules.\n"
            "STRICT RULES:\n"
            "1. Only use expectation names from CATALOG; kwargs must use exactly the CATALOG argument names and include "
            "all mandatory ones. Column-level rules must set kwargs.column to the column name.\n"
            "2. Never add range, set or length rules on ID columns; never add value rules on PII columns "
            "(not-null is fine).\n"
            "3. Do not add type checks that the column data type already enforces.\n"
            "4. The table has " + str(n_rows) + " profiled rows. On small tables be conservative: drop candidates that "
            "overfit the sample (e.g. value sets or ranges with no business meaning).\n"
            "5. Use column descriptions to add business rules (formats, codes, allowed values, ranges).\n"
            "6. Do not repeat a kept candidate. Respect previously REJECTED rules and their reasons.\n"
            "7. Add at most 10 rules. Rationale: one sentence a business user understands.\n\n"
            "TABLE: " + json.dumps({"name": ds["DATASET_NAME"], "description": ds["DATASET_DESCRIPTION"],
                                    "rows": dstat["TOTAL_ROWS"], "profiled_rows": n_rows}) + "\n"
            "CATALOG: " + json.dumps({k: {"dimension": catalog[k]["dimension"], "level": catalog[k]["level"],
                                          "args": catalog[k]["args"], "mandatory": sorted(catalog[k]["mandatory"]),
                                          "hint": catalog[k]["instruction"]} for k in allowed}, default=str) + "\n"
            "PROFILE: " + json.dumps(profile_view, default=str) + "\n"
            "CANDIDATES: " + json.dumps([{k: cnd[k] for k in ("candidate_id", "expectation_name", "column", "kwargs", "rationale")}
                                         for cnd in cands], default=str) + "\n"
            "REJECTED: " + json.dumps(rejected, default=str)
        )
        schema = {"type": "json", "schema": {"type": "object", "properties": {
            "review": {"type": "array", "items": {"type": "object", "properties": {
                "candidate_id": {"type": "integer"}, "keep": {"type": "boolean"},
                "severity": {"type": "string", "enum": SEVERITIES}, "rationale": {"type": "string"},
                "confidence": {"type": "number"}}, "required": ["candidate_id", "keep", "severity", "rationale", "confidence"]}},
            "additions": {"type": "array", "items": {"type": "object", "properties": {
                "expectation_name": {"type": "string", "enum": allowed}, "column": {"type": "string"},
                "kwargs_json": {"type": "string"}, "severity": {"type": "string", "enum": SEVERITIES},
                "rationale": {"type": "string"}, "confidence": {"type": "number"}},
                "required": ["expectation_name", "column", "kwargs_json", "severity", "rationale", "confidence"]}}},
            "required": ["review", "additions"]}}
        try:
            ai_job = session.sql("SELECT AI_COMPLETE(model => ?, prompt => ?, "
                                 "model_parameters => {'temperature': 0, 'max_tokens': 8192}, "
                                 "response_format => PARSE_JSON(?)) AS R",
                                 params=[P_MODEL, prompt, json.dumps(schema)]).collect_nowait()
            raw = ai_job.result()[0]["R"]
            _cost_log(session, fw, "AI", "AI_RECOMMEND", ds_id, batch_id, query_id=ai_job.query_id)
            out = json.loads(raw)
            review = {r["candidate_id"]: r for r in out.get("review", [])}
            for cnd in cands:
                r = review.get(cnd["candidate_id"])
                if not r:
                    continue
                if not r["keep"]:
                    cnd["drop"] = r["rationale"]
                else:
                    cnd.update({"severity": r["severity"], "rationale": r["rationale"],
                                "confidence": max(0.0, min(1.0, float(r["confidence"]))), "source": "HEURISTIC+AI"})
            for a in out.get("additions", []):
                try:
                    kw = json.loads(a["kwargs_json"]) if a["kwargs_json"] else {}
                except Exception:
                    kw = {}
                col = (a.get("column") or "").strip() or None
                if col and "column" in catalog.get(a["expectation_name"], {}).get("args", {}):
                    kw["column"] = col
                cands.append({"expectation_name": a["expectation_name"], "column": col, "kwargs": kw,
                              "severity": a["severity"], "rationale": a["rationale"],
                              "confidence": max(0.0, min(1.0, float(a["confidence"]))), "source": "AI"})
        except Exception as e:
            ai_note = _quota_note(session, str(e)) or f"AI step skipped: {str(e)[:300]}"

    # ── 5. Validate, de-duplicate and dry-run ──
    sample_src = f"(SELECT * FROM {src} SAMPLE ({DRY_RUN_SAMPLE} ROWS))"

    def pass_rate(exp, col, kw):
        qc = q_ident(col) if col else None
        fail_sql = {
            "expect_column_values_to_not_be_null": lambda: (f"COUNT_IF({qc} IS NULL)", []),
            "expect_column_values_to_be_null": lambda: (f"COUNT_IF({qc} IS NOT NULL)", []),
            "expect_column_values_to_be_unique": lambda: (f"COUNT(*) - COUNT(DISTINCT {qc}) - COUNT_IF({qc} IS NULL)", []),
            "expect_column_values_to_be_in_set": lambda: (
                f"COUNT_IF({qc} IS NOT NULL AND NOT ARRAY_CONTAINS({qc}::VARCHAR::VARIANT, PARSE_JSON(?)))",
                [json.dumps([str(v) for v in kw["value_set"]])]),
            "expect_column_values_to_not_be_in_set": lambda: (
                f"COUNT_IF(ARRAY_CONTAINS({qc}::VARCHAR::VARIANT, PARSE_JSON(?)))", [json.dumps([str(v) for v in kw["value_set"]])]),
            "expect_column_values_to_be_between": lambda: (f"COUNT_IF({qc} < ? OR {qc} > ?)",
                                                           [float(kw["min_value"]), float(kw["max_value"])]),
            "expect_column_value_lengths_to_be_between": lambda: (
                f"COUNT_IF(LENGTH({qc}) < ? OR LENGTH({qc}) > ?)", [int(kw["min_value"]), int(kw["max_value"])]),
            "expect_column_values_to_match_regex": lambda: (
                f"COUNT_IF({qc} IS NOT NULL AND NOT REGEXP_LIKE({qc}::VARCHAR, ?))", [kw["regex"]]),
            "expect_column_values_to_not_match_regex": lambda: (
                f"COUNT_IF(REGEXP_LIKE({qc}::VARCHAR, ?))", [kw["regex"]]),
        }.get(exp)
        if fail_sql:
            expr, params = fail_sql()
            r = session.sql(f"SELECT COUNT(*) AS N, {expr} AS F FROM {sample_src}", params=params).collect()[0]
            return round(100.0 * (r["N"] - r["F"]) / r["N"], 2) if r["N"] else None
        if exp == "expect_table_row_count_to_be_between":
            return 100.0 if kw["min_value"] <= (dstat["TOTAL_ROWS"] or 0) <= kw["max_value"] else 0.0
        if exp == "expect_column_values_to_be_recent":
            unit = {"minute": "minute", "minutes": "minute", "hour": "hour", "hours": "hour",
                    "day": "day", "days": "day"}.get(str(kw["freshness_threshold_unit"]).lower(), "hour")
            r = session.sql(f"SELECT DATEDIFF('{unit}', MAX({qc}), CURRENT_TIMESTAMP()) AS A FROM {src}").collect()[0]["A"]
            return None if r is None else (100.0 if r <= float(kw["freshness_threshold_value"]) else 0.0)
        return None

    seen, final = set(), []
    for cnd in cands:
        if cnd.get("drop"):
            continue
        exp, col, kw = cnd["expectation_name"], cnd["column"], cnd["kwargs"] or {}
        e = catalog.get(exp)
        status, msgs = "VALID", []
        if not e:
            status, msgs = "INVALID", ["not in catalog"]
        else:
            if col and col.upper() not in by_col:
                status, msgs = "INVALID", msgs + [f"column {col} not found"]
            for c_ in [kw.get("column"), kw.get("column_A"), kw.get("column_B")] + list(kw.get("partition_keys") or []):
                if c_ and not IDENT_RE.match(str(c_)):
                    status, msgs = "INVALID", msgs + [f"bad identifier {c_}"]
            missing = sorted(m for m in e["mandatory"] if kw.get(m) in (None, "", []))
            if missing:
                status, msgs = "INVALID", msgs + [f"missing {', '.join(missing)}"]
            unknown = sorted(set(kw) - set(e["args"]) - {"recon_mode", "business_id_cols", "data_source"})
            if unknown:
                msgs.append(f"ignored unknown args {', '.join(unknown)}")
                kw = {k: v for k, v in kw.items() if k not in unknown}
        key = (exp, (col or "").upper())
        if key in seen:
            continue
        seen.add(key)
        if e and (e["id"], (col or "").upper()) in existing:
            continue  # already configured
        rate = None
        if status == "VALID":
            try:
                rate = pass_rate(exp, col, kw)
            except Exception as ex:
                msgs.append(f"dry run failed: {str(ex)[:150]}")
            if rate is not None and rate < PASS_RATE_WARN:
                status = "WARN"
                msgs.append(f"only {rate}% of current rows pass")
            if rate is None and exp == "expect_table_row_count_to_equal_other_table":
                msgs.append("recon result available after the first run")
        final.append({**cnd, "kwargs": kw, "expectation_id": e["id"] if e else None,
                      "dimension": e["dimension"] if e else None, "validation_status": status,
                      "validation_msg": "; ".join(msgs) or None, "pass_rate": rate})

    # ── 6. Store: supersede older pending suggestions for this dataset ──
    session.sql(f"UPDATE {fw}.DQ_RULE_RECOMMENDATIONS SET STATUS = 'SUPERSEDED' "
                f"WHERE DATASET_ID = ? AND STATUS = 'PENDING'", params=[ds_id]).collect()
    if final:
        payload = json.dumps([{
            "EXPECTATION_ID": f["expectation_id"], "EXPECTATION_NAME": f["expectation_name"], "COLUMN_NAME": f["column"],
            "KWARGS": f["kwargs"], "DIMENSION": f["dimension"], "SEVERITY": f["severity"], "RATIONALE": f["rationale"],
            "CONFIDENCE": round(float(f["confidence"]), 2), "SOURCE": f["source"],
            "VALIDATION_STATUS": f["validation_status"], "VALIDATION_MSG": f["validation_msg"], "PASS_RATE": f["pass_rate"],
        } for f in final], default=str)
        session.sql(
            f"INSERT INTO {fw}.DQ_RULE_RECOMMENDATIONS (BATCH_ID, PROFILE_RUN_ID, DATASET_ID, EXPECTATION_ID, "
            f"EXPECTATION_NAME, COLUMN_NAME, KWARGS, DIMENSION, SEVERITY, RATIONALE, CONFIDENCE, SOURCE, MODEL_NAME, "
            f"VALIDATION_STATUS, VALIDATION_MSG, PASS_RATE) "
            f"SELECT ?, ?, ?, v.value:EXPECTATION_ID::NUMBER, v.value:EXPECTATION_NAME::VARCHAR, v.value:COLUMN_NAME::VARCHAR, "
            f"v.value:KWARGS, v.value:DIMENSION::VARCHAR, v.value:SEVERITY::VARCHAR, v.value:RATIONALE::VARCHAR, "
            f"v.value:CONFIDENCE::FLOAT, v.value:SOURCE::VARCHAR, IFF(v.value:SOURCE::VARCHAR LIKE '%AI%', ?, NULL), "
            f"v.value:VALIDATION_STATUS::VARCHAR, v.value:VALIDATION_MSG::VARCHAR, v.value:PASS_RATE::FLOAT "
            f"FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?))) v",
            params=[batch_id, run_id, ds_id, P_MODEL, payload]).collect()

    counts = {}
    for f in final:
        counts[f["source"]] = counts.get(f["source"], 0) + 1
    return {"status": "SUCCESS", "batch_id": batch_id, "profile_run_id": run_id, "recommended": len(final),
            "by_source": counts, "dropped_by_ai": sum(1 for c in cands if c.get("drop")),
            "invalid": sum(1 for f in final if f["validation_status"] == "INVALID"),
            "warn": sum(1 for f in final if f["validation_status"] == "WARN"), "note": ai_note}
$$;
