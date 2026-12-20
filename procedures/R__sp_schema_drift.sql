-- Schema drift procedures (V1.9.0)
--   SP_CHECK_SCHEMA_DRIFT(dataset_id, persist, source, run_id)  live columns vs baseline + impact on active rules
--   SP_ACCEPT_SCHEMA_BASELINE(dataset_id, column_map, source)   live schema becomes the baseline; optional rule fix-up
--   SP_SEND_DQ_ALERT(alert_type, subject, body)                 email via DQ_ALERT_CONFIG; never raises
--   SP_SCHEMA_DRIFT_SCAN()                                      checks every dataset with active rules, emails new drift
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE PROCEDURE SP_CHECK_SCHEMA_DRIFT("P_DATASET_ID" NUMBER(38, 0), "P_PERSIST" BOOLEAN DEFAULT FALSE,
                                                  "P_SOURCE" VARCHAR DEFAULT 'PREFLIGHT', "P_RUN_ID" NUMBER(38, 0) DEFAULT NULL)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import datetime
import json

# Rule-argument keys that hold column names (values may be a string, a comma list or a JSON list)
COLUMN_KEY_HINTS = ("column", "partition_key", "business_key", "key_column", "date_col", "timestamp_col")


def q(name):
    return '"' + str(name).replace('"', '""') + '"'


def _names(value):
    if value is None:
        return []
    if isinstance(value, list):
        out = []
        for v in value:
            out += _names(v)
        return out
    if isinstance(value, str):
        return [p.strip().strip('"') for p in value.split(",") if p.strip()]
    return []


def rule_columns(rule):
    cols = set(c.upper() for c in _names(rule["COLUMN_NAME"]))
    kw = rule["KWARGS"]
    try:
        kw = json.loads(kw) if isinstance(kw, str) else (kw or {})
    except Exception:
        kw = {}
    if isinstance(kw, dict):
        for k, v in kw.items():
            if any(h in str(k).lower() for h in COLUMN_KEY_HINTS):
                cols.update(c.upper() for c in _names(v))
    return cols


def main(session, P_DATASET_ID, P_PERSIST=False, P_SOURCE="PREFLIGHT", P_RUN_ID=None):
    """Unexpected errors return CHECK_FAILED (and are logged as an OPEN CHECK_FAILED change when persisting),
    so the caller can apply its policy instead of treating a broken check as no drift (V1.9.1)."""
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        _cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        fw = f"{q(_cfg['DQ_DB_NAME'])}.{q(_cfg['DQ_SCHEMA_NAME'])}"
    except Exception:
        fw = _DEFAULT_FQN
    ds_id = int(P_DATASET_ID)
    try:
        return _check(session, fw, ds_id, P_PERSIST, P_SOURCE, P_RUN_ID)
    except Exception as e:
        err = str(e).splitlines()[0][:300] if str(e) else type(e).__name__
        policy = "SKIP_BROKEN"
        try:
            policy = str(session.sql(f"SELECT COALESCE(DRIFT_POLICY, 'SKIP_BROKEN') AS P FROM {fw}.DQ_DATASET "
                                     f"WHERE DATASET_ID = ?", params=[ds_id]).collect()[0]["P"]).upper()
        except Exception:
            pass
        change = {"change_type": "CHECK_FAILED", "column_name": None, "severity": "BREAKING",
                  "affected_rule_ids": [], "affects": ["CHECK"], "detail": err}
        if P_PERSIST:
            try:
                _persist(session, fw, ds_id, [change], P_SOURCE, P_RUN_ID, resolve_missing=False)
            except Exception:
                pass
        return {"dataset_id": ds_id, "status": "CHECK_FAILED", "policy": policy, "error": err,
                "checked_at": datetime.datetime.now().isoformat(timespec="seconds"),
                "changes": [change], "broken_rule_ids": [], "live_columns": []}


def _check(session, fw, ds_id, P_PERSIST, P_SOURCE, P_RUN_ID):
    now = datetime.datetime.now().isoformat(timespec="seconds")

    ds_rows = session.sql(
        f"SELECT DATASET_TYPE, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, CUSTOM_SQL, PRIMARY_KEY_COLUMNS, "
        f"INCR_DATE_COLUMN_1, COALESCE(DRIFT_POLICY, 'SKIP_BROKEN') AS DRIFT_POLICY, "
        f"COALESCE(AUTO_ACCEPT_INFO_DRIFT, TRUE) AS AUTO_ACCEPT_INFO "
        f"FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?", params=[ds_id]).collect()
    if not ds_rows:
        raise ValueError("dataset not found")
    ds = ds_rows[0].as_dict()
    policy = str(ds["DRIFT_POLICY"]).upper()
    src = (f"({ds['CUSTOM_SQL']}) AS dq_src" if str(ds["DATASET_TYPE"]).upper() == "QUERY"
           else f"{q(ds['DATABASE_NAME'])}.{q(ds['SCHEMA_NAME'])}.{q(ds['TABLE_NAME'])}")

    rules = [r.as_dict() for r in session.sql(
        f"SELECT RULE_CONFIG_ID, COLUMN_NAME, KWARGS FROM {fw}.DQ_RULE_CONFIG "
        f"WHERE DATASET_ID = ? AND IS_ACTIVE = TRUE", params=[ds_id]).collect()]
    all_rule_ids = sorted(int(r["RULE_CONFIG_ID"]) for r in rules)
    rule_cols = {int(r["RULE_CONFIG_ID"]): rule_columns(r) for r in rules}
    try:
        pk_cols = set(c.upper() for c in _names(json.loads(ds["PRIMARY_KEY_COLUMNS"] or "{}").get("primary_key")))
    except Exception:
        pk_cols = set()
    incr_col = (ds["INCR_DATE_COLUMN_1"] or "").upper()

    # Live columns: describe a zero-row query, which works for tables, views and QUERY datasets alike
    try:
        job = session.sql(f"SELECT * FROM {src} LIMIT 0").collect_nowait()
        job.result()
        live = [(r["name"], r["type"]) for r in session.sql(f"DESCRIBE RESULT '{job.query_id}'").collect()]
    except Exception as e:
        result = {"dataset_id": ds_id, "status": "BREAKING", "policy": policy, "checked_at": now,
                  "changes": [{"change_type": "SOURCE_MISSING", "column_name": None, "severity": "BREAKING",
                               "affected_rule_ids": all_rule_ids, "affects": ["SOURCE"],
                               "detail": str(e).splitlines()[0][:300]}],
                  "broken_rule_ids": all_rule_ids, "live_columns": []}
        if P_PERSIST:
            _persist(session, fw, ds_id, result["changes"], P_SOURCE, P_RUN_ID)
        return result
    live_cols = [{"name": n, "type": t, "position": i + 1} for i, (n, t) in enumerate(live)]

    base = [r.as_dict() for r in session.sql(
        f"SELECT COLUMN_NAME, DATA_TYPE, ORDINAL_POSITION FROM {fw}.DQ_DATASET_SCHEMA_BASELINE "
        f"WHERE DATASET_ID = ? ORDER BY ORDINAL_POSITION", params=[ds_id]).collect()]
    if not base:
        _write_baseline(session, fw, ds_id, live_cols, "AUTO")
        if P_PERSIST:
            _persist(session, fw, ds_id, [], P_SOURCE, P_RUN_ID)   # closes an OPEN CHECK_FAILED, if any
        return {"dataset_id": ds_id, "status": "BASELINE_CREATED", "policy": policy, "checked_at": now,
                "changes": [], "broken_rule_ids": [], "live_columns": live_cols}

    base_map = {b["COLUMN_NAME"]: b for b in base}
    live_map = {c["name"]: c for c in live_cols}
    dropped = [b for b in base if b["COLUMN_NAME"] not in live_map]
    added = [c for c in live_cols if c["name"] not in base_map]
    changes = []

    # Likely rename: a dropped and an added column at the same position with the same type
    for d in list(dropped):
        match = next((a for a in added if a["position"] == d["ORDINAL_POSITION"]
                      and str(a["type"]).upper() == str(d["DATA_TYPE"]).upper()), None)
        if match:
            dropped.remove(d)
            added.remove(match)
            changes.append({"change_type": "RENAMED", "column_name": d["COLUMN_NAME"], "new_column_name": match["name"],
                            "old_type": d["DATA_TYPE"], "new_type": match["type"],
                            "old_position": d["ORDINAL_POSITION"], "new_position": match["position"]})
    for d in dropped:
        changes.append({"change_type": "DROPPED", "column_name": d["COLUMN_NAME"], "old_type": d["DATA_TYPE"],
                        "old_position": d["ORDINAL_POSITION"]})
    for a in added:
        changes.append({"change_type": "ADDED", "column_name": a["name"], "new_type": a["type"],
                        "new_position": a["position"]})
    for b in base:
        c = live_map.get(b["COLUMN_NAME"])
        if c and str(c["type"]).upper() != str(b["DATA_TYPE"]).upper():
            changes.append({"change_type": "TYPE_CHANGED", "column_name": b["COLUMN_NAME"], "old_type": b["DATA_TYPE"],
                            "new_type": c["type"], "old_position": b["ORDINAL_POSITION"], "new_position": c["position"]})
    common_base = [b["COLUMN_NAME"] for b in base if b["COLUMN_NAME"] in live_map]
    common_live = [c["name"] for c in live_cols if c["name"] in base_map]
    if common_base != common_live:
        changes.append({"change_type": "REORDERED", "column_name": None,
                        "detail": "Column order changed: " + ", ".join(common_live[:50])})

    # Impact and severity
    broken = set()
    for ch in changes:
        col = (ch.get("column_name") or "").upper()
        ch["affected_rule_ids"], ch["affects"] = [], []
        if ch["change_type"] in ("DROPPED", "RENAMED", "TYPE_CHANGED") and col:
            ch["affected_rule_ids"] = sorted(rid for rid, cols in rule_cols.items() if col in cols)
            if col in pk_cols:
                ch["affects"].append("PRIMARY_KEY")
            if col == incr_col:
                ch["affects"].append("INCREMENTAL_COLUMN")
        if ch["affected_rule_ids"] or ch["affects"]:
            ch["severity"] = "BREAKING"
            # A broken key or incremental column affects every rule; a broken rule column only its rules
            broken.update(all_rule_ids if ch["affects"] else ch["affected_rule_ids"])
        else:
            ch["severity"] = "INFO"

    status = ("BREAKING" if any(c["severity"] == "BREAKING" for c in changes)
              else "INFO" if changes else "NO_DRIFT")
    auto_accepted = False
    if P_PERSIST:
        _persist(session, fw, ds_id, changes, P_SOURCE, P_RUN_ID)
        # INFO-only drift (V1.9.1): no rule depends on the change, so the live schema becomes the baseline and the
        # changes are closed. Not done for previews, or when any change is BREAKING (it would hide that change).
        if status == "INFO" and ds["AUTO_ACCEPT_INFO"]:
            _write_baseline(session, fw, ds_id, live_cols, "AUTO_INFO")
            session.sql(f"UPDATE {fw}.DQ_SCHEMA_DRIFT_LOG SET STATUS = 'ACCEPTED', RESOLVED_BY = 'AUTO_INFO', "
                        f"RESOLVED_AT = CURRENT_TIMESTAMP() WHERE DATASET_ID = ? AND STATUS = 'OPEN' AND SEVERITY = 'INFO'",
                        params=[ds_id]).collect()
            auto_accepted = True
    return {"dataset_id": ds_id, "status": status, "policy": policy, "checked_at": now, "changes": changes,
            "broken_rule_ids": sorted(broken), "live_columns": live_cols, "auto_accepted": auto_accepted}


def _write_baseline(session, fw, ds_id, live_cols, source):
    session.sql(f"DELETE FROM {fw}.DQ_DATASET_SCHEMA_BASELINE WHERE DATASET_ID = ?", params=[ds_id]).collect()
    if live_cols:
        session.sql(
            f"INSERT INTO {fw}.DQ_DATASET_SCHEMA_BASELINE (DATASET_ID, COLUMN_NAME, DATA_TYPE, ORDINAL_POSITION, BASELINE_SOURCE) "
            f"SELECT ?, f.value:name::VARCHAR, f.value:type::VARCHAR, f.value:position::NUMBER, ? "
            f"FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?))) f",
            params=[ds_id, source, json.dumps(live_cols)]).collect()


def _persist(session, fw, ds_id, changes, source, run_id, resolve_missing=True):
    """Upsert OPEN drift rows; OPEN rows whose change is no longer present become RESOLVED.
    resolve_missing=False (failed check) only upserts: a failed check proves nothing about other open changes."""
    log = f"{fw}.DQ_SCHEMA_DRIFT_LOG"
    keys = []
    for ch in changes:
        key = [ch["change_type"], ch.get("column_name") or "", ch.get("new_column_name") or "", ch.get("new_type") or ""]
        keys.append("|".join(key))
        params = [ds_id] + key
        existing = session.sql(
            f"SELECT DRIFT_ID FROM {log} WHERE DATASET_ID = ? AND STATUS = 'OPEN' AND CHANGE_TYPE = ? "
            f"AND COALESCE(COLUMN_NAME, '') = ? AND COALESCE(NEW_COLUMN_NAME, '') = ? AND COALESCE(NEW_TYPE, '') = ?",
            params=params).collect()
        if existing:
            session.sql(
                f"UPDATE {log} SET LAST_SEEN_AT = CURRENT_TIMESTAMP(), SEEN_COUNT = SEEN_COUNT + 1, "
                f"LAST_RUN_ID = COALESCE(TRY_TO_NUMBER(?), LAST_RUN_ID), SEVERITY = ?, "
                f"AFFECTED_RULE_IDS = PARSE_JSON(?), AFFECTS = PARSE_JSON(?) WHERE DRIFT_ID = ?",
                params=["" if run_id is None else str(run_id), ch["severity"], json.dumps(ch["affected_rule_ids"]),
                        json.dumps(ch["affects"]), int(existing[0]["DRIFT_ID"])]).collect()
        else:
            session.sql(
                f"INSERT INTO {log} (DATASET_ID, CHANGE_TYPE, COLUMN_NAME, NEW_COLUMN_NAME, OLD_TYPE, NEW_TYPE, "
                f"OLD_POSITION, NEW_POSITION, SEVERITY, AFFECTED_RULE_IDS, AFFECTS, FIRST_RUN_ID, LAST_RUN_ID, CHECK_SOURCE) "
                f"SELECT ?, ?, NULLIF(?, ''), NULLIF(?, ''), ?, NULLIF(?, ''), TRY_TO_NUMBER(?), TRY_TO_NUMBER(?), ?, "
                f"PARSE_JSON(?), PARSE_JSON(?), TRY_TO_NUMBER(?), TRY_TO_NUMBER(?), ?",
                params=[ds_id, ch["change_type"], key[1], key[2], ch.get("old_type"), key[3],
                        str(ch.get("old_position") or ""), str(ch.get("new_position") or ""), ch["severity"],
                        json.dumps(ch["affected_rule_ids"]), json.dumps(ch["affects"]),
                        "" if run_id is None else str(run_id), "" if run_id is None else str(run_id), source]).collect()
    if not resolve_missing:
        return
    session.sql(
        f"UPDATE {log} SET STATUS = 'RESOLVED', RESOLVED_BY = CURRENT_USER(), RESOLVED_AT = CURRENT_TIMESTAMP() "
        f"WHERE DATASET_ID = ? AND STATUS = 'OPEN' AND NOT ARRAY_CONTAINS("
        f"(CHANGE_TYPE || '|' || COALESCE(COLUMN_NAME, '') || '|' || COALESCE(NEW_COLUMN_NAME, '') || '|' || "
        f"COALESCE(NEW_TYPE, ''))::VARIANT, PARSE_JSON(?)::ARRAY)",
        params=[ds_id, json.dumps(keys)]).collect()
$$;

CREATE OR REPLACE PROCEDURE SP_ACCEPT_SCHEMA_BASELINE("P_DATASET_ID" NUMBER(38, 0), "P_COLUMN_MAP" VARCHAR DEFAULT NULL,
                                                      "P_SOURCE" VARCHAR DEFAULT 'ACCEPTED')
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json


def q(name):
    return '"' + str(name).replace('"', '""') + '"'


def _remap(value, cmap):
    """Replace mapped column names in a rule value (string, comma list or list), case-insensitive."""
    if isinstance(value, list):
        return [_remap(v, cmap) for v in value]
    if isinstance(value, str):
        parts = value.split(",")
        if not any(p.strip().strip('"').upper() in cmap for p in parts):
            return value
        return ",".join(cmap.get(p.strip().strip('"').upper(), p.strip()) for p in parts)
    return value


def main(session, P_DATASET_ID, P_COLUMN_MAP=None, P_SOURCE="ACCEPTED"):
    """Make the live schema the baseline, close OPEN drift rows and optionally point rules at renamed columns.
    P_COLUMN_MAP: JSON object {"OLD_COLUMN": "NEW_COLUMN", ...}."""
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        _cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        fw = f"{q(_cfg['DQ_DB_NAME'])}.{q(_cfg['DQ_SCHEMA_NAME'])}"
    except Exception:
        fw = _DEFAULT_FQN
    ds_id = int(P_DATASET_ID)
    check = session.call(f"{fw}.SP_CHECK_SCHEMA_DRIFT", ds_id, False, "ACCEPT", None)
    check = json.loads(check) if isinstance(check, str) else check
    live = check.get("live_columns") or []
    if not live:
        return {"dataset_id": ds_id, "status": "FAILED", "error": "source columns could not be read"}

    session.sql(f"DELETE FROM {fw}.DQ_DATASET_SCHEMA_BASELINE WHERE DATASET_ID = ?", params=[ds_id]).collect()
    session.sql(
        f"INSERT INTO {fw}.DQ_DATASET_SCHEMA_BASELINE (DATASET_ID, COLUMN_NAME, DATA_TYPE, ORDINAL_POSITION, BASELINE_SOURCE) "
        f"SELECT ?, f.value:name::VARCHAR, f.value:type::VARCHAR, f.value:position::NUMBER, ? "
        f"FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?))) f", params=[ds_id, P_SOURCE, json.dumps(live)]).collect()
    closed = session.sql(
        f"UPDATE {fw}.DQ_SCHEMA_DRIFT_LOG SET STATUS = 'ACCEPTED', RESOLVED_BY = CURRENT_USER(), "
        f"RESOLVED_AT = CURRENT_TIMESTAMP() WHERE DATASET_ID = ? AND STATUS = 'OPEN'", params=[ds_id]).collect()

    updated_rules = []
    cmap = {}
    if P_COLUMN_MAP:
        try:
            cmap = {str(k).strip().upper(): str(v).strip() for k, v in json.loads(P_COLUMN_MAP).items() if v}
        except Exception as e:
            return {"dataset_id": ds_id, "status": "BASELINE_ACCEPTED", "rules_updated": [],
                    "warning": f"column map ignored: {e}"}
    if cmap:
        for r in session.sql(f"SELECT RULE_CONFIG_ID, COLUMN_NAME, KWARGS FROM {fw}.DQ_RULE_CONFIG WHERE DATASET_ID = ?",
                             params=[ds_id]).collect():
            col = _remap(r["COLUMN_NAME"], cmap) if r["COLUMN_NAME"] else r["COLUMN_NAME"]
            try:
                kw = json.loads(r["KWARGS"]) if r["KWARGS"] else None
            except Exception:
                kw = None
            new_kw = ({k: (_remap(v, cmap) if "column" in k.lower() or "key" in k.lower() else v) for k, v in kw.items()}
                      if isinstance(kw, dict) else kw)
            if col != r["COLUMN_NAME"] or new_kw != kw:
                session.sql(f"UPDATE {fw}.DQ_RULE_CONFIG SET COLUMN_NAME = ?, KWARGS = ? WHERE RULE_CONFIG_ID = ?",
                            params=[col, json.dumps(new_kw) if new_kw is not None else r["KWARGS"],
                                    int(r["RULE_CONFIG_ID"])]).collect()
                updated_rules.append(int(r["RULE_CONFIG_ID"]))
        ds = session.sql(f"SELECT PRIMARY_KEY_COLUMNS, INCR_DATE_COLUMN_1 FROM {fw}.DQ_DATASET WHERE DATASET_ID = ?",
                         params=[ds_id]).collect()[0]
        try:
            pk = json.loads(ds["PRIMARY_KEY_COLUMNS"]) if ds["PRIMARY_KEY_COLUMNS"] else None
        except Exception:
            pk = None
        new_pk = {**pk, "primary_key": _remap(pk.get("primary_key"), cmap)} if isinstance(pk, dict) else pk
        incr = cmap.get((ds["INCR_DATE_COLUMN_1"] or "").upper(), ds["INCR_DATE_COLUMN_1"])
        session.sql(f"UPDATE {fw}.DQ_DATASET SET PRIMARY_KEY_COLUMNS = ?, INCR_DATE_COLUMN_1 = ? WHERE DATASET_ID = ?",
                    params=[json.dumps(new_pk) if new_pk is not None else ds["PRIMARY_KEY_COLUMNS"], incr, ds_id]).collect()
    return {"dataset_id": ds_id, "status": "BASELINE_ACCEPTED", "columns": len(live),
            "drift_rows_closed": int(closed[0][0]) if closed else 0, "rules_updated": updated_rules}
$$;

CREATE OR REPLACE PROCEDURE SP_SEND_DQ_ALERT("P_ALERT_TYPE" VARCHAR, "P_SUBJECT" VARCHAR, "P_BODY" VARCHAR)
RETURNS VARCHAR
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
def main(session, P_ALERT_TYPE, P_SUBJECT, P_BODY):
    """Email an alert if DQ_ALERT_CONFIG has it enabled. Returns SENT / DISABLED / FAILED: ...; never raises."""
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        _cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        fw = f"\"{_cfg['DQ_DB_NAME']}\".\"{_cfg['DQ_SCHEMA_NAME']}\""
    except Exception:
        fw = _DEFAULT_FQN
    try:
        rows = session.sql(f"SELECT IS_ENABLED, NOTIFICATION_INTEGRATION, RECIPIENTS FROM {fw}.DQ_ALERT_CONFIG "
                           f"WHERE ALERT_TYPE = ?", params=[P_ALERT_TYPE]).collect()
        if not rows or not rows[0]["IS_ENABLED"] or not rows[0]["NOTIFICATION_INTEGRATION"] or not rows[0]["RECIPIENTS"]:
            return "DISABLED"
        session.sql("CALL SYSTEM$SEND_EMAIL(?, ?, ?, ?)",
                    params=[rows[0]["NOTIFICATION_INTEGRATION"], rows[0]["RECIPIENTS"],
                            (P_SUBJECT or "DQ alert")[:250], P_BODY or "-"]).collect()
        return "SENT"
    except Exception as e:
        return "FAILED: " + str(e)[:300]
$$;

CREATE OR REPLACE PROCEDURE SP_SCHEMA_DRIFT_SCAN()
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import json


def _line(r):
    text = f"- [{r['SEVERITY']}] {r['DATASET_NAME']} (dataset {r['DATASET_ID']}): {r['CHANGE_TYPE']} {r['COLUMN_NAME'] or ''}"
    if r["NEW_COLUMN_NAME"]:
        text += f" -> {r['NEW_COLUMN_NAME']}"
    if r["CHANGE_TYPE"] == "TYPE_CHANGED":
        text += f" ({r['OLD_TYPE']} -> {r['NEW_TYPE']})"
    rules = json.loads(r["AFFECTED_RULE_IDS"]) if r["AFFECTED_RULE_IDS"] else []
    if rules:
        text += " | rules " + ", ".join(str(x) for x in rules)
    return text


def main(session):
    """Check every dataset with active rules; email changes not emailed before (plus open BREAKING count)."""
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        _cfg = session.sql(f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1").collect()[0]
        fw = f"\"{_cfg['DQ_DB_NAME']}\".\"{_cfg['DQ_SCHEMA_NAME']}\""
    except Exception:
        fw = _DEFAULT_FQN
    datasets = session.sql(
        f"SELECT d.DATASET_ID, d.DATASET_NAME FROM {fw}.DQ_DATASET d WHERE EXISTS (SELECT 1 FROM {fw}.DQ_RULE_CONFIG r "
        f"WHERE r.DATASET_ID = d.DATASET_ID AND r.IS_ACTIVE = TRUE) ORDER BY d.DATASET_ID").collect()
    summary = {"datasets_checked": 0, "breaking": [], "info": [], "baseline_created": [], "check_failed": [],
               "errors": []}
    for d in datasets:
        try:
            res = session.call(f"{fw}.SP_CHECK_SCHEMA_DRIFT", int(d["DATASET_ID"]), True, "SCAN", None)
            res = json.loads(res) if isinstance(res, str) else res
            summary["datasets_checked"] += 1
            bucket = {"BREAKING": "breaking", "INFO": "info", "BASELINE_CREATED": "baseline_created",
                      "CHECK_FAILED": "check_failed"}.get(res.get("status"))
            if bucket:
                summary[bucket].append(int(d["DATASET_ID"]))
        except Exception as e:
            summary["errors"].append({"dataset_id": int(d["DATASET_ID"]), "error": str(e)[:300]})

    # Changes not emailed yet (V1.9.1: ALERTED_AT, shared with scheduled runs), incl. INFO changes auto-accepted
    new_rows = session.sql(
        f"SELECT d.DATASET_NAME, l.DRIFT_ID, l.DATASET_ID, l.CHANGE_TYPE, l.COLUMN_NAME, l.NEW_COLUMN_NAME, l.OLD_TYPE, "
        f"l.NEW_TYPE, l.SEVERITY, l.AFFECTED_RULE_IDS, l.STATUS FROM {fw}.DQ_SCHEMA_DRIFT_LOG l "
        f"LEFT JOIN {fw}.DQ_DATASET d ON d.DATASET_ID = l.DATASET_ID "
        f"WHERE l.ALERTED_AT IS NULL AND (l.STATUS = 'OPEN' OR (l.STATUS = 'ACCEPTED' AND l.RESOLVED_BY = 'AUTO_INFO')) "
        f"ORDER BY l.SEVERITY, l.DATASET_ID").collect()
    open_breaking = session.sql(f"SELECT COUNT(*) AS C FROM {fw}.DQ_SCHEMA_DRIFT_LOG WHERE STATUS = 'OPEN' "
                                f"AND SEVERITY = 'BREAKING'").collect()[0]["C"]
    summary["new_changes"] = len(new_rows)
    if new_rows:
        lines = [_line(r) + (" (auto-accepted)" if r["STATUS"] == "ACCEPTED" else "") for r in new_rows]
        body = ("New schema changes found by the daily DQ schema drift scan:\n\n" + "\n".join(lines) +
                f"\n\nOpen BREAKING changes in total: {open_breaking}.\n"
                "Review and accept them on the DQ app's Datasets > Schema page.")
        summary["email"] = session.call(f"{fw}.SP_SEND_DQ_ALERT", "SCHEMA_DRIFT",
                                        f"DQ schema drift: {len(new_rows)} new change(s)", body)
        # Only a sent email counts: DISABLED / FAILED changes are reported once alerts work
        if summary["email"] == "SENT":
            session.sql(f"UPDATE {fw}.DQ_SCHEMA_DRIFT_LOG SET ALERTED_AT = CURRENT_TIMESTAMP() "
                        f"WHERE ARRAY_CONTAINS(DRIFT_ID::VARIANT, PARSE_JSON(?)::ARRAY)",
                        params=[json.dumps([int(r["DRIFT_ID"]) for r in new_rows])]).collect()
    return summary
$$;

-- Daily drift scan, created suspended. Resume with: ALTER TASK TASK_DQ_SCHEMA_DRIFT_SCAN RESUME;
CREATE TASK IF NOT EXISTS TASK_DQ_SCHEMA_DRIFT_SCAN
    WAREHOUSE = DWHBI_DEVELOPER_WH
    SCHEDULE = 'USING CRON 0 6 * * * UTC'
    COMMENT = 'DQ framework: daily schema drift scan of all datasets with active rules (V1.9.0)'
AS
    CALL SP_SCHEMA_DRIFT_SCAN();
