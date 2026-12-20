-- DQ check engine (V1.10): one procedure for the 41 expectations that used to have a handler each.
--   SP_DQ_CHECK_ENGINE(RULES ARRAY) -> {"codes": {"<rule_config_id>": <code>, ...}}
-- All rules in a call share one source (same dataset, same incremental window). Kinds of builder:
--   row        failure condition per row         -> COUNT_IF(<fail>) in the shared scan, mostly decides pass/fail
--   aggregate  metric expressions (AVG, MIN, ...) -> added to the SAME scan, evaluated in Python
--   two-pass   z-score: mean/stddev from the scan, then one extra scan shared by all z-score rules
--   schema     column list from the zero-row DESCRIBE the engine runs anyway -> no data scan
--   ref        referential integrity: one LEFT JOIN count per rule against the parent table, then row capture
-- Builders reproduce the old handlers' conditions and pass/fail rules (see README, Check engine).
-- Outputs per rule are unchanged: DQ_RULE_RESULTS row, DQ_FAILED_ROW_KEYS (dataset primary key) and failed rows in
-- DQ_ERRORS.<DATASET>_DQ_FAILURE via SP_CAPTURE_FAILED_ROWS (ERROR_FLAG / failed_row_count honoured).
-- Audit steps are buffered and written with one insert. A rule whose condition fails to compile is marked ERROR
-- on its own; the other rules still run.
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE PROCEDURE SP_DQ_CHECK_ENGINE("RULES" ARRAY)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import datetime
import json
import re

PROC = "SP_DQ_CHECK_ENGINE"
MAX_RULES_PER_SCAN = 50
TEXT_TYPES = ("VARCHAR", "TEXT", "STRING", "CHAR")


# ----------------------------------------------------------------------------------------------------------------
# SQL helpers. Identifiers are always quoted; literals are escaped (backslash first, then quote), the same escaping
# the old handlers used for regex patterns and set values.
# ----------------------------------------------------------------------------------------------------------------
def q(name):
    return '"' + str(name).replace('"', '""') + '"'


def lit(value):
    return "'" + str(value).replace("\\", "\\\\").replace("'", "''") + "'"


def num(value, name):
    try:
        return repr(float(value))
    except (TypeError, ValueError):
        raise ValueError(f"{name} must be a number, got {value!r}")


def as_list(value, name):
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            value = [v.strip() for v in value.split(",") if v.strip()]
    if not isinstance(value, list) or not value:
        raise ValueError(f"{name} must be a non-empty list")
    return value


def blank(c):
    """NULL or blank after trimming (the old handlers' "missing" test)."""
    return f"({c} IS NULL OR TRIM({c}::STRING) = '')"


def not_blank(c):
    return f"({c} IS NOT NULL AND TRIM({c}::STRING) <> '')"


def numeric(c, types, col):
    """Numeric expression for a column: text columns are parsed (non-numbers become NULL), numbers used as is."""
    t = types.get(str(col).upper(), "")
    return f"TRY_TO_DOUBLE({c}::STRING)" if t.startswith(TEXT_TYPES) else f"{c}::FLOAT"


def column_of(rule, kw):
    col = kw.get("column") or rule.get("COLUMN_NAME")
    if not col:
        raise ValueError("column is required")
    return col


# ----------------------------------------------------------------------------------------------------------------
# Builders: expectation -> spec
#   fail     row fails the rule (counted as UNEXPECTED_COUNT)
#   missing  row is "missing" (MISSING_COUNT); None = 0
#   total    population expression (default COUNT(*))
#   base     percent denominator: "total" (default) or "nonmissing" (total - missing)
#   value    column whose failing values are summarised in PARTIAL_UNEXPECTED_COUNTS (single-column rules)
# ----------------------------------------------------------------------------------------------------------------
def b_not_null(rule, kw, types):
    c = q(column_of(rule, kw))
    return {"fail": f"({c} IS NULL OR TRIM({c}) = '')", "missing": None, "value": None}


def b_null(rule, kw, types):
    c = q(column_of(rule, kw))
    return {"fail": f"{c} IS NOT NULL AND TRIM(COALESCE({c}::STRING, '')) != ''", "missing": None, "value": c}


def _set_sql(kw):
    return ", ".join(lit(v) for v in as_list(kw.get("value_set"), "value_set"))


def b_in_set(rule, kw, types):
    c = q(column_of(rule, kw))
    v = f"TRIM(CAST({c} AS VARCHAR))"
    return {"fail": f"{c} IS NOT NULL AND {v} != '' AND {v} NOT IN ({_set_sql(kw)})",
            "missing": f"({c} IS NULL OR {v} = '')", "value": c}


def b_not_in_set(rule, kw, types):
    c = q(column_of(rule, kw))
    return {"fail": f"{c} IS NOT NULL AND CAST({c} AS VARCHAR) IN ({_set_sql(kw)})",
            "missing": f"({c} IS NULL OR TRIM(CAST({c} AS VARCHAR)) = '')", "value": c}


def b_between(rule, kw, types):
    col = column_of(rule, kw)
    c = q(col)
    if kw.get("min_value") is None or kw.get("max_value") is None:
        raise ValueError("min_value and max_value are required")
    e = numeric(c, types, col)
    lo = "<=" if kw.get("strict_min") in (True, "true", "TRUE") else "<"
    hi = ">=" if kw.get("strict_max") in (True, "true", "TRUE") else ">"
    return {"fail": f"(({e} IS NOT NULL) AND (TRIM(COALESCE({c}::STRING, '')) != '') AND "
                    f"(({e} {lo} {num(kw['min_value'], 'min_value')}) OR ({e} {hi} {num(kw['max_value'], 'max_value')})))",
            "missing": f"({c} IS NULL OR TRIM(COALESCE({c}::STRING, '')) = '')", "value": c}


def b_length_between(rule, kw, types):
    c = q(column_of(rule, kw))
    lo = int(kw["min_value"]) if kw.get("min_value") is not None else 0
    hi = int(kw["max_value"]) if kw.get("max_value") is not None else 9999999
    return {"fail": f"{not_blank(c)} AND (LEN({c}) < {lo} OR LEN({c}) > {hi})", "missing": blank(c), "value": c}


def b_length_equal(rule, kw, types):
    c = q(column_of(rule, kw))
    if kw.get("value") is None:
        raise ValueError("value is required")
    return {"fail": f"{c} IS NOT NULL AND LENGTH({c}) != {int(kw['value'])}", "missing": blank(c), "value": c}


def _regex(kw, key="regex"):
    if not kw.get(key):
        raise ValueError(f"{key} is required")
    return lit(kw[key])


def b_regex(rule, kw, types):
    c = q(column_of(rule, kw))
    v = f"TRIM(CAST({c} AS VARCHAR))"
    return {"fail": f"{c} IS NULL OR {v} = '' OR NOT REGEXP_LIKE({v}, {_regex(kw)})",
            "missing": f"({c} IS NULL OR {v} = '')", "value": c}


def b_not_regex(rule, kw, types):
    c = q(column_of(rule, kw))
    v = f"TRIM(CAST({c} AS VARCHAR))"
    return {"fail": f"{c} IS NOT NULL AND {v} <> '' AND REGEXP_LIKE({v}, {_regex(kw)})",
            "missing": f"({c} IS NULL OR {v} = '')", "value": c}


def _regex_list(c, kw):
    match_on = str(kw.get("match_on") or "ANY").upper()
    if match_on not in ("ANY", "ALL"):
        raise ValueError("match_on must be 'any' or 'all'")
    parts = [f"REGEXP_LIKE(CAST({c} AS VARCHAR), {lit(r)})" for r in as_list(kw.get("regex_list"), "regex_list")]
    return (" OR " if match_on == "ANY" else " AND ").join(parts)


def b_regex_list(rule, kw, types):
    c = q(column_of(rule, kw))
    return {"fail": f"{c} IS NOT NULL AND NOT ({_regex_list(c, kw)})", "missing": blank(c), "value": c}


def b_not_regex_list(rule, kw, types):
    c = q(column_of(rule, kw))
    return {"fail": f"{c} IS NOT NULL AND ({_regex_list(c, kw)})", "missing": blank(c), "value": c}


def _pair(kw):
    a, b = kw.get("column_A"), kw.get("column_B")
    if (not a or not b) and isinstance(kw.get("column_list"), list) and len(kw["column_list"]) >= 2:
        a, b = a or kw["column_list"][0], b or kw["column_list"][1]
    if not a or not b:
        raise ValueError("column_A and column_B are required")
    return a, b


def _ignore_upper(a, b, mode, default):
    mode = str(mode or default).upper()
    if mode == "NEITHER":
        return "FALSE"
    if mode == "EITHER_VALUE_IS_MISSING":
        return f"({a} IS NULL OR {b} IS NULL)"
    return f"({a} IS NULL AND {b} IS NULL)"


def b_pair_equal(rule, kw, types):
    ca, cb = (q(x) for x in _pair(kw))
    ign = _ignore_upper(ca, cb, kw.get("ignore_row_if"), "BOTH_VALUES_ARE_MISSING")
    return {"fail": f"({ca} IS DISTINCT FROM {cb}) AND NOT ({ign})", "missing": ign, "value": None}


def b_pair_a_gt_b(rule, kw, types):
    a, b = _pair(kw)
    ca, cb = q(a), q(b)
    mode = str(kw.get("ignore_row_if") or "neither").lower()
    if mode in ("either_value_is_missing", "any_value_is_missing"):
        ign = f" AND NOT ({ca} IS NULL OR {cb} IS NULL) "
    elif mode in ("both_values_are_missing", "all_values_are_missing"):
        ign = f" AND NOT ({ca} IS NULL AND {cb} IS NULL) "
    else:
        ign = ""
    op = ">=" if kw.get("or_equal") in (True, "true", "TRUE") else ">"
    ea, eb = numeric(ca, types, a), numeric(cb, types, b)
    return {"fail": f"(({ca} IS NOT NULL AND {cb} IS NOT NULL) AND NOT ({ea} {op} {eb})){ign}",
            "missing": f"({ca} IS NULL OR {cb} IS NULL) {ign}", "base": "nonmissing", "value": None}


def b_pair_in_set(rule, kw, types):
    ca, cb = (q(x) for x in _pair(kw))
    pairs = as_list(kw.get("value_pairs_set"), "value_pairs_set")
    parts = []
    for p in pairs:
        if not isinstance(p, list) or len(p) != 2:
            raise ValueError("value_pairs_set must be a list of [a, b] pairs")
        parts.append(f"({ca} IS NOT DISTINCT FROM {lit(p[0])} AND {cb} IS NOT DISTINCT FROM {lit(p[1])})")
    ign = _ignore_upper(ca, cb, kw.get("ignore_row_if"), "BOTH_VALUES_ARE_MISSING")
    return {"fail": f"NOT ({ign}) AND NOT ({' OR '.join(parts)})", "missing": ign,
            "total": f"COUNT_IF(NOT ({ign}))", "value": None}


def b_multicolumn_sum(rule, kw, types):
    cols = [str(c) for c in as_list(kw.get("column_list"), "column_list")]
    if kw.get("sum_total") is None:
        raise ValueError("sum_total is required")
    sum_expr = " + ".join(f"COALESCE({numeric(q(c), types, c)}, 0)" for c in cols)
    any_null = " OR ".join(f"({q(c)} IS NULL)" for c in cols)
    all_null = " AND ".join(f"({q(c)} IS NULL)" for c in cols)
    mode = str(kw.get("ignore_row_if") or "neither").lower()
    if mode in ("any_value_is_missing", "either_value_is_missing"):
        ign = f" AND NOT ({any_null}) "
    elif mode in ("all_values_are_missing", "both_values_are_missing"):
        ign = f" AND NOT ({all_null}) "
    else:
        ign = ""
    return {"fail": f" ABS(({sum_expr}) - {num(kw['sum_total'], 'sum_total')}) > 0.0001 {ign}",
            "missing": f"({any_null})", "value": None}


def b_unique_within_record(rule, kw, types):
    cols = [q(c) for c in as_list(kw.get("column_list"), "column_list")]
    mode = str(kw.get("ignore_row_if") or "NEVER").upper()
    nulls = [f"{c} IS NULL" for c in cols]
    ign = {"ANY_VALUE_IS_MISSING": " OR ".join(nulls), "ALL_VALUES_ARE_MISSING": " AND ".join(nulls)}.get(mode, "FALSE")
    return {"fail": f"NOT ({ign}) AND (ARRAY_SIZE(ARRAY_DISTINCT(ARRAY_CONSTRUCT({', '.join(cols)}))) < {len(cols)})",
            "missing": f"({ign})", "total": f"COUNT_IF(NOT ({ign}))", "value": None, "default_limit": 20}


def b_in_given_format(rule, kw, types):
    c = q(column_of(rule, kw))
    fmt = kw.get("format") or kw.get("date_format")
    if not fmt:
        raise ValueError("format is required (Snowflake format, e.g. YYYY-MM-DD)")
    return {"fail": f"{not_blank(c)} AND TRY_TO_TIMESTAMP(TRIM({c}::STRING), {lit(fmt)}) IS NULL",
            "missing": blank(c), "value": c}


# ----------------------------------------------------------------------------------------------------------------
# Referential integrity (family E, kind "ref"). A subquery is not allowed inside COUNT_IF in the shared scan, so the
# counts come from one LEFT JOIN per rule; the row condition (NOT IN subquery) is only used in WHERE clauses for
# failed keys, failed rows and value counts, so capture works as for any row rule. NULL child values are missing,
# not failures. Parent argument names avoid "column" / "key": the drift check treats those as child columns.
# ----------------------------------------------------------------------------------------------------------------
def ident(name):
    """Typed-in identifier: double-quoted keeps its case, otherwise upper case (Snowflake resolution)."""
    n = str(name).strip()
    return n[1:-1] if len(n) > 1 and n.startswith('"') and n.endswith('"') else n.upper()


def parent_table(rule, kw):
    name = kw.get("parent_table")
    if not name or not str(name).strip():
        raise ValueError("parent_table is required")
    parts = [ident(p) for p in str(name).split(".")]
    if len(parts) > 3 or any(not p for p in parts):
        raise ValueError(f"parent_table must be TABLE, SCHEMA.TABLE or DB.SCHEMA.TABLE, got {name!r}")
    if len(parts) < 3:
        defaults = [rule.get("DATABASE_NAME"), rule.get("SCHEMA_NAME")]
        if any(not d for d in defaults[:3 - len(parts)]):
            raise ValueError("parent_table must be fully qualified for QUERY datasets")
        parts = defaults[:3 - len(parts)] + parts
    return ".".join(q(p) for p in parts)


def b_ref_integrity(rule, kw, types):
    c = q(column_of(rule, kw))
    field = kw.get("parent_field")
    if not field:
        raise ValueError("parent_field is required")
    pf = q(ident(field))
    where = f"{pf} IS NOT NULL"
    if kw.get("parent_filter") and str(kw["parent_filter"]).strip():
        where += f" AND ({kw['parent_filter']})"
    parent = f"SELECT {pf} FROM {parent_table(rule, kw)} WHERE {where}"
    return {"kind": "ref", "fail": f"({c} IS NOT NULL AND {c} NOT IN ({parent}))", "missing": f"({c} IS NULL)", "base": "nonmissing",
            "value": c, "col": c, "parent_sql": parent, "parent_name": str(kw.get("parent_table"))}


# ----------------------------------------------------------------------------------------------------------------
# Aggregate, two-pass and schema builders (families B, C, D)
#   aggregate: {"kind": "agg", "metrics": {key: sql}, "evaluate": fn(values) -> outcome}
#   followup:  optional fn(session, src) -> extra values (grouped queries: mode, distinct sets)
#   schema:    {"kind": "schema", "evaluate": fn(columns) -> outcome}; columns = [(name, type), ...] in order
#   outcome:   {"success", "observed", "total", "unexpected", "missing", "extra"}
# ----------------------------------------------------------------------------------------------------------------
def _flag(v):
    return v in (True, "true", "TRUE", "True", 1)


def _bound(kw, key):
    return None if kw.get(key) is None else float(kw[key])


def in_bounds(x, kw):
    """Old handlers: fail if x < min (or == min when strict_min), x > max (or == max when strict_max); NULL fails."""
    lo, hi = _bound(kw, "min_value"), _bound(kw, "max_value")
    if x is None:
        return False
    x = float(x)
    if lo is not None and (x < lo or (_flag(kw.get("strict_min")) and x == lo)):
        return False
    if hi is not None and (x > hi or (_flag(kw.get("strict_max")) and x == hi)):
        return False
    return True


def _need_bounds(kw):
    if kw.get("min_value") is None and kw.get("max_value") is None:
        raise ValueError("min_value or max_value is required")


def _metric(fn):
    def build(rule, kw, types):
        col = column_of(rule, kw)
        _need_bounds(kw)
        c = q(col)

        def evaluate(v):
            ok = in_bounds(v["X"], kw)
            return {"success": ok, "observed": v["X"], "total": v["T"], "unexpected": 0 if ok else 1, "missing": v["M"]}
        return {"kind": "agg", "evaluate": evaluate,
                "metrics": {"T": "COUNT(*)", "M": f"COUNT_IF({c} IS NULL)", "X": f"{fn}({numeric(c, types, col)})"}}
    return build


def b_unique_count(rule, kw, types):
    c = q(column_of(rule, kw))
    _need_bounds(kw)

    def evaluate(v):
        ok = in_bounds(v["X"] or 0, kw)
        return {"success": ok, "observed": int(v["X"] or 0), "total": v["T"], "unexpected": 0 if ok else 1, "missing": v["M"]}
    return {"kind": "agg", "evaluate": evaluate,
            "metrics": {"T": "COUNT(*)", "M": f"COUNT_IF({c} IS NULL)", "X": f"COUNT(DISTINCT {c})"}}


def b_prop_non_null(rule, kw, types):
    c = q(column_of(rule, kw))
    _need_bounds(kw)

    def evaluate(v):
        t, nn = int(v["T"] or 0), int(v["NN"] or 0)
        p = (nn / t) if t else 0.0
        ok = in_bounds(p, kw)
        return {"success": ok, "observed": p, "total": t, "unexpected": t - nn, "missing": t - nn}
    return {"kind": "agg", "evaluate": evaluate, "metrics": {"T": "COUNT(*)", "NN": f"COUNT_IF({c} IS NOT NULL)"}}


def b_prop_unique(rule, kw, types):
    c = q(column_of(rule, kw))
    _need_bounds(kw)

    def evaluate(v):
        nn, u = int(v["NN"] or 0), int(v["U"] or 0)
        p = (u / nn) if nn else 0.0
        ok = in_bounds(p, kw)
        return {"success": ok, "observed": p, "total": v["T"], "unexpected": 0 if ok else 1, "missing": int(v["T"] or 0) - nn}
    return {"kind": "agg", "evaluate": evaluate,
            "metrics": {"T": "COUNT(*)", "NN": f"COUNT({c})", "U": f"COUNT(DISTINCT {c})"}}


def _value_set_json(kw):
    return json.dumps(as_list(kw.get("value_set"), "value_set"))


def b_most_common(rule, kw, types):
    c = q(column_of(rule, kw))
    vs = _value_set_json(kw)
    ties_ok = _flag(kw.get("ties_okay"))

    def followup(session, src):
        row = session.sql(
            f"WITH C AS (SELECT {c} AS V, COUNT(*) AS N FROM {src} GROUP BY 1 HAVING V IS NOT NULL), "
            f"M AS (SELECT ARRAY_AGG(V) WITHIN GROUP (ORDER BY V) AS MODES FROM C WHERE N = (SELECT MAX(N) FROM C)) "
            f"SELECT MODES, ARRAY_SIZE(COALESCE(MODES, [])) AS NM, "
            f"ARRAY_SIZE(ARRAY_EXCEPT(COALESCE(MODES, []), PARSE_JSON(?)::ARRAY)) AS NOT_IN, "
            f"ARRAY_SIZE(ARRAY_INTERSECTION(COALESCE(MODES, []), PARSE_JSON(?)::ARRAY)) AS IN_SET FROM M",
            params=[vs, vs]).collect()[0]
        return {"MODES": json.loads(row["MODES"]) if row["MODES"] else [], "NM": int(row["NM"] or 0),
                "NOT_IN": int(row["NOT_IN"] or 0), "IN_SET": int(row["IN_SET"] or 0)}

    def evaluate(v):
        if v["NM"] == 0:
            ok = False
        else:
            ok = (v["IN_SET"] > 0) if ties_ok else (v["NOT_IN"] == 0)
        return {"success": ok, "observed": v["MODES"][:1000], "total": v["T"], "unexpected": 0 if ok else 1, "missing": 0}
    return {"kind": "agg", "metrics": {"T": "COUNT(*)"}, "followup": followup, "evaluate": evaluate}


def _distinct_set(mode):
    """mode: 'in' (no extra values), 'contain' (no missing values), 'equal' (neither)."""
    def build(rule, kw, types):
        c = q(column_of(rule, kw))
        vs = _value_set_json(kw)

        def followup(session, src):
            row = session.sql(
                f"WITH D AS (SELECT ARRAY_AGG(V) WITHIN GROUP (ORDER BY V) AS ARR, SUM(N) AS NN FROM "
                f"(SELECT {c} AS V, COUNT(*) AS N FROM {src} WHERE {c} IS NOT NULL GROUP BY 1)) "
                f"SELECT ARR, NN, ARRAY_EXCEPT(PARSE_JSON(?)::ARRAY, COALESCE(ARR, [])) AS MISSING_VALUES, "
                f"ARRAY_EXCEPT(COALESCE(ARR, []), PARSE_JSON(?)::ARRAY) AS EXTRA_VALUES FROM D",
                params=[vs, vs]).collect()[0]
            load = lambda x: json.loads(x) if x else []
            return {"ARR": load(row["ARR"]), "NN": int(row["NN"] or 0),
                    "MISSING_VALUES": load(row["MISSING_VALUES"]), "EXTRA_VALUES": load(row["EXTRA_VALUES"])}

        def evaluate(v):
            miss, extra = v["MISSING_VALUES"], v["EXTRA_VALUES"]
            ok = {"in": not extra, "contain": not miss, "equal": not miss and not extra}[mode]
            bad = {"in": extra, "contain": miss, "equal": miss + extra}[mode]
            return {"success": ok, "observed": v["ARR"][:1000], "total": v["NN"], "unexpected": len(bad), "missing": 0,
                    "extra": {"missing_values": miss[:1000], "unexpected_values": extra[:1000]}}
        return {"kind": "agg", "metrics": {}, "followup": followup, "evaluate": evaluate}
    return build


def b_zscore(rule, kw, types):
    col = column_of(rule, kw)
    c = q(col)
    if kw.get("threshold") is None:
        raise ValueError("threshold is required")
    thr = num(kw["threshold"], "threshold")
    e = numeric(c, types, col)

    def second_pass(v):
        mean, sd = v["MEAN"], v["SD"]
        if sd is None or float(sd) == 0:
            return None    # constant or empty column: the old handler passes without a second query
        z = f"(({e} - {repr(float(mean))}) / {repr(float(sd))})"
        cond = f"ABS({z}) < {thr}" if _flag(kw.get("double_sided")) else f"{z} < {thr}"
        return {"total": f"COUNT_IF({c} IS NOT NULL)", "fail": f"{c} IS NOT NULL AND NOT ({cond})",
                "missing": f"{c} IS NOT NULL AND {e} IS NULL", "value": c}
    return {"kind": "two_pass", "metrics": {"MEAN": f"AVG({e})", "SD": f"STDDEV_SAMP({e})"},
            "second_pass": second_pass, "default_limit": 20}


_TS_UNITS = {"SECOND", "SECONDS", "MINUTE", "MINUTES", "HOUR", "HOURS", "DAY", "DAYS", "WEEK", "WEEKS",
             "MONTH", "MONTHS", "YEAR", "YEARS"}


def b_freshness(rule, kw, types):
    c = q(column_of(rule, kw))
    unit = str(kw.get("freshness_threshold_unit") or "").upper()
    if unit not in _TS_UNITS:
        raise ValueError(f"freshness_threshold_unit must be one of {sorted(_TS_UNITS)}")
    amount = int(kw.get("freshness_threshold_value"))
    tz = lit(kw.get("timezone") or "UTC")
    threshold = (f"CONVERT_TIMEZONE('UTC', {tz}, TIMESTAMPADD({unit.rstrip('S')}, -{amount}, "
                 f"CONVERT_TIMEZONE({tz}, 'UTC', CURRENT_TIMESTAMP())))::TIMESTAMP_LTZ")

    def evaluate(v):
        fresh = v["RECENT"] is not None and v["IS_FRESH"] is True
        return {"success": fresh, "observed": str(v["RECENT"]) if v["RECENT"] is not None else None,
                "total": v["T"], "unexpected": 0 if fresh else int(v["T"] or 0), "missing": 0,
                "extra": {"threshold_timestamp": str(v["THRESHOLD"])}}
    return {"kind": "agg", "evaluate": evaluate,
            "metrics": {"T": "COUNT(*)", "RECENT": f"MAX({c})::TIMESTAMP_LTZ", "THRESHOLD": threshold,
                        "IS_FRESH": f"MAX({c})::TIMESTAMP_LTZ > {threshold}"}}


_NUM_T = ("NUMBER", "INT", "INTEGER", "FLOAT", "DECIMAL", "DOUBLE")
_DT_T = ("DATE", "TIMESTAMP", "TIMESTAMP_NTZ", "TIMESTAMP_LTZ", "TIMESTAMP_TZ", "TIME")
_STR_T = ("VARCHAR", "STRING", "TEXT", "CHAR")


def b_data_type(rule, kw, types):
    """Old handler's compatibility matrix: same family passes, unsupported conversions fail every row,
    otherwise a row fails when its value does not convert (TRY_CAST on the text form)."""
    col = column_of(rule, kw)
    c = q(col)
    expected = str(kw.get("type_") or kw.get("type") or "").upper().strip()
    if not re.fullmatch(r"[A-Z_]+(\(\s*\d+\s*(,\s*\d+\s*)?\))?", expected):
        raise ValueError("type_ must be a Snowflake type name, e.g. NUMBER, DATE, VARCHAR(10)")
    actual = types.get(str(col).upper(), "")
    base = actual.split("(")[0]
    exp_base = expected.split("(")[0]
    is_num = actual.startswith(("NUMBER", "INT", "FLOAT", "DECIMAL", "DOUBLE"))
    is_dt = actual.startswith(("DATE", "TIMESTAMP", "TIME"))
    is_bool = base == "BOOLEAN"
    spec = {"missing": blank(c), "value": c}
    if actual and (expected in actual or (base and base in expected)):
        spec["fail"] = "FALSE"
    elif (is_num and exp_base in _STR_T) or (is_dt and exp_base in _STR_T) or (is_bool and exp_base in _STR_T):
        spec["fail"] = "FALSE"
    elif (is_num and (exp_base in _DT_T or exp_base == "BOOLEAN")) or (is_dt and (exp_base in _NUM_T or exp_base == "BOOLEAN")) \
            or (is_bool and (exp_base in _NUM_T or exp_base in _DT_T)):
        spec["fail"] = "TRUE"     # conversion not supported: every row fails, as before
    else:
        spec["fail"] = f"{not_blank(c)} AND TRY_CAST({c}::STRING AS {expected}) IS NULL"
    return spec


def b_row_count_between(rule, kw, types):
    _need_bounds(kw)

    def evaluate(v):
        ok = in_bounds(v["T"], kw)
        return {"success": ok, "observed": int(v["T"] or 0), "total": v["T"], "unexpected": 0 if ok else 1, "missing": 0}
    return {"kind": "agg", "metrics": {"T": "COUNT(*)"}, "evaluate": evaluate}


def b_row_count_equal(rule, kw, types):
    if kw.get("value") is None:
        raise ValueError("value is required")
    expected = float(kw["value"])

    def evaluate(v):
        ok = float(v["T"] or 0) == expected
        return {"success": ok, "observed": int(v["T"] or 0), "total": v["T"], "unexpected": 0 if ok else 1, "missing": 0}
    return {"kind": "agg", "metrics": {"T": "COUNT(*)"}, "evaluate": evaluate}


def _schema(fn):
    def build(rule, kw, types):
        return {"kind": "schema", "evaluate": fn(rule, kw)}
    return build


def s_column_exists(rule, kw):
    col = kw.get("column")
    if not col:
        raise ValueError("column is required")
    idx = None if kw.get("column_index") is None else int(kw["column_index"])

    def evaluate(cols):
        found = next((i for i, (n, _) in enumerate(cols) if n.upper() == str(col).upper()), None)
        ok = found is not None and (idx is None or found == idx)
        return {"success": ok, "observed": found, "total": 1, "unexpected": 0 if ok else 1, "missing": 0}
    return evaluate


def s_column_count_between(rule, kw):
    _need_bounds(kw)

    def evaluate(cols):
        ok = in_bounds(len(cols), kw)
        return {"success": ok, "observed": len(cols), "total": len(cols), "unexpected": 0 if ok else 1, "missing": 0}
    return evaluate


def s_column_count_equal(rule, kw):
    if kw.get("value") is None:
        raise ValueError("value is required")

    def evaluate(cols):
        ok = len(cols) == float(kw["value"])
        return {"success": ok, "observed": len(cols), "total": len(cols), "unexpected": 0 if ok else 1, "missing": 0}
    return evaluate


def s_columns_match_set(rule, kw):
    raw = kw.get("column_set")
    if isinstance(raw, str):
        raw = json.loads(raw.replace("'", '"'))
    if not isinstance(raw, list):
        raise ValueError('column_set must be a list, e.g. ["COL1", "COL2", "CS:CaseSensitiveCol"]')
    exact = kw.get("exact_match") is None or _flag(kw.get("exact_match"))
    cs = [str(v).strip()[3:] for v in raw if str(v).strip().startswith("CS:")]
    ci = [str(v).strip().upper() for v in raw if not str(v).strip().startswith("CS:")]

    def evaluate(cols):
        actual = [n.strip() for n, _ in cols]
        upper = [n.upper() for n in actual]
        missing = [c for c in cs if c not in actual] + [c for c in ci if c not in upper]
        expected_upper = [c.upper() for c in cs] + ci
        unexpected = [c for c in upper if c not in expected_upper]
        ok = not missing and (not exact or not unexpected)
        return {"success": ok, "observed": actual, "total": len(cs) + len(ci), "unexpected": len(missing) + len(unexpected),
                "missing": 0, "extra": {"missing_columns": missing, "unexpected_columns": unexpected}}
    return evaluate


def s_columns_match_list(rule, kw):
    expected = as_list(kw.get("column_list"), "column_list")

    def evaluate(cols):
        actual = [n for n, _ in cols]
        mismatches = []
        for i in range(max(len(expected), len(actual))):
            e = str(expected[i]) if i < len(expected) else None
            a = actual[i] if i < len(actual) else None
            if e != a:
                mismatches.append({"Expected Column Position": i + 1, "Expected": e, "Found": a})
        return {"success": not mismatches, "observed": actual, "total": len(expected), "unexpected": len(mismatches),
                "missing": 0, "extra": {"mismatches": mismatches[:200]}}
    return evaluate


BUILDERS = {
    # row (family A)
    "expect_column_values_to_not_be_null": b_not_null,
    "expect_column_values_to_be_null": b_null,
    "expect_column_values_to_be_in_set": b_in_set,
    "expect_column_values_to_not_be_in_set": b_not_in_set,
    "expect_column_values_to_be_between": b_between,
    "expect_column_value_lengths_to_be_between": b_length_between,
    "expect_column_value_lengths_to_equal": b_length_equal,
    "expect_column_values_to_match_regex": b_regex,
    "expect_column_values_to_not_match_regex": b_not_regex,
    "expect_column_values_to_match_like_pattern_list": b_regex_list,
    "expect_column_values_to_not_match_regex_list": b_not_regex_list,
    "expect_column_pair_values_to_be_equal": b_pair_equal,
    "expect_column_pair_values_a_to_be_greater_than_b": b_pair_a_gt_b,
    "expect_column_pair_values_to_be_in_set": b_pair_in_set,
    "expect_multicolumn_sum_to_equal": b_multicolumn_sum,
    "expect_select_column_values_to_be_unique_within_record": b_unique_within_record,
    "expect_column_values_to_be_in_given_format": b_in_given_format,
    "expect_column_values_to_be_of_type": b_data_type,
    # aggregate (family B)
    "expect_column_min_to_be_between": _metric("MIN"),
    "expect_column_max_to_be_between": _metric("MAX"),
    "expect_column_mean_to_be_between": _metric("AVG"),
    "expect_column_median_to_be_between": _metric("MEDIAN"),
    "expect_column_stdev_to_be_between": _metric("STDDEV"),
    "expect_column_sum_to_be_between": _metric("SUM"),
    "expect_column_unique_value_count_to_be_between": b_unique_count,
    "expect_column_proportion_of_non_null_value_to_be_between": b_prop_non_null,
    "expect_column_proportion_of_unique_values_to_be_between": b_prop_unique,
    "expect_column_most_common_value_to_be_in_set": b_most_common,
    "expect_column_distinct_values_to_be_in_set": _distinct_set("in"),
    "expect_column_distinct_values_to_contain_set": _distinct_set("contain"),
    "expect_column_distinct_values_to_equal_set": _distinct_set("equal"),
    "expect_column_value_z_scores_to_be_less_than": b_zscore,
    "expect_column_values_to_be_recent": b_freshness,
    # table (family C)
    "expect_table_row_count_to_be_between": b_row_count_between,
    "expect_table_row_count_to_equal": b_row_count_equal,
    # schema (family D)
    "expect_column_to_exist": _schema(s_column_exists),
    "expect_table_column_count_to_be_between": _schema(s_column_count_between),
    "expect_table_column_count_to_equal": _schema(s_column_count_equal),
    "expect_table_columns_to_match_set": _schema(s_columns_match_set),
    "expect_table_columns_to_match_ordered_list": _schema(s_columns_match_list),
    # referential integrity (family E)
    "expect_column_values_to_exist_in_parent_table": b_ref_integrity,
}


# ----------------------------------------------------------------------------------------------------------------
class Audit:
    """Buffers DQ_RULE_AUDIT_LOG rows; flush() writes them with one insert."""

    def __init__(self, session, fw):
        self.session, self.fw, self.rows = session, fw, []

    def add(self, run_id, rule_id, step, status, message=None, error=None, start=None):
        now = datetime.datetime.now()
        self.rows.append([run_id, rule_id, PROC, step, str(start or now), str(now), status,
                          None if message is None else str(message)[:4000], None if error is None else str(error)[:4000]])

    def flush(self):
        if not self.rows:
            return
        try:
            values = ", ".join(["(?, ?, ?, ?, ?, ?, ?, ?, ?)"] * len(self.rows))
            self.session.sql(
                f"INSERT INTO {self.fw}.DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, "
                f"START_TIMESTAMP, END_TIMESTAMP, STATUS, LOG_MESSAGE, ERROR_MESSAGE) "
                f"SELECT column1, column2, column3, column4, TRY_TO_TIMESTAMP_NTZ(column5), TRY_TO_TIMESTAMP_NTZ(column6), "
                f"column7, column8, column9 FROM VALUES {values}",
                params=[v for r in self.rows for v in r]).collect()
        except Exception as e:
            print(f"audit flush failed: {e}")
        self.rows = []


def _kwargs(rule):
    kw = rule.get("KWARGS")
    if isinstance(kw, str):
        kw = json.loads(kw) if kw.strip() else {}
    return kw if isinstance(kw, dict) else {}


def _value(v):
    """Snowpark row value -> JSON-friendly Python value."""
    if v is None or isinstance(v, (bool, int, float, str)):
        return v
    try:
        return float(v)
    except (TypeError, ValueError):
        return str(v)


def main(session, RULES):
    rules = [json.loads(r) if isinstance(r, str) else r for r in (RULES or [])]
    if not rules:
        return {"codes": {}}

    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME, SUCCESS_CODE, FAILED_CODE, EXECUTION_ERROR "
                      f"FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
    fw = f"{q(cfg['DQ_DB_NAME'])}.{q(cfg['DQ_SCHEMA_NAME'])}"
    ctx = {"session": session, "cfg": cfg, "fw": fw, "audit": Audit(session, fw), "codes": {},
           "ok": int(cfg["SUCCESS_CODE"]), "fail": int(cfg["FAILED_CODE"]), "err": int(cfg["EXECUTION_ERROR"]),
           "run_id": int(rules[0].get("DATASET_RUN_ID") or -1), "created": {}}
    try:
        _run(ctx, rules)
    except Exception as e:
        for r in rules:
            rid = int(r.get("RULE_CONFIG_ID") or -1)
            if str(rid) not in ctx["codes"]:
                ctx["codes"][str(rid)] = ctx["err"]
                ctx["audit"].add(ctx["run_id"], rid, "GLOBAL_EXCEPTION", "FAILED", error=f"{type(e).__name__}: {e}")
    ctx["audit"].flush()
    return {"codes": ctx["codes"]}


def _run(ctx, rules):
    session, fw, audit, run_id = ctx["session"], ctx["fw"], ctx["audit"], ctx["run_id"]
    first = rules[0]
    t0 = datetime.datetime.now()

    # Source: same for every rule in the call (the orchestrator groups by dataset and scope)
    if str(first.get("DATASET_TYPE") or "TABLE").upper() == "QUERY":
        base_src = f"({first['CUSTOM_SQL']}) AS custom_query_source"
    else:
        base_src = f"{q(first['DATABASE_NAME'])}.{q(first['SCHEMA_NAME'])}.{q(first['TABLE_NAME'])}"
    src = session.sql(f"SELECT {fw}.FN_DQ_WINDOW_SOURCE(?, PARSE_JSON(?)) AS S",
                      params=[base_src, json.dumps(first, default=str)]).collect()[0]["S"]
    windowed = src != base_src
    ctx["src"] = src

    # Columns in order, from a zero-row query (tables, views and QUERY datasets alike); also feeds schema checks
    job = session.sql(f"SELECT * FROM {src} LIMIT 0").collect_nowait()
    job.result()
    columns = [(str(r["name"]), str(r["type"]).upper()) for r in session.sql(f"DESCRIBE RESULT '{job.query_id}'").collect()]
    types = {n.upper(): t for n, t in columns}

    specs = []
    for r in rules:
        rid = int(r.get("RULE_CONFIG_ID") or -1)
        name = str(r.get("VALIDATION_NAME") or r.get("EXPECTATION_NAME") or "").lower()
        audit.add(run_id, rid, "RULE_PARSING", "COMPLETED",
                  ("Window " + str(r.get("INCR_COL")) + " > " + str(r.get("WINDOW_START") or "-") + " and <= "
                   + str(r.get("WINDOW_END"))) if windowed else "Full scope", start=t0)
        try:
            builder = BUILDERS.get(name)
            if builder is None:
                raise ValueError(f"no builder for {name}")
            kw = _kwargs(r)
            spec = builder(r, kw, types)
            spec.setdefault("kind", "row")
            spec.update(rule=r, rid=rid, kw=kw)
            specs.append(spec)
        except Exception as e:
            ctx["codes"][str(rid)] = ctx["err"]
            audit.add(run_id, rid, "RULE_PARSING", "FAILED", error=f"Invalid rule arguments: {e}", start=t0)

    # Schema rules: no data scan
    for s in [s for s in specs if s["kind"] == "schema"]:
        _outcome(ctx, s, lambda s=s: s["evaluate"](columns))

    # One scan for every row and aggregate rule (chunks of MAX_RULES_PER_SCAN); a broken rule is isolated
    scanned = []
    data_specs = [s for s in specs if s["kind"] not in ("schema", "ref")]
    for i in range(0, len(data_specs), MAX_RULES_PER_SCAN):
        scanned += _scan(ctx, data_specs[i:i + MAX_RULES_PER_SCAN])

    # Two-pass rules (z-score): build the row condition from the scanned stats, then one shared extra scan
    second = []
    for s in [s for s in scanned if s["kind"] == "two_pass"]:
        try:
            cond = s["second_pass"](s["values"])
        except Exception as e:
            ctx["codes"][str(s["rid"])] = ctx["err"]
            audit.add(run_id, s["rid"], "MAIN_QUERY", "FAILED", error=f"Second pass setup failed: {e}")
            continue
        if cond is None:
            _outcome(ctx, s, lambda: {"success": True, "observed": None, "total": 0, "unexpected": 0, "missing": 0,
                                      "extra": {"note": "column is constant or empty; z-score not computed"}})
        else:
            s.update(cond)
            s["kind"] = "row"
            s["stats"] = s["values"]
            second.append(s)
    for i in range(0, len(second), MAX_RULES_PER_SCAN):
        scanned += _scan(ctx, second[i:i + MAX_RULES_PER_SCAN])

    # Referential integrity: one LEFT JOIN count per rule, then finished like a row rule
    for s in [s for s in specs if s["kind"] == "ref"]:
        scanned += _scan_ref(ctx, s)

    pk_cols = _primary_key(session, fw, first)
    done = set()
    for s in scanned:
        if id(s) in done:      # z-score specs appear in both scans; finish them once
            continue
        done.add(id(s))
        if s["kind"] in ("row", "ref") and "n_total" in s:
            _finish_row(ctx, s, pk_cols)
        elif s["kind"] == "agg":
            def outcome(s=s):
                if s.get("followup"):
                    s["values"].update(s["followup"](session, src))
                return s["evaluate"](s["values"])
            _outcome(ctx, s, outcome)


def _select_for(specs):
    cols = []
    for n, s in enumerate(specs):
        if s["kind"] == "row":
            cols.append(f"{s.get('total') or 'COUNT(*)'} AS T{n}")
            cols.append(f"COUNT_IF({s['fail']}) AS U{n}")
            cols.append(f"COUNT_IF({s['missing']}) AS M{n}" if s.get("missing") else f"0 AS M{n}")
        else:
            for k, expr in s.get("metrics", {}).items():
                cols.append(f"{expr} AS A{n}_{k}")
    return ", ".join(cols)


def _scan(ctx, specs):
    session, src, audit, run_id = ctx["session"], ctx["src"], ctx["audit"], ctx["run_id"]
    if not specs:
        return []
    t0 = datetime.datetime.now()
    select = _select_for(specs)
    try:
        row = session.sql(f"SELECT {select} FROM {src}").collect()[0].as_dict() if select else {}
        for n, s in enumerate(specs):
            if s["kind"] == "row":
                s["n_total"], s["unexpected"], s["missing_count"] = int(row[f"T{n}"] or 0), int(row[f"U{n}"] or 0), int(row[f"M{n}"] or 0)
                msg = f"{s['unexpected']} of {s['n_total']} rows failed"
            else:
                s["values"] = {k: _value(row.get(f"A{n}_{k}")) for k in s.get("metrics", {})}
                msg = f"metrics {s['values']}"[:500]
            audit.add(run_id, s["rid"], "MAIN_QUERY", "COMPLETED", f"Scanned with {len(specs)} rule(s): {msg}", start=t0)
        return specs
    except Exception as e:
        if len(specs) == 1:
            s = specs[0]
            ctx["codes"][str(s["rid"])] = ctx["err"]
            audit.add(run_id, s["rid"], "MAIN_QUERY", "FAILED", error=f"Error in main query execution: {e}", start=t0)
            return []
        out = []
        for s in specs:
            out += _scan(ctx, [s])
        return out


def _scan_ref(ctx, s):
    session, src, audit, run_id = ctx["session"], ctx["src"], ctx["audit"], ctx["run_id"]
    t0 = datetime.datetime.now()
    c = s["col"]
    try:
        row = session.sql(
            f"SELECT COUNT(*) AS T, COUNT_IF(s.{c} IS NULL) AS M, COUNT_IF(s.{c} IS NOT NULL AND r.K IS NULL) AS U "
            f"FROM (SELECT * FROM {src}) s LEFT JOIN (SELECT DISTINCT p.* FROM ({s['parent_sql']}) p) r (K) "
            f"ON s.{c} = r.K").collect()[0]
        s["n_total"], s["missing_count"], s["unexpected"] = int(row["T"] or 0), int(row["M"] or 0), int(row["U"] or 0)
        audit.add(run_id, s["rid"], "MAIN_QUERY", "COMPLETED",
                  f"{s['unexpected']} of {s['n_total']} rows have no match in {s['parent_name']} "
                  f"({s['missing_count']} NULL)", start=t0)
        return [s]
    except Exception as e:
        ctx["codes"][str(s["rid"])] = ctx["err"]
        audit.add(run_id, s["rid"], "MAIN_QUERY", "FAILED", error=f"Referential integrity query failed: {e}", start=t0)
        return []


def _primary_key(session, fw, rule):
    try:
        row = session.sql(f"SELECT PRIMARY_KEY_COLUMNS FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?",
                          params=[int(rule.get("DATASET_ID") or -1)]).collect()
        pk = json.loads(row[0]["PRIMARY_KEY_COLUMNS"]).get("primary_key") if row and row[0]["PRIMARY_KEY_COLUMNS"] else None
        if isinstance(pk, str):
            pk = [p.strip() for p in pk.split(",") if p.strip()]
        return [str(p) for p in pk] if pk else []
    except Exception:
        return []


def _failure_table(ctx, rule):
    """DQ_ERRORS.<DATASET>_DQ_FAILURE, created once per call before any insert."""
    name = re.sub(r"[^a-zA-Z0-9]", "_", str(rule.get("DATASET_NAME") or "DATASET")) + "_DQ_FAILURE"
    full = f'{q(ctx["cfg"]["DQ_DB_NAME"])}."DQ_ERRORS".{q(name)}'
    if full not in ctx["created"]:
        ctx["session"].sql(f"CREATE TABLE IF NOT EXISTS {full} AS SELECT 0::NUMBER(38,0) AS DATASET_RUN_ID, "
                           f"0::NUMBER(38,0) AS DATASET_ID, 0::NUMBER(38,0) AS RULE_CONFIG_ID, "
                           f"CURRENT_TIMESTAMP()::TIMESTAMP_LTZ AS DQ_LOAD_TIMESTAMP, * FROM {ctx['src']} WHERE 1=0").collect()
        ctx["created"][full] = name
    return full, ctx["created"][full]


def _finish_row(ctx, s, pk_cols):
    """Row rules (and the z-score second pass): mostly decides pass/fail; failing rows and keys are captured."""
    session, fw, src, audit, run_id = ctx["session"], ctx["fw"], ctx["src"], ctx["audit"], ctx["run_id"]
    r, kw, rid = s["rule"], s["kw"], s["rid"]
    total, unexpected, missing = s["n_total"], s["unexpected"], s["missing_count"]
    mostly = float(kw.get("mostly") if kw.get("mostly") is not None else 1.0)
    nonmissing = total - missing
    pct_total = (unexpected / total) if total else 0.0
    pct_nonmissing = (unexpected / nonmissing) if nonmissing else 0.0
    pct = pct_nonmissing if s.get("base") == "nonmissing" else pct_total
    success = pct <= (1 - mostly)
    limit = kw.get("failed_row_count") if kw.get("failed_row_count") is not None else s.get("default_limit")
    limit_sql = f" LIMIT {int(limit)}" if limit and int(limit) > 0 else ""
    error_flag = r.get("ERROR_FLAG") not in (False, "false", "FALSE", 0)
    label = "No Failed Records"
    value_counts = None
    t0 = datetime.datetime.now()

    if unexpected > 0 and error_flag:
        if pk_cols and str(r.get("DATASET_TYPE") or "TABLE").upper() == "TABLE":
            try:
                key = "OBJECT_CONSTRUCT(" + ", ".join(f"{lit(k)}, {q(k)}" for k in pk_cols) + ")"
                session.sql(
                    f"INSERT INTO {fw}.DQ_FAILED_ROW_KEYS (DATASET_RUN_ID, RULE_CONFIG_ID, DATABASE_NAME, SCHEMA_NAME, "
                    f"TABLE_NAME, FAILED_KEY) SELECT ?, ?, ?, ?, ?, {key} FROM {src} WHERE {s['fail']}",
                    params=[run_id, rid, r.get("DATABASE_NAME") or "N/A", r.get("SCHEMA_NAME") or "N/A",
                            r.get("TABLE_NAME") or "N/A"]).collect()
                audit.add(run_id, rid, "CAPTURE_FAILED_KEYS", "COMPLETED", "Failed row keys captured", start=t0)
            except Exception as e:
                audit.add(run_id, rid, "CAPTURE_FAILED_KEYS", "WARNING", error=f"Key capture failed: {e}", start=t0)
        try:
            full, label = _failure_table(ctx, r)
            insert_sql = (f"INSERT INTO {full} SELECT {run_id}, {int(r.get('DATASET_ID') or -1)}, {rid}, "
                          f"CURRENT_TIMESTAMP(), * FROM {src} WHERE {s['fail']}{limit_sql}")
            rows = session.call(f"{fw}.SP_CAPTURE_FAILED_ROWS", insert_sql)
            audit.add(run_id, rid, "INSERT_FAILED_RECORDS", "COMPLETED", f"{rows} rows stored in {label}", start=t0)
        except Exception as e:
            audit.add(run_id, rid, "INSERT_FAILED_RECORDS", "WARNING", error=f"Failed record capture: {e}", start=t0)
        if s.get("value"):
            try:
                vc = session.sql(f"SELECT OBJECT_AGG(V, C) AS VC FROM (SELECT COALESCE(TRIM({s['value']}::STRING), 'NULL') AS V, "
                                 f"COUNT(*) AS C FROM {src} WHERE {s['fail']} GROUP BY 1 ORDER BY C DESC LIMIT 20)").collect()
                value_counts = json.loads(vc[0]["VC"]) if vc and vc[0]["VC"] else None
            except Exception:
                value_counts = None
    elif unexpected > 0:
        label = "CAPTURE_SKIPPED"
        audit.add(run_id, rid, "INSERT_FAILED_RECORDS", "COMPLETED", "Error record capture skipped (ERROR_FLAG = FALSE)", start=t0)

    observed = {"element_count": total, "unexpected_count": unexpected, "missing_count": missing,
                "observed_unexpected_percent": pct * 100}
    if s.get("stats"):
        observed.update({"mean": s["stats"].get("MEAN"), "stddev": s["stats"].get("SD")})
    _write(ctx, s, success, total, unexpected, missing, observed, pct, pct_nonmissing, pct_total,
           {"failed_records_table": label}, value_counts,
           f"{'PASS' if success else 'FAIL'}: {unexpected}/{total} ({pct * 100:.2f}%), mostly {mostly}")


def _outcome(ctx, s, compute):
    """Aggregate and schema rules: the builder decides pass/fail; there are no failing rows to capture."""
    try:
        o = compute()
    except Exception as e:
        ctx["codes"][str(s["rid"])] = ctx["err"]
        ctx["audit"].add(ctx["run_id"], s["rid"], "MAIN_QUERY", "FAILED", error=f"Evaluation failed: {e}")
        return
    total = int(o.get("total") or 0)
    unexpected = int(o.get("unexpected") or 0)
    pct = (unexpected / total) if total else 0.0
    extra = dict(o.get("extra") or {})
    extra["observed_value"] = o.get("observed")
    _write(ctx, s, bool(o["success"]), total, unexpected, int(o.get("missing") or 0), o.get("observed"),
           pct, pct, pct, extra, None, f"{'PASS' if o['success'] else 'FAIL'}: observed {str(o.get('observed'))[:200]}")


def _write(ctx, s, success, total, unexpected, missing, observed, pct, pct_nonmissing, pct_total, extra, value_counts, message):
    session, fw, audit, run_id = ctx["session"], ctx["fw"], ctx["audit"], ctx["run_id"]
    r, kw, rid = s["rule"], s["kw"], s["rid"]
    code = ctx["ok"] if success else ctx["fail"]
    results = {"element_count": total, "unexpected_count": unexpected, "unexpected_percent": pct * 100, "missing_count": missing}
    results.update(extra or {})
    details = dict(kw)
    details["engine"] = PROC
    t0 = datetime.datetime.now()
    try:
        session.sql(
            f"INSERT INTO {fw}.DQ_RULE_RESULTS (BATCH_ID, DATASET_RUN_ID, DATASET_ID, RULE_CONFIG_ID, EXPECTATION_ID, "
            f"RUN_NAME, RUN_TIMESTAMP, DATASET_NAME, EXPECTATION_CONFIG, IS_SUCCESS, RESULTS, EXPECTATION_NAME, DETAILS, "
            f"ELEMENT_COUNT, MISSING_COUNT, MISSING_PERCENT, OBSERVED_VALUE, PARTIAL_UNEXPECTED_COUNTS, UNEXPECTED_COUNT, "
            f"UNEXPECTED_PERCENT, UNEXPECTED_PERCENT_NONMISSING, UNEXPECTED_PERCENT_TOTAL, DIMENSION) "
            f"SELECT TRY_TO_NUMBER(?), ?, ?, ?, TRY_TO_NUMBER(?), ?, CURRENT_TIMESTAMP(), ?, PARSE_JSON(?), ?, PARSE_JSON(?), ?, "
            f"PARSE_JSON(?), ?, ?, ?, PARSE_JSON(?), PARSE_JSON(?), ?, ?, ?, ?, ?",
            params=[str(r.get("BATCH_ID") if r.get("BATCH_ID") is not None else -1), run_id, int(r.get("DATASET_ID") or -1), rid,
                    str(r.get("EXPECTATION_ID") or ""), r.get("RUN_NAME") or f"DQ_RUN_{run_id}", r.get("DATASET_NAME"),
                    json.dumps(r, default=str), success, json.dumps(results, default=str), r.get("EXPECTATION_NAME"),
                    json.dumps(details, default=str), total, missing, round((missing / total) * 100) if total else 0,
                    json.dumps(observed, default=str), json.dumps(value_counts) if value_counts else "null", unexpected,
                    pct * 100, pct_nonmissing * 100, pct_total * 100, r.get("DIMENSION")]).collect()
        ctx["codes"][str(rid)] = code
        audit.add(run_id, rid, "INSERT_DQ_RESULTS_TABLE", "COMPLETED", message, start=t0)
    except Exception as e:
        ctx["codes"][str(rid)] = ctx["err"]
        audit.add(run_id, rid, "INSERT_DQ_RESULTS_TABLE", "FAILED", error=f"Failed to insert into DQ_RULE_RESULTS: {e}", start=t0)
$$;
