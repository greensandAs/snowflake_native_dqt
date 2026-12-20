-- Schema-safe failed-row capture (V1.9.0), shared by every handler that writes DQ_ERRORS.<DATASET>_DQ_FAILURE.
-- Handlers still build their old positional statement
--     INSERT INTO <failure table> SELECT <run_id>, <dataset_id>, <rule_id>, CURRENT_TIMESTAMP(), * FROM <source ...>
-- and pass it here instead of executing it. This procedure:
--   * creates the failure table if needed, and adds DQ_RECORD VARIANT (full failed row, survives any schema change)
--   * adds new source columns to the failure table; a changed type gets a versioned column (SCORE__V2, ...)
--   * inserts by column name, so reordered or dropped source columns can't land in the wrong column
--   * never raises: on error it retries with the audit columns + DQ_RECORD only, logs a WARNING to
--     DQ_RULE_AUDIT_LOG, and returns -1 if nothing could be written. The handler then still records its result.
-- Returns the number of rows inserted.
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
CREATE OR REPLACE PROCEDURE SP_CAPTURE_FAILED_ROWS("P_INSERT_SQL" VARCHAR)
RETURNS NUMBER(38, 0)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS CALLER
AS $$
import re

INSERT_RE = re.compile(r"^\s*INSERT\s+INTO\s+(\S+)\s+SELECT\s+(.*?),\s*\*\s+FROM\s+(.*)$", re.IGNORECASE | re.DOTALL)
AUDIT_COLS = ["DATASET_RUN_ID", "DATASET_ID", "RULE_CONFIG_ID", "DQ_LOAD_TIMESTAMP"]
RECORD_COL = "DQ_RECORD"


def q(name):
    return '"' + str(name).replace('"', '""') + '"'


def base_type(t):
    return str(t).split("(")[0].strip().upper()


def type_args(t):
    m = re.search(r"\((.*)\)", str(t))
    return [int(x) for x in re.findall(r"\d+", m.group(1))] if m else []


def compatible(src_t, tgt_t):
    """True if a source value of src_t can go into a target column of tgt_t without loss or error."""
    if str(src_t).upper() == str(tgt_t).upper():
        return True
    sb, tb = base_type(src_t), base_type(tgt_t)
    if sb != tb:
        return False
    sa, ta = type_args(src_t), type_args(tgt_t)
    if sb == "VARCHAR":
        return not sa or (ta and ta[0] >= sa[0])
    if sb == "NUMBER":
        # same scale and no fewer integer digits
        return len(sa) == 2 and len(ta) == 2 and sa[1] == ta[1] and ta[0] >= sa[0]
    # TIMESTAMP_*/TIME precision, BINARY length: same family is accepted
    return True


def widen_varchar(src_t, tgt_t):
    return base_type(src_t) == base_type(tgt_t) == "VARCHAR"


def describe_query(session, sql):
    job = session.sql(sql).collect_nowait()
    job.result()
    return [(r["name"], r["type"]) for r in session.sql(f"DESCRIBE RESULT '{job.query_id}'").collect()]


def main(session, P_INSERT_SQL):
    m = INSERT_RE.match(P_INSERT_SQL or "")
    if not m:
        # Not the expected shape: run it as-is so behaviour is unchanged
        return _exec_count(session, P_INSERT_SQL)
    target, audit_sql, rest = m.group(1), m.group(2), m.group(3)
    audit_exprs = [a.strip() for a in audit_sql.split(",")]
    ids = [re.match(r"\s*(\d+)", a) for a in audit_exprs[:3]]
    run_id, rule_id = (ids[0].group(1) if ids[0] else None), (ids[2].group(1) if len(ids) > 2 and ids[2] else None)
    src = f"(SELECT * FROM {rest})"
    notes = []
    try:
        src_cols = describe_query(session, f"SELECT * FROM {src} LIMIT 0")
        exists = True
        try:
            tgt_cols = [(r["name"], r["type"]) for r in session.sql(f"DESCRIBE TABLE {target}").collect()]
        except Exception:
            exists, tgt_cols = False, []
        if not exists:
            session.sql(
                f"CREATE TABLE IF NOT EXISTS {target} AS SELECT "
                f"{audit_exprs[0]}::NUMBER(38,0) AS DATASET_RUN_ID, {audit_exprs[1]}::NUMBER(38,0) AS DATASET_ID, "
                f"{audit_exprs[2]}::NUMBER(38,0) AS RULE_CONFIG_ID, CURRENT_TIMESTAMP()::TIMESTAMP_LTZ AS DQ_LOAD_TIMESTAMP, "
                f"s.*, OBJECT_CONSTRUCT_KEEP_NULL(s.*) AS {RECORD_COL} FROM {src} s LIMIT 0").collect()
            tgt_cols = [(r["name"], r["type"]) for r in session.sql(f"DESCRIBE TABLE {target}").collect()]
        # The first four columns are the audit columns, whatever they are called
        audit_targets = [c for c, _ in tgt_cols[:4]]
        tgt_types = {c: t for c, t in tgt_cols}
        if RECORD_COL not in tgt_types:
            session.sql(f"ALTER TABLE {target} ADD COLUMN {RECORD_COL} VARIANT").collect()
            tgt_types[RECORD_COL] = "VARIANT"
            notes.append(f"added {RECORD_COL}")

        mapping = []  # (source column, target column)
        for col, s_type in src_cols:
            dest = col if col not in audit_targets and col != RECORD_COL else f"{col}__SRC"
            if dest not in tgt_types:
                session.sql(f"ALTER TABLE {target} ADD COLUMN {q(dest)} {s_type}").collect()
                tgt_types[dest] = s_type
                notes.append(f"added {dest} {s_type}")
            elif not compatible(s_type, tgt_types[dest]):
                if widen_varchar(s_type, tgt_types[dest]):
                    session.sql(f"ALTER TABLE {target} ALTER COLUMN {q(dest)} SET DATA TYPE {s_type}").collect()
                    notes.append(f"widened {dest} to {s_type}")
                    tgt_types[dest] = s_type
                else:
                    v = 2
                    while f"{dest}__V{v}" in tgt_types and not compatible(s_type, tgt_types[f"{dest}__V{v}"]):
                        v += 1
                    versioned = f"{dest}__V{v}"
                    if versioned not in tgt_types:
                        session.sql(f"ALTER TABLE {target} ADD COLUMN {q(versioned)} {s_type}").collect()
                        tgt_types[versioned] = s_type
                        notes.append(f"{dest} type {tgt_types[dest]} -> {s_type}: added {versioned}")
                    dest = versioned
            mapping.append((col, dest))

        cols = ", ".join([q(c) for c in audit_targets] + [q(d) for _, d in mapping] + [RECORD_COL])
        vals = ", ".join(audit_exprs[:4] + [f"s.{q(c)}" for c, _ in mapping] + ["OBJECT_CONSTRUCT_KEEP_NULL(s.*)"])
        n = _exec_count(session, f"INSERT INTO {target} ({cols}) SELECT {vals} FROM {src} s")
        if notes:
            _log(session, run_id, rule_id, "COMPLETED", "Failure table evolved: " + "; ".join(notes), None)
        return n
    except Exception as e:
        err = str(e)[:900]
        # Last resort: keep the full row even if the typed columns can't be written
        try:
            audit_targets = AUDIT_COLS
            try:
                audit_targets = [r["name"] for r in session.sql(f"DESCRIBE TABLE {target}").collect()][:4]
                session.sql(f"ALTER TABLE {target} ADD COLUMN IF NOT EXISTS {RECORD_COL} VARIANT").collect()
            except Exception:
                pass
            cols = ", ".join([q(c) for c in audit_targets] + [RECORD_COL])
            n = _exec_count(session, f"INSERT INTO {target} ({cols}) SELECT {', '.join(audit_exprs[:4])}, "
                                     f"OBJECT_CONSTRUCT_KEEP_NULL(s.*) FROM {src} s")
            _log(session, run_id, rule_id, "WARNING",
                 f"Typed failure-row insert failed; stored {n} row(s) in {RECORD_COL} only", err)
            return n
        except Exception as e2:
            _log(session, run_id, rule_id, "WARNING", "Failed-row capture skipped; rule result is still recorded",
                 f"{err} | fallback: {str(e2)[:500]}")
            return -1


def _exec_count(session, sql):
    rows = session.sql(sql).collect()
    try:
        return int(rows[0][0]) if rows else 0
    except Exception:
        return 0


def _log(session, run_id, rule_id, status, message, error):
    try:
        session.sql(
            "INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, "
            "START_TIMESTAMP, END_TIMESTAMP, STATUS, LOG_MESSAGE, ERROR_MESSAGE) "
            "SELECT TRY_TO_NUMBER(?), TRY_TO_NUMBER(?), 'SP_CAPTURE_FAILED_ROWS', 'CAPTURE_FAILED_ROWS', "
            "CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP(), ?, ?, ?",
            params=[run_id or "", rule_id or "", status, message[:4000], error]).collect()
    except Exception:
        pass
$$;
