-- Dataset profiler: batched column statistics, top values, PII masking and column comments
-- Based on the shared SP_DATA_PROFILER; fixes percentage scales, removes the overwrite fallback,
-- resolves framework tables from DQ_JOB_EXEC_CONFIG and samples large sources.
-- P_SOURCE (optional): {DATASET_NAME, DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, CUSTOM_SQL,
-- DATASET_DESCRIPTION} to profile a dataset before it is registered in DQ_DATASET (onboarding).
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
-- Drop the earlier 2-argument signature so 1- and 2-argument calls stay unambiguous
DROP PROCEDURE IF EXISTS SP_DATA_PROFILER(NUMBER, NUMBER);
CREATE OR REPLACE PROCEDURE SP_DATA_PROFILER("P_DATASET_ID" NUMBER(38,0), "P_SAMPLE_ROWS" NUMBER(38,0) DEFAULT 1000000,
                                             "P_SOURCE" OBJECT DEFAULT NULL)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json
import re
import traceback
import uuid

WH_SIZE_CONFIG = {  # (columns per aggregate query, max concurrent queries)
    "X-Small": (15, 4), "Small": (20, 6), "Medium": (25, 10), "Large": (30, 16),
}
DEFAULT_BATCH = (20, 6)
BLOCKED_KEYWORDS = {"INSERT", "UPDATE", "DELETE", "DROP", "ALTER", "TRUNCATE", "CREATE", "REPLACE",
                    "MERGE", "GRANT", "REVOKE", "CALL", "EXECUTE", "PUT", "GET", "COPY", "REMOVE", "UNDROP"}
EXCLUDE_COLUMNS = {"BLOB_FILENAME", "CDC_SEQUENCE"}
PII_NAME_RE = re.compile(r"(EMAIL|E_MAIL|PHONE|MOBILE|SSN|SOCIAL_SEC|TAX_ID|TIN$|DOB|BIRTH|PASSPORT|"
                         r"LICENSE|ADDRESS|STREET|ZIP|POSTAL|CARD_NUM|IBAN|ACCOUNT_NUM|FIRST_NAME|"
                         r"LAST_NAME|FULL_NAME|PATIENT_NAME)", re.I)
TOP_VALUES_MAX_DISTINCT = 50
NUMERIC_TYPES = ("NUMBER", "DECIMAL", "NUMERIC", "INT", "FLOAT", "DOUBLE", "REAL")
TEMPORAL_TYPES = ("DATE", "TIME", "TIMESTAMP")


def q_ident(name):
    return '"' + str(name).strip('"').replace('"', '""') + '"'


def validate_custom_sql(sql_text):
    if not sql_text or not sql_text.strip():
        raise ValueError("Custom SQL cannot be empty")
    stripped = re.sub(r"--[^\n]*", " ", re.sub(r"/\*.*?\*/", " ", sql_text, flags=re.S)).strip().upper()
    if not (stripped.startswith("SELECT") or stripped.startswith("WITH")):
        raise ValueError("Custom SQL must be a SELECT or WITH query")
    bad = BLOCKED_KEYWORDS.intersection(re.findall(r"[A-Z_]+", stripped))
    if bad:
        raise ValueError(f"Custom SQL contains disallowed keyword(s): {sorted(bad)}")


def column_group(dtype, name, distinct, non_null):
    dt, nm = dtype.upper(), name.upper()
    if any(t in dt for t in TEMPORAL_TYPES):
        return "TEMPORAL"
    if "BOOLEAN" in dt:
        return "BOOLEAN"
    if any(t in dt for t in NUMERIC_TYPES):
        # Ratio test only on enough rows; on tiny tables every column looks unique
        if re.search(r"(_ID|_SK|_KEY|_PK|_FK)$|^ID$", nm) or (non_null >= 100 and distinct >= 0.9 * non_null):
            return "ID"
        return "CATEGORICAL" if distinct < 50 and non_null >= 100 else "MEASURE"
    if re.search(r"(_ID|_SK|_KEY|_CODE)$", nm):
        return "ID"
    return "CATEGORICAL" if distinct <= TOP_VALUES_MAX_DISTINCT else "TEXT"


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


def main(session, P_DATASET_ID, P_SAMPLE_ROWS=1000000, P_SOURCE=None):
    run_id = uuid.uuid4().hex
    ds_id = int(P_DATASET_ID)

    cfg = session.sql("SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM DQ_FRAMEWORK.METADATA.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()
    fw = f"{q_ident(cfg[0]['DQ_DB_NAME'])}.{q_ident(cfg[0]['DQ_SCHEMA_NAME'])}" if cfg else '"DQ_FRAMEWORK"."METADATA"'

    _cost_log(session, fw, "ROOT", "PROFILER", ds_id, run_id)

    def audit(step, status, msg=None):
        try:
            session.sql(f"INSERT INTO {fw}.PROFILER_AUDIT_LOGS (RUN_ID, DATASET_ID, STEP, STATUS, MESSAGE) "
                        f"VALUES (?, ?, ?, ?, ?)", params=[run_id, ds_id, step, status, (msg or "")[:4000]]).collect()
        except Exception as e:
            print(f"audit failed for {step}: {e}")

    step = "LOAD_DATASET"
    temp_tbl = None
    try:
        if P_SOURCE:
            # Onboarding: profile a dataset that is not registered yet (DQ_DATASET insert happens after success)
            src_def = P_SOURCE if isinstance(P_SOURCE, dict) else json.loads(P_SOURCE)
            ds = {k: src_def.get(k) for k in ("DATASET_NAME", "DATASET_TYPE", "DATABASE_NAME", "SCHEMA_NAME",
                                               "TABLE_NAME", "CUSTOM_SQL", "DATASET_DESCRIPTION")}
        else:
            ds = session.sql(f"SELECT DATASET_NAME, DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, CUSTOM_SQL, "
                             f"DATASET_DESCRIPTION FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?", params=[ds_id]).collect()
            if not ds:
                raise ValueError(f"Dataset {ds_id} not found")
            ds = ds[0].as_dict()
        db, sch, tbl, csql = ds["DATABASE_NAME"], ds["SCHEMA_NAME"], ds["TABLE_NAME"], ds["CUSTOM_SQL"]
        is_query = (ds["DATASET_TYPE"] or "TABLE").upper() == "QUERY" or (csql and not tbl)

        # ── Resolve source; sample large tables, materialize views/queries once ──
        total_rows, size_gb, is_view, comments = None, None, False, {}
        if not is_query:
            src = f"{q_ident(db)}.{q_ident(sch)}.{q_ident(tbl)}"
            meta = session.sql(f"SELECT TABLE_TYPE, ROW_COUNT, BYTES FROM {q_ident(db)}.INFORMATION_SCHEMA.TABLES "
                               f"WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?", params=[sch, tbl]).collect()
            if not meta:
                raise ValueError(f"{src} not found or not accessible")
            is_view = meta[0]["TABLE_TYPE"] == "VIEW"
            total_rows = meta[0]["ROW_COUNT"]
            size_gb = round(float(meta[0]["BYTES"]) / 1024 ** 3, 4) if meta[0]["BYTES"] is not None else None
            for r in session.sql(f"SELECT COLUMN_NAME, COMMENT FROM {q_ident(db)}.INFORMATION_SCHEMA.COLUMNS "
                                 f"WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?", params=[sch, tbl]).collect():
                comments[r["COLUMN_NAME"]] = r["COMMENT"]
            base_sql = f"SELECT * FROM {src}"
        else:
            validate_custom_sql(csql)
            base_sql = f"SELECT * FROM ({csql})"

        sample_n = int(P_SAMPLE_ROWS or 0)
        if is_view or is_query or total_rows is None:
            total_rows = session.sql(f"SELECT COUNT(*) AS N FROM ({base_sql})").collect()[0]["N"]
        is_sampled = bool(sample_n and total_rows > sample_n)
        if is_view or is_query or is_sampled:
            temp_tbl = f"{fw}.{q_ident('TMP_PROFILE_' + run_id[:12])}"
            sample_clause = f" SAMPLE ({sample_n} ROWS)" if is_sampled else ""
            session.sql(f"CREATE TEMPORARY TABLE {temp_tbl} AS SELECT * FROM ({base_sql}){sample_clause}").collect()
            src = temp_tbl
        profiled_rows = session.sql(f"SELECT COUNT(*) AS N FROM {src}").collect()[0]["N"] if (is_sampled or temp_tbl) else total_rows
        if not profiled_rows:
            audit(step, "SKIPPED", "Empty dataset")
            return {"status": "SKIPPED", "reason": "Empty dataset", "run_id": run_id}

        cols = [r for r in session.sql(f"DESCRIBE TABLE {src}").collect() if r["name"].upper() not in EXCLUDE_COLUMNS]
        audit(step, "SUCCESS", f"source={src} rows={total_rows} profiled={profiled_rows} sampled={is_sampled}")

        # ── Column aggregates in batches, submitted asynchronously ──
        step = "COLUMN_STATS"
        wh = session.get_current_warehouse()
        size = None
        if wh:
            r = session.sql(f"SHOW WAREHOUSES LIKE '{wh.strip(chr(34))}'").collect()
            size = r[0]["size"] if r else None
        batch_size, max_async = WH_SIZE_CONFIG.get(size, DEFAULT_BATCH)

        def col_exprs(i, c):
            qc, t = q_ident(c["name"]), c["type"].upper()
            e = [f"COUNT({qc}) AS C{i}_NN", f"COUNT(DISTINCT {qc}) AS C{i}_DC"]
            is_num = any(x in t for x in NUMERIC_TYPES)
            is_str = any(x in t for x in ("VARCHAR", "TEXT", "STRING", "CHAR"))
            if not is_str and "VARIANT" not in t and "OBJECT" not in t and "ARRAY" not in t:
                e += [f"MIN({qc})::VARCHAR AS C{i}_MIN", f"MAX({qc})::VARCHAR AS C{i}_MAX"]
            if is_num:
                d = f"{qc}::DOUBLE"
                e += [f"STDDEV({d}) AS C{i}_SD"] + [f"APPROX_PERCENTILE({d}, {p / 100}) AS C{i}_P{p}" for p in (5, 25, 50, 75, 95)]
                e += [f"COUNT_IF({qc} = 0) AS C{i}_Z", f"COUNT_IF({qc} < 0) AS C{i}_NEG"]
            if is_str:
                e += [f"AVG(LENGTH({qc})) AS C{i}_AL", f"MIN(LENGTH({qc})) AS C{i}_MINL", f"MAX(LENGTH({qc})) AS C{i}_MAXL",
                      f"COUNT_IF({qc} IS NOT NULL AND TRY_TO_DATE({qc}) IS NULL) AS C{i}_ID",
                      f"COUNT_IF(TRY_TO_DOUBLE({qc}) IS NOT NULL) AS C{i}_NT",
                      f"COUNT_IF(REGEXP_LIKE({qc}, '^[^@\\\\s]+@[^@\\\\s]+\\\\.[^@\\\\s]+$')) AS C{i}_EM"]
            return e

        jobs = []
        for start in range(0, len(cols), batch_size):
            exprs = [x for i in range(start, min(start + batch_size, len(cols))) for x in col_exprs(i, cols[i])]
            jobs.append(session.sql(f"SELECT {', '.join(exprs)} FROM {src}").collect_nowait())
            if len(jobs) >= max_async:
                for j in jobs[-max_async:]:
                    j.result()  # throttle; results are cached on the job
        agg = {}
        for j in jobs:
            agg.update({k.upper(): v for k, v in j.result()[0].as_dict().items()})
        dup_row = session.sql(f"SELECT COUNT(*) - APPROX_COUNT_DISTINCT(HASH(*)) AS D FROM {src}").collect()[0]["D"]
        samples = session.sql(f"SELECT * FROM {src} SAMPLE (5 ROWS)").collect()

        # ── Top values for low-cardinality columns (needed for value-set rules) ──
        stats = []
        top_jobs = {}
        for i, c in enumerate(cols):
            nn, dc = agg.get(f"C{i}_NN") or 0, agg.get(f"C{i}_DC") or 0
            is_pii = bool(PII_NAME_RE.search(c["name"])) or (agg.get(f"C{i}_EM") or 0) > 0.5 * max(nn, 1)
            if 0 < dc <= TOP_VALUES_MAX_DISTINCT and not is_pii:
                qc = q_ident(c["name"])
                top_jobs[i] = session.sql(
                    f"SELECT OBJECT_AGG(V, N::VARIANT) AS TV FROM (SELECT {qc}::VARCHAR AS V, COUNT(*) AS N FROM {src} "
                    f"WHERE {qc} IS NOT NULL GROUP BY 1 ORDER BY 2 DESC LIMIT 20)").collect_nowait()
            stats.append((i, c, nn, dc, is_pii))

        rows = []
        for i, c, nn, dc, is_pii in stats:
            g = lambda k: agg.get(f"C{i}_{k}")
            missing = profiled_rows - nn
            miss_pct = 100.0 * missing / profiled_rows
            dist_pct = 100.0 * dc / profiled_rows
            is_unique = nn > 0 and dc == nn and missing == 0
            grp = column_group(c["type"], c["name"], dc, nn)
            top = json.loads(top_jobs[i].result()[0]["TV"]) if i in top_jobs and top_jobs[i].result()[0]["TV"] else None
            first = ["***"] * min(5, len(samples)) if is_pii else [str(s[c["name"]]) for s in samples if s[c["name"]] is not None][:5]
            alerts = []
            if nn == 0:
                alerts.append("100% missing")
            elif missing:
                alerts.append(f"{missing} ({miss_pct:.1f}%) missing")
            if is_unique:
                alerts.append("unique")
            if dc == 1 and nn:
                alerts.append("constant value")
            if not is_unique and dist_pct >= 99.5 and nn > 1:
                alerts.append(f"{dist_pct:.1f}% distinct")
            if grp == "TEXT" and dist_pct > 50 and dc > 10:
                alerts.append(f"high cardinality ({dc})")
            if g("Z"):
                alerts.append(f"{g('Z')} ({100.0 * g('Z') / profiled_rows:.1f}%) zeros")
            if g("NEG"):
                alerts.append(f"{g('NEG')} negatives")
            if is_pii:
                alerts.append("possible PII - samples masked")
            rows.append({
                "RUN_ID": run_id, "DATASET_ID": ds_id, "COLUMN_ID": i + 1, "COLUMN_NAME": c["name"],
                "DATA_TYPE": c["type"], "COLUMN_GROUP": grp, "COLUMN_COMMENT": comments.get(c["name"]), "IS_PII": is_pii,
                "COLUMN_TOTAL_COUNT": profiled_rows, "COLUMN_NON_NULL_COUNT": nn, "COLUMN_MISSING_COUNT": missing,
                "COLUMN_MISSING_PERCENTAGE": round(miss_pct, 4), "COLUMN_DISTINCT_COUNT": dc,
                "COLUMN_DISTINCT_PERCENTAGE": round(dist_pct, 4), "COLUMN_IS_UNIQUE": is_unique,
                "COLUMN_MIN_VALUE": None if is_pii else g("MIN"), "COLUMN_MAX_VALUE": None if is_pii else g("MAX"),
                "COLUMN_STD_DEV": g("SD"), "COLUMN_PERCENTILE_5": g("P5"), "COLUMN_PERCENTILE_25": g("P25"),
                "COLUMN_PERCENTILE_50": g("P50"), "COLUMN_PERCENTILE_75": g("P75"), "COLUMN_PERCENTILE_95": g("P95"),
                "COLUMN_ZERO_COUNT": g("Z"), "COLUMN_NEGATIVE_COUNT": g("NEG"),
                "COLUMN_AVG_LENGTH": float(g("AL")) if g("AL") is not None else None,
                "COLUMN_MIN_LENGTH": g("MINL"), "COLUMN_MAX_LENGTH": g("MAXL"),
                "COLUMN_INVALID_DATE_COUNT": g("ID"), "COLUMN_NUMERIC_TEXT_COUNT": g("NT"),
                "COLUMN_EMAIL_LIKE_COUNT": g("EM"), "COLUMN_TOP_VALUES": top, "COLUMN_FIRST_FEW_ROWS": first,
                "COLUMN_ALERT": "; ".join(alerts) or None,
            })
        audit(step, "SUCCESS", f"{len(rows)} columns profiled in {len(jobs)} batch(es)")

        # ── Write results (append only; JSON payload bound as a parameter) ──
        step = "WRITE_RESULTS"
        col_list = list(rows[0].keys())
        variant_cols = {"COLUMN_TOP_VALUES", "COLUMN_FIRST_FEW_ROWS"}
        sel = ", ".join(f"f.value:{c}" if c in variant_cols else f"f.value:{c}::{'VARCHAR' if c in ('RUN_ID','COLUMN_NAME','DATA_TYPE','COLUMN_GROUP','COLUMN_COMMENT','COLUMN_MIN_VALUE','COLUMN_MAX_VALUE','COLUMN_ALERT') else ('BOOLEAN' if c in ('IS_PII','COLUMN_IS_UNIQUE') else 'FLOAT')}"
                        for c in col_list)
        session.sql(f"INSERT INTO {fw}.PROFILER_ATTRIBUTE_STATS ({', '.join(col_list)}) "
                    f"SELECT {sel} FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?))) f",
                    params=[json.dumps(rows, default=str)]).collect()
        total_missing = sum(r["COLUMN_MISSING_COUNT"] for r in rows)
        cells = profiled_rows * len(rows)
        session.sql(
            f"INSERT INTO {fw}.PROFILER_DATASET_STATS (RUN_ID, DATASET_ID, DATASET_NAME, DATABASE_NAME, SCHEMA_NAME, "
            f"TABLE_NAME, CUSTOM_SQL, DATASET_DESCRIPTION, TOTAL_ROWS, PROFILED_ROWS, IS_SAMPLED, TOTAL_COLUMNS, "
            f"TABLE_SIZE_GB, MISSING_VALUES_COUNT, NULL_PERCENT, DUPLICATE_COUNT) "
            f"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            params=[run_id, ds_id, ds["DATASET_NAME"], db, sch, tbl, csql, ds["DATASET_DESCRIPTION"], total_rows,
                    profiled_rows, is_sampled, len(rows), size_gb, total_missing,
                    round(100.0 * total_missing / cells, 4) if cells else 0, max(0, dup_row or 0)]).collect()
        audit(step, "SUCCESS", "Profile stored")
        return {"status": "SUCCESS", "run_id": run_id, "columns": len(rows), "total_rows": total_rows,
                "profiled_rows": profiled_rows, "sampled": is_sampled}
    except Exception as e:
        audit(step, "FAILURE", "".join(traceback.format_exception(e))[-4000:])
        return {"status": "ERROR", "step": step, "error": str(e)[:1000], "run_id": run_id}
    finally:
        if temp_tbl:
            try:
                session.sql(f"DROP TABLE IF EXISTS {temp_tbl}").collect()
            except Exception:
                pass
$$;
