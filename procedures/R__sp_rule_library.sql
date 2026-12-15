-- Rule library: save rules as reusable templates, reuse a rule set or another dataset's rules on a target
-- dataset (placeholders resolved, columns mapped, validated, dry-run), and sync linked rules on template edits.
--   CALL SP_RULE_LIBRARY('SAVE_TEMPLATES', {'rule_config_ids': [..], 'rule_set_name': '..', 'description': '..'});
--   CALL SP_RULE_LIBRARY('REUSE', {'source_type': 'RULE_SET'|'DATASET', 'source_id': n, 'target_dataset_id': n,
--                                  'column_map': {'ORIG': 'TARGET'}, 'skip': ['key'], 'link': TRUE, 'apply': FALSE});
--   CALL SP_RULE_LIBRARY('UPDATE_TEMPLATE', {'template_id': n, 'severity': '..', 'kwargs_template': {..}, 'description': '..'});
--   CALL SP_RULE_LIBRARY('SYNC', {'template_id': n});
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
CREATE OR REPLACE PROCEDURE SP_RULE_LIBRARY("P_ACTION" VARCHAR, "P_ARGS" OBJECT)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json
import re

PASS_RATE_WARN = 90.0
DRY_RUN_SAMPLE = 100000
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_$]*$")
COL_RE = re.compile(r"\{\{COL:([^}]+)\}\}")
SRC_COL_RE = re.compile(r"\{\{SRC_COL:([^}]+)\}\}")
RECON_EXP = "expect_table_row_count_to_equal_other_table"
NUMERIC_EXPS = {"expect_column_values_to_be_between", "expect_column_min_to_be_between", "expect_column_max_to_be_between",
                "expect_column_mean_to_be_between", "expect_column_median_to_be_between", "expect_column_sum_to_be_between",
                "expect_column_stdev_to_be_between", "expect_column_value_z_scores_to_be_less_than"}
TEXT_EXPS = {"expect_column_value_lengths_to_be_between", "expect_column_value_lengths_to_equal",
             "expect_column_values_to_match_regex", "expect_column_values_to_not_match_regex",
             "expect_column_values_to_match_regex_list", "expect_column_values_to_not_match_regex_list"}
TEMPORAL_EXPS = {"expect_column_values_to_be_recent"}
# kwargs keys whose values name columns of the dataset itself vs. of the recon source table
SOURCE_COL_KEYS = {"core_insert_date_col"}
RECON_SOURCE_KEYS = {"source_database": "{{SOURCE_DATABASE}}", "source_schema": "{{SOURCE_SCHEMA}}",
                     "source_table": "{{SOURCE_TABLE}}"}


def q_ident(name):
    return '"' + str(name).strip('"').replace('"', '""') + '"'


def type_family(t):
    t = (t or "").upper()
    if any(x in t for x in ("NUMBER", "DECIMAL", "INT", "FLOAT", "DOUBLE", "REAL", "LONG", "FIXED")):
        return "NUMERIC"
    if any(x in t for x in ("DATE", "TIME")):
        return "TEMPORAL"
    if "BOOL" in t:
        return "BOOLEAN"
    return "TEXT"


def is_col_key(k):
    k = k.lower()
    return k in ("column", "column_a", "column_b", "column_list", "column_set") or k.endswith("_col") \
        or k.endswith("_cols") or k.endswith("_columns") or k == "partition_keys"


def main(session, P_ACTION, P_ARGS):
    args = P_ARGS if isinstance(P_ARGS, dict) else json.loads(P_ARGS or "{}")
    cfg = session.sql("SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM DQ_FRAMEWORK.METADATA.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()
    fw = f"{q_ident(cfg[0]['DQ_DB_NAME'])}.{q_ident(cfg[0]['DQ_SCHEMA_NAME'])}" if cfg else '"DQ_FRAMEWORK"."METADATA"'

    # ── shared lookups ──
    def dataset(ds_id):
        r = session.sql(f"SELECT DATASET_ID, DATASET_NAME, DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, CUSTOM_SQL, "
                        f"PRIMARY_KEY_COLUMNS FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?", params=[int(ds_id)]).collect()
        if not r:
            raise ValueError(f"Dataset {ds_id} not found")
        d = r[0].as_dict()
        d["is_table"] = (d["DATASET_TYPE"] or "TABLE").upper() != "QUERY" and bool(d["TABLE_NAME"])
        d["src"] = (f"{q_ident(d['DATABASE_NAME'])}.{q_ident(d['SCHEMA_NAME'])}.{q_ident(d['TABLE_NAME'])}"
                    if d["is_table"] else f"({d['CUSTOM_SQL']})")
        return d

    def columns_of(src):
        """{UPPER name: (name, type family)} for any table or query, via a zero-row select."""
        return {f.name.strip('"').upper(): (f.name.strip('"'), type_family(str(f.datatype)))
                for f in session.sql(f"SELECT * FROM {src} LIMIT 0").schema.fields}

    _catalog = {}

    def catalog():
        if not _catalog:
            for r in session.sql(
                    f"SELECT m.EXPECTATION_ID, m.VALIDATION_NAME, m.DIMENSION, a.ARGUMENT_NAME, a.IS_MANDATORY "
                    f"FROM {fw}.DQ_EXPECTATION_MASTER m "
                    f"JOIN {fw}.DQ_EXPECTATION_HANDLER_MAPPING h ON UPPER(h.EXPECTATION_TYPE) = UPPER(m.VALIDATION_NAME) AND h.IS_ACTIVE "
                    f"LEFT JOIN {fw}.DQ_EXPECTATION_ARGUMENTS a ON a.EXPECTATION_ID = m.EXPECTATION_ID").collect():
                e = _catalog.setdefault(r["VALIDATION_NAME"].lower(), {"id": r["EXPECTATION_ID"], "dimension": r["DIMENSION"],
                                                                        "mandatory": set()})
                if r["ARGUMENT_NAME"] and r["IS_MANDATORY"]:
                    e["mandatory"].add(r["ARGUMENT_NAME"])
        return _catalog

    # ── templatize: turn a concrete rule into placeholders ──
    def templatize(rule, ds):
        cols = columns_of(ds["src"])
        kw = json.loads(rule["KWARGS"]) if isinstance(rule["KWARGS"], str) and rule["KWARGS"] else (rule["KWARGS"] or {})
        exp = (rule["EXPECTATION_NAME"] or "").lower()
        col_types = {}
        is_recon = exp == RECON_EXP and kw.get("source_table")
        src_cols = {}
        if is_recon:
            src_cols = columns_of(f"{q_ident(kw.get('source_database') or ds['DATABASE_NAME'])}."
                                  f"{q_ident(kw['source_schema'])}.{q_ident(kw['source_table'])}")

        def col_ph(name):
            u = str(name).upper()
            if u in cols:
                col_types[u] = cols[u][1]
                return "{{COL:" + u + "}}"
            return name

        out = {}
        for k, v in kw.items():
            if is_recon and k in RECON_SOURCE_KEYS:
                out[k] = RECON_SOURCE_KEYS[k]
            elif is_recon and k == "partition_keys":
                out[k] = "{{RECON_KEYS}}"
            elif is_recon and k == "business_id_cols":
                out[k] = "{{RECON_BUSINESS_ID}}"
            elif is_recon and k in SOURCE_COL_KEYS and isinstance(v, str):
                out[k] = "{{SRC_COL:" + v.upper() + "}}" if v.upper() in src_cols else v
            elif is_col_key(k) and isinstance(v, str):
                out[k] = col_ph(v)
            elif is_col_key(k) and isinstance(v, list):
                out[k] = [col_ph(x) if isinstance(x, str) else x for x in v]
            elif isinstance(v, str) and ds["is_table"] and v.upper() in (ds["DATABASE_NAME"].upper(), ds["SCHEMA_NAME"].upper(),
                                                                        ds["TABLE_NAME"].upper()):
                out[k] = {ds["DATABASE_NAME"].upper(): "{{DATABASE}}", ds["SCHEMA_NAME"].upper(): "{{SCHEMA}}",
                          ds["TABLE_NAME"].upper(): "{{TABLE}}"}[v.upper()]
            else:
                out[k] = v
        col_t = None
        if rule["COLUMN_NAME"]:
            col_t = ",".join(col_ph(c.strip()) for c in str(rule["COLUMN_NAME"]).split(","))
        return {"kwargs": out, "col_types": col_types}, col_t

    # ── recon source detection on the target (same heuristic as the recommender, schema-only) ──
    def detect_recon_source(ds, tcols):
        if not ds["is_table"]:
            return None
        flag = next((n for u, (n, f) in tcols.items() if re.search(r"(ACTIVE|CURRENT|FLAG)", u)), None)
        conf_upd = next((n for u, (n, f) in tcols.items() if f == "TEMPORAL" and re.search(r"UPDATE|MODIFIED", u)), None)
        meta = {"INSERT_DATE_TIME", "UPDATE_DATE_TIME", (flag or "").upper()}
        tgt = {u for u, (n, f) in tcols.items() if f != "TEMPORAL" and not u.endswith("_SK")} - meta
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
        if not best:
            return None
        _, s_sch, s_tbl, overlap, sdates = best
        keys = [tcols[u][0] for u in tcols if u in overlap]
        return {"schema": s_sch, "table": s_tbl, "keys": keys, "flag": flag, "conf_upd": conf_upd,
                "business_id": next((k for k in keys if k.upper().endswith("_ID")), keys[0]),
                "src_cols": set(json.loads(json.dumps(list(overlap)))) | set(sdates),
                "src_dates": sdates}

    # ── resolve a template against a target dataset ──
    def auto_map(orig, ftype, tcols, ds):
        """Same name first; then, for identifier-like columns only, an entity-prefix swap
        (CUSTOMER_MDM_ID -> PRODUCT_MDM_ID) of the same type family. Generic names (…_NAME, …_DATE) are never guessed."""
        if orig in tcols:
            return tcols[orig][0], "same name"
        if "_" in orig and re.search(r"_(ID|KEY|CODE|SK)$", orig):
            suffix = orig.split("_", 1)[1]
            hits = [n for u, (n, f) in tcols.items() if u.split("_", 1)[-1] == suffix and (not ftype or f == ftype)]
            if len(hits) == 1:
                return hits[0], f"matched by suffix _{suffix}"
        pk = [c.strip().upper() for c in (ds["PRIMARY_KEY_COLUMNS"] or "").split(",") if c.strip()]
        if orig.endswith("_ID") and len(pk) == 1 and pk[0] in tcols:
            return tcols[pk[0]][0], "dataset primary key"
        return None, None

    def resolve(tmpl, ds, column_map, recon_cache):
        tcols = columns_of(ds["src"])
        meta = json.loads(tmpl["KWARGS_TEMPLATE"]) if isinstance(tmpl["KWARGS_TEMPLATE"], str) else tmpl["KWARGS_TEMPLATE"]
        kw_t, col_types = meta.get("kwargs", {}), meta.get("col_types", {})
        exp = (tmpl["EXPECTATION_NAME"] or "").lower()
        msgs, unmapped, used_map, candidates = [], [], {}, {}
        text = json.dumps(kw_t) + "\n" + (tmpl["COLUMN_TEMPLATE"] or "")

        # column placeholders
        for orig in sorted(set(COL_RE.findall(text))):
            ftype = col_types.get(orig)
            tgt = column_map.get(orig)
            how = "mapped"
            if tgt:
                if tgt.upper() not in tcols:
                    msgs.append(f"mapped column {tgt} not in target")
                    tgt = None
            else:
                tgt, how = auto_map(orig, ftype, tcols, ds)
            if tgt:
                used_map[orig] = tgt
                if how != "same name":
                    msgs.append(f"{orig} -> {tgt} ({how})")
            else:
                unmapped.append(orig)
                candidates[orig] = [n for u, (n, f) in tcols.items() if not ftype or f == ftype]

        # recon source placeholders
        recon = None
        if any(p in text for p in ("{{SOURCE_", "{{RECON_", "{{SRC_COL:")):
            if ds["DATASET_ID"] not in recon_cache:
                recon_cache[ds["DATASET_ID"]] = detect_recon_source(ds, tcols)
            recon = recon_cache[ds["DATASET_ID"]]
            if not recon:
                unmapped.append("RECON_SOURCE")
                msgs.append("no matching source (CORE) table found for this dataset")

        def sub(v):
            if isinstance(v, list):
                return [sub(x) for x in v]
            if not isinstance(v, str):
                return v
            if v == "{{RECON_KEYS}}":
                return recon["keys"] if recon else v
            if v == "{{RECON_BUSINESS_ID}}":
                return [recon["business_id"]] if recon else v
            m = SRC_COL_RE.fullmatch(v)
            if m:
                if not recon:
                    return v
                if m.group(1) in recon["src_cols"]:
                    return m.group(1)
                alt = next((d for d in recon["src_dates"] if re.search(r"INSERT|LOAD|CREATE", d)), None)
                if alt:
                    msgs.append(f"source column {m.group(1)} -> {alt}")
                    return alt
                unmapped.append("SRC:" + m.group(1))
                return v
            v = COL_RE.sub(lambda mm: used_map.get(mm.group(1), mm.group(0)), v)
            reps = {"{{DATABASE}}": ds["DATABASE_NAME"], "{{SCHEMA}}": ds["SCHEMA_NAME"], "{{TABLE}}": ds["TABLE_NAME"],
                    "{{SOURCE_DATABASE}}": ds["DATABASE_NAME"],
                    "{{SOURCE_SCHEMA}}": recon["schema"] if recon else None,
                    "{{SOURCE_TABLE}}": recon["table"] if recon else None}
            for ph, val in reps.items():
                if ph in v and val:
                    v = v.replace(ph, val)
            return v

        kw = {k: sub(v) for k, v in kw_t.items()}
        # SCD2 template on an SCD1 target (no active flag column): adapt instead of failing
        if exp == RECON_EXP and recon is not None:
            if kw.get("active_flag_col") and str(kw["active_flag_col"]).upper() not in tcols:
                if recon["flag"]:
                    kw["active_flag_col"] = recon["flag"]
                    unmapped[:] = [u for u in unmapped if not re.search(r"ACTIVE|FLAG|CURRENT", u)]
                else:
                    for k in ("active_flag_col", "active_value", "inactive_value"):
                        kw.pop(k, None)
                    kw["scd_type"] = 1
                    unmapped[:] = [u for u in unmapped if not re.search(r"ACTIVE|FLAG|CURRENT", u)]
                    msgs.append("adapted to SCD1 (target has no active-flag column)")
            if kw.get("conformed_update_date_col") and str(kw["conformed_update_date_col"]).upper() not in tcols \
                    and recon["conf_upd"]:
                orig = COL_RE.fullmatch(str(kw_t.get("conformed_update_date_col", "")))
                kw["conformed_update_date_col"] = recon["conf_upd"]
                if orig:
                    unmapped[:] = [u for u in unmapped if u != orig.group(1)]
            msgs.append(f"source -> {ds['DATABASE_NAME']}.{recon['schema']}.{recon['table']}")
        col = sub(tmpl["COLUMN_TEMPLATE"]) if tmpl["COLUMN_TEMPLATE"] else None
        candidates = {k: v for k, v in candidates.items() if k in unmapped}
        return {"kwargs": kw, "column": col, "unmapped": unmapped, "candidates": candidates, "msgs": msgs,
                "column_map": used_map, "tcols": tcols}

    def pass_rate(exp, col, kw, src):
        qc = q_ident(col) if col and "," not in col else None
        sample = f"(SELECT * FROM {src} SAMPLE ({DRY_RUN_SAMPLE} ROWS))"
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
            "expect_column_values_to_not_match_regex": lambda: (f"COUNT_IF(REGEXP_LIKE({qc}::VARCHAR, ?))", [kw["regex"]]),
        }.get(exp)
        if fail_sql and qc:
            expr, params = fail_sql()
            r = session.sql(f"SELECT COUNT(*) AS N, {expr} AS F FROM {sample}", params=params).collect()[0]
            return round(100.0 * (r["N"] - r["F"]) / r["N"], 2) if r["N"] else None
        return None

    def validate(tmpl, res, ds, existing):
        exp = (tmpl["EXPECTATION_NAME"] or "").lower()
        e = catalog().get(exp)
        msgs = list(res["msgs"])
        if res["unmapped"]:
            return "NEEDS_MAPPING", msgs + [f"no target column for {', '.join(res['unmapped'])}"], None
        if not e:
            return "INVALID", msgs + ["expectation has no active handler"], None
        kw, col = res["kwargs"], res["column"]
        for k, v in kw.items():
            vals = v if isinstance(v, list) else [v]
            if is_col_key(k):
                for c in vals:
                    if isinstance(c, str) and (not IDENT_RE.match(c) or "{{" in c):
                        return "INVALID", msgs + [f"bad column reference {c}"], None
        missing = sorted(m for m in e["mandatory"] if kw.get(m) in (None, "", []))
        if missing:
            return "INVALID", msgs + [f"missing {', '.join(missing)}"], None
        fam = res["tcols"].get((col or "").upper(), (None, None))[1] if col and "," not in col else None
        need = "NUMERIC" if exp in NUMERIC_EXPS else "TEXT" if exp in TEXT_EXPS else "TEMPORAL" if exp in TEMPORAL_EXPS else None
        if need and fam and fam != need and not (need == "TEXT" and fam in ("TEXT",)):
            return "INVALID", msgs + [f"{col} is {fam.lower()}, this check needs a {need.lower()} column"], None
        key = (e["id"], (col or "").upper(), json.dumps(kw, sort_keys=True) if not col else "")
        if key in existing:
            return "DUPLICATE", msgs + ["same rule already on this dataset"], None
        status, rate = "VALID", None
        try:
            rate = pass_rate(exp, col, kw, ds["src"])
        except Exception as ex:
            msgs.append(f"dry run failed: {str(ex)[:150]}")
        if rate is not None and rate < PASS_RATE_WARN:
            status = "WARN"
            msgs.append(f"only {rate}% of current rows pass")
        if exp == RECON_EXP:
            msgs.append("recon result available after the first run")
        return status, msgs, rate

    def existing_keys(ds_id):
        out = set()
        for r in session.sql(f"SELECT EXPECTATION_ID, COLUMN_NAME, KWARGS FROM {fw}.DQ_RULE_CONFIG "
                             f"WHERE DATASET_ID = ? AND IS_ACTIVE", params=[int(ds_id)]).collect():
            try:
                kw = json.loads(r["KWARGS"]) if r["KWARGS"] else {}
            except Exception:
                kw = {}
            col = (r["COLUMN_NAME"] or "").upper()
            out.add((r["EXPECTATION_ID"], col, json.dumps(kw, sort_keys=True) if not col else ""))
        return out

    def next_rule_id():
        return int(session.sql(f"SELECT COALESCE(MAX(RULE_CONFIG_ID), 0) + 1 AS N FROM {fw}.DQ_RULE_CONFIG").collect()[0]["N"])

    # ── actions ──
    action = (P_ACTION or "").upper()

    if action == "SAVE_TEMPLATES":
        ids = [int(x) for x in args.get("rule_config_ids") or []]
        if not ids:
            return {"status": "ERROR", "error": "rule_config_ids is required"}
        rules = [r.as_dict() for r in session.sql(
            f"SELECT * FROM {fw}.DQ_RULE_CONFIG WHERE ARRAY_CONTAINS(RULE_CONFIG_ID::VARIANT, PARSE_JSON(?))",
            params=[json.dumps(ids)]).collect()]
        set_id = None
        if args.get("rule_set_name"):
            ex = session.sql(f"SELECT RULE_SET_ID FROM {fw}.DQ_RULE_SET WHERE RULE_SET_NAME = ?",
                             params=[args["rule_set_name"]]).collect()
            if ex:
                set_id = ex[0]["RULE_SET_ID"]
            else:
                session.sql(f"INSERT INTO {fw}.DQ_RULE_SET (RULE_SET_NAME, DESCRIPTION) VALUES (?, ?)",
                            params=[args["rule_set_name"], args.get("description")]).collect()
                set_id = session.sql(f"SELECT MAX(RULE_SET_ID) AS ID FROM {fw}.DQ_RULE_SET WHERE RULE_SET_NAME = ?",
                                     params=[args["rule_set_name"]]).collect()[0]["ID"]
        created = []
        ds_cache = {}
        for r in rules:
            ds = ds_cache.setdefault(r["DATASET_ID"], dataset(r["DATASET_ID"]))
            meta, col_t = templatize(r, ds)
            name = f"{r['EXPECTATION_NAME']}" + (f" on {r['COLUMN_NAME']}" if r["COLUMN_NAME"] else "")
            session.sql(f"INSERT INTO {fw}.DQ_RULE_TEMPLATE (TEMPLATE_NAME, EXPECTATION_ID, EXPECTATION_NAME, CHECK_TYPE, "
                        f"DIMENSION, SEVERITY, COLUMN_TEMPLATE, KWARGS_TEMPLATE, RULE_DESCRIPTION, SOURCE_RULE_CONFIG_ID) "
                        f"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        params=[name, r["EXPECTATION_ID"], r["EXPECTATION_NAME"], r["CHECK_TYPE"], r["DIMENSION"],
                                r["SEVERITY"], col_t, json.dumps(meta), r["RULE_DESCRIPTION"], r["RULE_CONFIG_ID"]]).collect()
            tid = session.sql(f"SELECT MAX(TEMPLATE_ID) AS ID FROM {fw}.DQ_RULE_TEMPLATE WHERE SOURCE_RULE_CONFIG_ID = ?",
                              params=[r["RULE_CONFIG_ID"]]).collect()[0]["ID"]
            identity = {c: c for c in meta["col_types"]}
            session.sql(f"UPDATE {fw}.DQ_RULE_CONFIG SET TEMPLATE_ID = ?, TEMPLATE_VERSION = 1, IS_OVERRIDDEN = FALSE, "
                        f"COLUMN_MAP = ? WHERE RULE_CONFIG_ID = ? AND TEMPLATE_ID IS NULL",
                        params=[tid, json.dumps(identity), r["RULE_CONFIG_ID"]]).collect()
            if set_id:
                session.sql(f"MERGE INTO {fw}.DQ_RULE_SET_MEMBER t USING (SELECT ? AS S, ? AS T) s "
                            f"ON t.RULE_SET_ID = s.S AND t.TEMPLATE_ID = s.T "
                            f"WHEN NOT MATCHED THEN INSERT (RULE_SET_ID, TEMPLATE_ID) VALUES (s.S, s.T)",
                            params=[set_id, tid]).collect()
            created.append({"template_id": tid, "rule_config_id": r["RULE_CONFIG_ID"], "name": name})
        return {"status": "SUCCESS", "rule_set_id": set_id, "templates": created}

    if action == "REUSE":
        tgt = dataset(args["target_dataset_id"])
        column_map = {str(k).upper(): v for k, v in (args.get("column_map") or {}).items() if v}
        skip = set(str(s) for s in (args.get("skip") or []))
        link, do_apply = bool(args.get("link", True)), bool(args.get("apply", False))
        stype = (args.get("source_type") or "RULE_SET").upper()
        items = []   # (key, template-like dict, template_id or None)
        if stype == "RULE_SET":
            for t in session.sql(f"SELECT t.* FROM {fw}.DQ_RULE_TEMPLATE t JOIN {fw}.DQ_RULE_SET_MEMBER m "
                                 f"ON m.TEMPLATE_ID = t.TEMPLATE_ID WHERE m.RULE_SET_ID = ? AND t.IS_ACTIVE "
                                 f"ORDER BY t.TEMPLATE_ID", params=[int(args["source_id"])]).collect():
                t = t.as_dict()
                items.append((f"T{t['TEMPLATE_ID']}", t, t["TEMPLATE_ID"]))
        else:
            src_ds = dataset(args["source_id"])
            for r in session.sql(f"SELECT * FROM {fw}.DQ_RULE_CONFIG WHERE DATASET_ID = ? AND IS_ACTIVE "
                                 f"ORDER BY RULE_CONFIG_ID", params=[src_ds["DATASET_ID"]]).collect():
                r = r.as_dict()
                if link and r.get("TEMPLATE_ID"):
                    t = session.sql(f"SELECT * FROM {fw}.DQ_RULE_TEMPLATE WHERE TEMPLATE_ID = ?",
                                    params=[r["TEMPLATE_ID"]]).collect()
                    if t:
                        items.append((f"R{r['RULE_CONFIG_ID']}", t[0].as_dict(), r["TEMPLATE_ID"]))
                        continue
                meta, col_t = templatize(r, src_ds)
                items.append((f"R{r['RULE_CONFIG_ID']}", {
                    "EXPECTATION_ID": r["EXPECTATION_ID"], "EXPECTATION_NAME": r["EXPECTATION_NAME"],
                    "CHECK_TYPE": r["CHECK_TYPE"], "DIMENSION": r["DIMENSION"], "SEVERITY": r["SEVERITY"],
                    "COLUMN_TEMPLATE": col_t, "KWARGS_TEMPLATE": json.dumps(meta),
                    "RULE_DESCRIPTION": r["RULE_DESCRIPTION"], "VERSION": None}, None))
        existing = existing_keys(tgt["DATASET_ID"])
        recon_cache, preview, applied = {}, [], 0
        for key, t, tid in items:
            row = {"key": key, "template_id": tid, "expectation": t["EXPECTATION_NAME"], "severity": t["SEVERITY"]}
            if key in skip:
                preview.append({**row, "status": "SKIPPED", "messages": ["skipped by user"]})
                continue
            try:
                res = resolve(t, tgt, column_map, recon_cache)
                status, msgs, rate = validate(t, res, tgt, existing)
            except Exception as ex:
                preview.append({**row, "status": "INVALID", "messages": [str(ex)[:300]]})
                continue
            row.update({"column": res["column"], "kwargs": res["kwargs"], "status": status, "messages": msgs,
                        "pass_rate": rate, "unmapped": res["unmapped"], "candidates": res["candidates"],
                        "column_map": res["column_map"]})
            if do_apply and status in ("VALID", "WARN"):
                nid = next_rule_id()
                ct = (t["CHECK_TYPE"] or t["EXPECTATION_NAME"] or "").upper()
                session.sql(
                    f"INSERT INTO {fw}.DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, "
                    f"EXPECTATION_TYPE, CHECK_TYPE, KWARGS, DIMENSION, COLUMN_NAME, RULE_DESCRIPTION, SEVERITY, IS_ACTIVE, "
                    f"CREATED_BY, CREATED_TIMESTAMP, TEMPLATE_ID, TEMPLATE_VERSION, IS_OVERRIDDEN, COLUMN_MAP) "
                    f"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, TRUE, CURRENT_USER(), CURRENT_TIMESTAMP(), "
                    f"TRY_TO_NUMBER(?), TRY_TO_NUMBER(?), FALSE, ?)",
                    params=[nid, t["EXPECTATION_ID"], tgt["DATASET_ID"], (t["EXPECTATION_NAME"] or "").upper(), ct, ct,
                            json.dumps(res["kwargs"]), t["DIMENSION"], res["column"], t["RULE_DESCRIPTION"], t["SEVERITY"],
                            str(tid) if (link and tid) else "", str(t.get("VERSION") or "") if (link and tid) else "",
                            json.dumps(res["column_map"])]).collect()
                row["rule_config_id"] = nid
                existing.add((t["EXPECTATION_ID"], (res["column"] or "").upper(),
                              json.dumps(res["kwargs"], sort_keys=True) if not res["column"] else ""))
                applied += 1
            preview.append(row)
        counts = {}
        for p in preview:
            counts[p["status"]] = counts.get(p["status"], 0) + 1
        return {"status": "SUCCESS", "applied": applied, "counts": counts, "target_dataset": tgt["DATASET_NAME"],
                "rules": preview}

    if action in ("UPDATE_TEMPLATE", "SYNC"):
        tid = int(args["template_id"])
        if action == "UPDATE_TEMPLATE":
            t = session.sql(f"SELECT * FROM {fw}.DQ_RULE_TEMPLATE WHERE TEMPLATE_ID = ?", params=[tid]).collect()
            if not t:
                return {"status": "ERROR", "error": f"template {tid} not found"}
            t = t[0].as_dict()
            meta = json.loads(t["KWARGS_TEMPLATE"])
            if args.get("kwargs_template") is not None:
                kt = args["kwargs_template"]
                meta["kwargs"] = kt if isinstance(kt, dict) else json.loads(kt)
            session.sql(f"UPDATE {fw}.DQ_RULE_TEMPLATE SET SEVERITY = COALESCE(?, SEVERITY), "
                        f"RULE_DESCRIPTION = COALESCE(?, RULE_DESCRIPTION), KWARGS_TEMPLATE = ?, VERSION = VERSION + 1, "
                        f"UPDATED_TIMESTAMP = CURRENT_TIMESTAMP() WHERE TEMPLATE_ID = ?",
                        params=[args.get("severity"), args.get("description"), json.dumps(meta), tid]).collect()
        t = session.sql(f"SELECT * FROM {fw}.DQ_RULE_TEMPLATE WHERE TEMPLATE_ID = ?", params=[tid]).collect()[0].as_dict()
        report, recon_cache = [], {}
        for r in session.sql(f"SELECT RULE_CONFIG_ID, DATASET_ID, IS_OVERRIDDEN, COLUMN_MAP FROM {fw}.DQ_RULE_CONFIG "
                             f"WHERE TEMPLATE_ID = ?", params=[tid]).collect():
            item = {"rule_config_id": r["RULE_CONFIG_ID"], "dataset_id": r["DATASET_ID"]}
            if r["IS_OVERRIDDEN"]:
                report.append({**item, "status": "SKIPPED", "reason": "overridden locally"})
                continue
            try:
                ds = dataset(r["DATASET_ID"])
                cmap = {k.upper(): v for k, v in json.loads(r["COLUMN_MAP"] or "{}").items()}
                res = resolve(t, ds, cmap, recon_cache)
                if res["unmapped"]:
                    report.append({**item, "status": "SKIPPED", "reason": f"column missing: {', '.join(res['unmapped'])}"})
                    continue
                session.sql(f"UPDATE {fw}.DQ_RULE_CONFIG SET KWARGS = ?, COLUMN_NAME = ?, SEVERITY = ?, DIMENSION = ?, "
                            f"RULE_DESCRIPTION = ?, TEMPLATE_VERSION = ?, UPDATED_AT = CURRENT_TIMESTAMP() "
                            f"WHERE RULE_CONFIG_ID = ?",
                            params=[json.dumps(res["kwargs"]), res["column"], t["SEVERITY"], t["DIMENSION"],
                                    t["RULE_DESCRIPTION"], t["VERSION"], r["RULE_CONFIG_ID"]]).collect()
                report.append({**item, "status": "UPDATED", "dataset": ds["DATASET_NAME"]})
            except Exception as ex:
                report.append({**item, "status": "ERROR", "reason": str(ex)[:300]})
        return {"status": "SUCCESS", "template_id": tid, "version": t["VERSION"], "rules": report}

    return {"status": "ERROR", "error": f"unknown action {P_ACTION}"}
$$;
