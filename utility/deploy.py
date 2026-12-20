# DQ Framework deployment utility: platform setup, framework DDL/procedures, Streamlit app, grants
# Co-authored with CoCo
from __future__ import annotations

import glob
import io
import os
import sys
import time

try:
    import snowflake.connector
    from snowflake.connector.util_text import split_statements
except ImportError:
    sys.exit("snowflake-connector-python is required:  pip install snowflake-connector-python")


def _resolve_script_dir() -> str:
    # __file__ is undefined when run on a Workspaces/notebook kernel
    try:
        return os.path.dirname(os.path.abspath(__file__))
    except NameError:
        cwd = os.getcwd()
        for candidate in (cwd, os.path.join(cwd, "utility")):
            if os.path.exists(os.path.join(candidate, "deploy.py")):
                return candidate
        return os.path.join(cwd, "utility")


# ── Paths — resolve relative to this script's location (DQM/utility/) ──
SCRIPT_DIR = _resolve_script_dir()
PROJECT_ROOT = os.path.dirname(SCRIPT_DIR)  # DQM/
INFRA_DIR = os.path.join(PROJECT_ROOT, "infra")
DDL_DIR = os.path.join(PROJECT_ROOT, "ddl_dml")
SEED_FILE = os.path.join(PROJECT_ROOT, "ddl_dml", "V1.1.0__seed_metadata.sql")
PROC_DIR = os.path.join(PROJECT_ROOT, "procedures")
HANDLER_DIR = os.path.join(PROC_DIR, "Handlers")
APP_DIR = os.path.join(PROJECT_ROOT, "app")
AI_DIR = os.path.join(PROJECT_ROOT, "ai")  # semantic view, glossary search, Cortex Agent (V1.9.2)
GRANTS_FILE = os.path.join(PROJECT_ROOT, "early_access_rollout.sql")

FRAMEWORK_DB = "DQ_FRAMEWORK"
FRAMEWORK_SCHEMA = "METADATA"

# ── Platform objects (created by infra/V0.0.0__platform_setup.sql) ──
ADMIN_ROLE = "ACCOUNTADMIN"
OWNER_ROLE = "DWHBI_DEVELOPER"
OWNER_WAREHOUSE = "DWHBI_DEVELOPER_WH"
COMPUTE_POOL = "DQM_COMPUTE_POOL_XS"

# ── Streamlit app ──
APP_SCHEMA = "APP"
APP_NAME = "DQAPP_EA"
APP_TITLE = "DATA QUALITY APP (EA)"
APP_STAGE = f"{FRAMEWORK_DB}.{APP_SCHEMA}.{APP_NAME}_SRC"
APP_RUNTIME = "SYSTEM$ST_CONTAINER_RUNTIME_PY3_11"

# "all" runs every phase in this order
PHASE_ORDER = ("infra", "tables", "seed", "procedures", "ai", "streamlit", "grants")
PHASES = PHASE_ORDER + ("all",)
# Phases needing account-level privileges run as ADMIN_ROLE; everything else as
# OWNER_ROLE so the objects it creates are owned by DWHBI_DEVELOPER.
ADMIN_PHASES = ("infra", "grants")

# Schemachange-compatible variable substitution
VARS = {
    "framework_db": FRAMEWORK_DB,
    "framework_schema": FRAMEWORK_SCHEMA,
    "error_schema": "DQ_ERRORS",
}


def get_connection():
    token_path = os.environ.get("SNOWFLAKE_TOKEN_FILE_PATH", "/snowflake/session/token")
    if os.path.exists(token_path) and os.environ.get("SNOWFLAKE_HOST"):
        with open(token_path) as fh:
            token = fh.read().strip()
        return snowflake.connector.connect(
            host=os.environ["SNOWFLAKE_HOST"],
            account=os.environ.get("SNOWFLAKE_ACCOUNT"),
            token=token,
            authenticator="oauth",
            warehouse=os.environ.get("SNOWFLAKE_WAREHOUSE", "COMPUTE_WH"),
        )
    return snowflake.connector.connect(
        account=os.environ["SNOWFLAKE_ACCOUNT"],
        user=os.environ["SNOWFLAKE_USER"],
        password=os.environ.get("SNOWFLAKE_PASSWORD"),
        authenticator=os.environ.get("SNOWFLAKE_AUTHENTICATOR", "snowflake"),
        role=os.environ.get("SNOWFLAKE_ROLE"),
        warehouse=os.environ.get("SNOWFLAKE_WAREHOUSE", "COMPUTE_WH"),
    )


def _short(err: str) -> str:
    # First two lines carry the error code and the actual reason
    return " ".join(err.splitlines()[:2]) if err else ""


def _is_comment_only(stmt: str) -> bool:
    return all(not ln.strip() or ln.strip().startswith("--") for ln in stmt.splitlines())


def run_file(conn, path: str) -> tuple[bool, str]:
    with open(path, encoding="utf-8", errors="replace") as fh:
        sql = fh.read()
    # Substitute schemachange {{var}} placeholders
    for key, val in VARS.items():
        sql = sql.replace("{{" + key + "}}", val)
    try:
        # Comments are kept (procedure bodies need them), but a trailing comment-only
        # chunk after the last ';' would be sent as an "Empty SQL statement"
        for stmt, _ in split_statements(io.StringIO(sql), remove_comments=False):
            if _is_comment_only(stmt):
                continue
            conn.cursor().execute(stmt)
        return True, ""
    except Exception as e:
        return False, str(e)


def collect_files(phase: str) -> list[str]:
    files: list[str] = []
    if phase == "infra":
        files.extend(sorted(glob.glob(os.path.join(INFRA_DIR, "V*__*.sql"))))
    if phase == "tables":
        # DDL files: V1.0.0__create_framework_tables.sql etc.
        ddl_files = sorted(glob.glob(os.path.join(DDL_DIR, "V*__*.sql")))
        # Exclude seed files from DDL phase (they go in "seed")
        files.extend(f for f in ddl_files if "seed" not in os.path.basename(f).lower())
    if phase == "seed":
        # Seed files: V1.1.0__seed_metadata.sql or any file with "seed" in name
        seed_files = sorted(glob.glob(os.path.join(DDL_DIR, "V*__*seed*.sql")))
        if seed_files:
            files.extend(seed_files)
        elif os.path.exists(SEED_FILE):
            files.append(SEED_FILE)
    if phase == "procedures":
        # Orchestrators first (order matters: master before project), then the
        # remaining top-level procs (profiler, recommender, rule library)
        ordered = ("R__execute_dq_rules_master.sql", "R__execute_dq_rules_project.sql")
        for fn in ordered:
            p = os.path.join(PROC_DIR, fn)
            if os.path.exists(p):
                files.append(p)
        files.extend(
            p for p in sorted(glob.glob(os.path.join(PROC_DIR, "R__*.sql")))
            if os.path.basename(p) not in ordered
        )
        # Then all handlers
        files.extend(sorted(glob.glob(os.path.join(HANDLER_DIR, "R__*.sql"))))
    if phase == "ai":
        # Semantic view, then the search service, then the agent that uses both (V1__, V2__, V3__)
        files.extend(sorted(glob.glob(os.path.join(AI_DIR, "V*__*.sql"))))
    if phase == "grants" and os.path.exists(GRANTS_FILE):
        files.append(GRANTS_FILE)
    return files


def _exec(conn, sql: str):
    return conn.cursor().execute(sql).fetchall()


def set_context(conn, phase: str) -> None:
    role = ADMIN_ROLE if phase in ADMIN_PHASES else OWNER_ROLE
    _exec(conn, f"USE ROLE {role}")
    # Keep ownership with the primary role only
    _exec(conn, "USE SECONDARY ROLES NONE")
    if phase != "infra":
        _exec(conn, f"USE WAREHOUSE {OWNER_WAREHOUSE}")
        _exec(conn, f"USE DATABASE {FRAMEWORK_DB}")
        _exec(conn, f"USE SCHEMA {FRAMEWORK_SCHEMA}")


def grant_owner_role_to_current_user(conn) -> None:
    user = _exec(conn, "SELECT CURRENT_USER()")[0][0]
    _exec(conn, f'GRANT ROLE {OWNER_ROLE} TO USER "{user}"')


def _app_artifacts() -> list[str]:
    """Artifacts listed in app/snowflake.yml (falls back to every file under app/)."""
    try:
        import yaml

        with open(os.path.join(APP_DIR, "snowflake.yml"), encoding="utf-8") as fh:
            spec = yaml.safe_load(fh)
        for mixin in (spec.get("mixins") or {}).values():
            if mixin.get("artifacts"):
                return list(mixin["artifacts"])
        for entity in (spec.get("entities") or {}).values():
            if entity.get("artifacts"):
                return list(entity["artifacts"])
    except Exception as e:
        print(f"  Warning: could not read artifacts from snowflake.yml ({e}); uploading app/ tree")
    skip = {"snowflake.yml", "environment.yml"}
    return sorted(
        os.path.relpath(os.path.join(root, fn), APP_DIR)
        for root, _, names in os.walk(APP_DIR)
        for fn in names
        if fn not in skip and "__pycache__" not in root
    )


def deploy_streamlit(conn) -> tuple[int, list[tuple[str, str]]]:
    """Upload app/ to a stage and (re)create the Streamlit app as OWNER_ROLE."""
    failed: list[tuple[str, str]] = []
    _exec(conn, f"CREATE SCHEMA IF NOT EXISTS {FRAMEWORK_DB}.{APP_SCHEMA}")
    _exec(
        conn,
        f"CREATE STAGE IF NOT EXISTS {APP_STAGE} "
        "ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE') DIRECTORY = (ENABLE = TRUE) "
        "COMMENT = 'Source files for the DQ Framework Streamlit app'",
    )
    uploaded = 0
    for rel in _app_artifacts():
        local = os.path.join(APP_DIR, rel)
        if not os.path.exists(local):
            failed.append((f"app/{rel}", "artifact listed in snowflake.yml not found"))
            continue
        subdir = os.path.dirname(rel).replace(os.sep, "/")
        target = f"@{APP_STAGE}/{subdir}" if subdir else f"@{APP_STAGE}"
        try:
            _exec(conn, f"PUT 'file://{local}' '{target}' AUTO_COMPRESS = FALSE OVERWRITE = TRUE")
            uploaded += 1
        except Exception as e:
            failed.append((f"app/{rel}", str(e)))
    print(f"  Uploaded {uploaded} file(s) to @{APP_STAGE}")

    fq_app = f"{FRAMEWORK_DB}.{APP_SCHEMA}.{APP_NAME}"
    try:
        _exec(
            conn,
            f"CREATE OR REPLACE STREAMLIT {fq_app}\n"
            f"  FROM '@{APP_STAGE}'\n"
            "  MAIN_FILE = 'streamlit_app.py'\n"
            f"  QUERY_WAREHOUSE = {OWNER_WAREHOUSE}\n"
            f"  COMPUTE_POOL = {COMPUTE_POOL}\n"
            f"  RUNTIME_NAME = '{APP_RUNTIME}'\n"
            f"  TITLE = '{APP_TITLE}'\n"
            "  COMMENT = 'DQ Framework admin UI (deployed by utility/deploy.py)'",
        )
        print(f"  OK: STREAMLIT {fq_app} (owner {OWNER_ROLE}, pool {COMPUTE_POOL}, wh {OWNER_WAREHOUSE})")
    except Exception as e:
        failed.append((f"STREAMLIT {fq_app}", str(e)))
    return (0 if failed else 1), failed


def deploy(phase: str = "all") -> int:
    phases = PHASE_ORDER if phase == "all" else (phase,)
    print(f"Phase(s): {', '.join(phases)}")
    if "tables" in phases:
        print("'tables' phase uses CREATE TABLE IF NOT EXISTS — existing tables/data preserved.")

    conn = get_connection()
    ok, failed = 0, []
    t0 = time.time()
    for p in phases:
        print(f"\n── {p} ──")
        try:
            set_context(conn, p)
        except Exception as e:
            failed.append((f"[{p}] session context", str(e)))
            print(f"  FAIL: could not set role/context for '{p}': {_short(str(e))}")
            if p == "infra" or phase != "all":
                break
            continue

        if p == "streamlit":
            n_ok, errs = deploy_streamlit(conn)
            ok += n_ok
            failed.extend(errs)
            for rel, err in errs:
                print(f"  FAIL: {rel}\n       {_short(err)}")
            continue

        files = collect_files(p)
        if not files:
            print(f"  No files found for phase '{p}' (project root: {PROJECT_ROOT}).")
            continue
        for f in files:
            rel = os.path.relpath(f, PROJECT_ROOT)
            success, err = run_file(conn, f)
            if success:
                ok += 1
                print(f"  OK: {rel}")
            else:
                failed.append((rel, err))
                print(f"  FAIL: {rel}\n       {_short(err)}")

        if p == "infra":
            try:
                grant_owner_role_to_current_user(conn)
                print(f"  OK: granted {OWNER_ROLE} to current user")
            except Exception as e:
                failed.append((f"GRANT ROLE {OWNER_ROLE}", str(e)))
            if failed:
                # Later phases depend on the role, warehouse and database
                print("  Infra setup failed — stopping.")
                break

    conn.close()
    dur = time.time() - t0
    print(f"\nDone in {dur:.1f}s — {ok} succeeded, {len(failed)} failed.")
    if failed:
        print("\nFailures:")
        for rel, err in failed:
            print(f"  - {rel}: {_short(err)}")
        return 1
    return 0


def _in_kernel() -> bool:
    return "ipykernel" in sys.modules or "IPython" in sys.modules


if __name__ == "__main__":
    # On a kernel, sys.argv holds kernel args (e.g. "-f conn.json"), so only accept known phases
    args = [a for a in sys.argv[1:] if a.lstrip("-") != "phase"]
    arg = args[0].lstrip("-") if args else "all"
    phase = arg if arg in PHASES else "all"
    rc = deploy(phase=phase)
    if not _in_kernel():
        sys.exit(rc)
    elif rc:
        print(f"Deployment finished with exit code {rc}.")
