"""Build the DQ Framework Native App from the repo sources.

The repo (ddl_dml/, procedures/, app/) stays the single source for development. This script
regenerates two folders under dq_native_app/app/ and never edits the repo:

  scripts/framework.sql   ddl_dml/V*.sql + procedures/**/R__*.sql, rewritten for the app
  streamlit/              copy of app/ with the framework-location lookup pointed at the app

Hand-written files in dq_native_app/app/ (manifest.yml, setup_script.sql, README.md) are left alone.

Usage:  python dq_native_app/build.py
"""

import glob
import io
import json
import os
import re
import shutil
import sys

from snowflake.connector.util_text import split_statements

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
OUT = os.path.join(HERE, "app")
DDL_DIR = os.path.join(REPO, "ddl_dml")
PROC_DIR = os.path.join(REPO, "procedures")
HANDLER_DIR = os.path.join(PROC_DIR, "Handlers")
APP_DIR = os.path.join(REPO, "app")

# Repo files that are not part of the app (Workspace/container-runtime deploy only)
STREAMLIT_SKIP = {"pyproject.toml", "uv.lock", "snowflake.yml", ".ruff_cache", "__pycache__"}

# Order of text replacements matters: most specific first
REPLACEMENTS = [
    ("{{framework_db}}.{{framework_schema}}", "METADATA"),
    ("{{framework_schema}}", "METADATA"),
    ("{{error_schema}}", "DQ_ERRORS"),
    ('"DQ_FRAMEWORK"."METADATA"', "METADATA"),
    ("DQ_FRAMEWORK.METADATA.", "METADATA."),
    ('"DQ_FRAMEWORK.METADATA"', '"METADATA"'),
    ('q_ident("DQ_FRAMEWORK")', 'q_ident(session.sql("SELECT CURRENT_DATABASE()").collect()[0][0])'),
    # Native Apps don't allow unrestricted caller's rights; app procedures use the app's privileges
    ("EXECUTE AS CALLER", "EXECUTE AS OWNER"),
]

# DQ_FRAMEWORK may only remain as a query-tag value or the seed row setup_script.sql overwrites
ALLOWED_LEFTOVER = re.compile(
    r"""\\?"app\\?":\\?"DQ_FRAMEWORK\\?"|:app::STRING = 'DQ_FRAMEWORK'|\('DQ_FRAMEWORK', 'METADATA',""")

# Streamlit patches: (file, old, new). Each must match, so repo changes are caught at build time.
STREAMLIT_PATCHES = [
    ("shared/db.py", '_DEFAULT_DB = "DQ_FRAMEWORK"',
     '_DEFAULT_DB = session.sql("SELECT CURRENT_DATABASE()").collect()[0][0]'),
    # The cost dashboard is a separate Snowsight artifact in the provider account
    ("pages/home.py", 'link=("Cost dashboard", COST_DASHBOARD_URL))', "link=None)"),
    # Native-only Cost page (streamlit_extra/pages/cost.py) in its own Observability nav group.
    # streamlit_app.py writes emoji as \u escapes, so these are raw strings.
    ("streamlit_app.py", "from pages.schedules import page as schedules_page\n",
     "from pages.schedules import page as schedules_page\nfrom pages.cost import page as cost_page\n"),
    ("streamlit_app.py", r'    "\u23f0 Schedules": schedules_page,' + "\n}",
     r'    "\u23f0 Schedules": schedules_page,' + "\n" + r'    "\U0001f4b0 Cost": cost_page,' + "\n}"),
    ("streamlit_app.py", r'    ("Results", ["\U0001f4ca Results", "\U0001f9fe Error Records", "\U0001f504 Reconciliation"]),' + "\n]",
     r'    ("Results", ["\U0001f4ca Results", "\U0001f9fe Error Records", "\U0001f504 Reconciliation"]),' + "\n"
     + r'    ("Observability", ["\U0001f4b0 Cost"]),' + "\n]"),
]

# Native-only Streamlit files, copied over the app/ copy before patching
STREAMLIT_EXTRA = os.path.join(HERE, "streamlit_extra")


def sql_files() -> list[str]:
    """Same order as utility/deploy.py: V-scripts, orchestrators, other procedures, handlers."""
    files = sorted(glob.glob(os.path.join(DDL_DIR, "V*__*.sql")),
                   key=lambda p: [int(x) for x in re.match(r"V([\d.]+)__", os.path.basename(p)).group(1).split(".")])
    ordered = ("R__execute_dq_rules_master.sql", "R__execute_dq_rules_project.sql")
    files += [os.path.join(PROC_DIR, f) for f in ordered]
    files += [p for p in sorted(glob.glob(os.path.join(PROC_DIR, "R__*.sql"))) if os.path.basename(p) not in ordered]
    files += sorted(glob.glob(os.path.join(HANDLER_DIR, "R__*.sql")))
    return files


def head(stmt: str) -> str:
    """Statement text without leading comment lines, upper-cased, for classification."""
    lines = [ln for ln in stmt.splitlines() if ln.strip() and not ln.strip().startswith("--")]
    return " ".join(lines).strip().upper()


def rewrite(text: str) -> str:
    for old, new in REPLACEMENTS:
        text = text.replace(old, new)
    return text


# Setup scripts can't run USE, so every object a statement creates or changes gets METADATA.
QUALIFY = re.compile(
    r"(?is)^(\s*(?:--[^\n]*\n\s*)*)"
    r"(CREATE\s+(?:OR\s+REPLACE\s+)?(?:TABLE|SEQUENCE|PROCEDURE|FUNCTION|VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?"
    r"|ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?|DROP\s+PROCEDURE\s+(?:IF\s+EXISTS\s+)?"
    r"|MERGE\s+INTO\s+|INSERT\s+INTO\s+|DELETE\s+FROM\s+)"
    r"(?!METADATA\.|DQ_ERRORS\.)(?=[A-Za-z_\"])")


def qualify(body: str, h: str) -> str:
    body = QUALIFY.sub(r"\1\2METADATA.", body, count=1)
    if h.startswith("CREATE"):
        # Column defaults that use a sequence (V1.5 DQ_RULE_RECOMMENDATIONS)
        body = re.sub(r"\bDEFAULT\s+(?!METADATA\.)(\w+_SEQ)\.NEXTVAL", r"DEFAULT METADATA.\1.NEXTVAL", body)
    if h.startswith("EXECUTE IMMEDIATE"):
        # Guarded ALTERs in anonymous blocks (V1.7 IS_OVERRIDDEN)
        body = re.sub(r"(?i)\bALTER TABLE\s+(?!METADATA\.)(DQ_\w+)", r"ALTER TABLE METADATA.\1", body)
    return body


def build_sql() -> tuple[list[str], list[str], list[str]]:
    """Return (statements for framework.sql, cost view statements, notes on dropped statements)."""
    stmts, views, notes = [], [], []
    for path in sql_files():
        name = os.path.relpath(path, REPO)
        with open(path, encoding="utf-8") as fh:
            sql = fh.read()
        stmts.append(f"-- ===== {name}")
        for stmt, _ in split_statements(io.StringIO(sql), remove_comments=False):
            h = head(stmt)
            if not h:
                continue
            if re.match(r"USE (DATABASE|SCHEMA)\b", h):
                continue
            if re.match(r"GRANT .* TO ROLE\b", h):
                notes.append(f"{name}: dropped account-role grant: {h[:90]}")
                continue
            if re.match(r"CREATE (OR REPLACE )?TASK\b", h):
                notes.append(f"{name}: dropped task (needs a consumer warehouse): {h[:90]}")
                continue
            body = qualify(rewrite(stmt.strip().rstrip(";")), h)
            if re.match(r"CREATE (OR REPLACE )?VIEW\b", h) and (
                    "ACCOUNT_USAGE" in h or re.search(r"\bV_DQ_(COST|AI)_", h)):
                # Views over SNOWFLAKE.ACCOUNT_USAGE need USAGE_VIEWER, granted only after install
                views.append(body)
                continue
            stmts.append(body + ";")
    return stmts, views, notes


def cost_views_proc(views: list[str]) -> str:
    stmts = json.dumps(views, indent=1)
    if "'''" in stmts or "$$" in stmts:
        sys.exit("cost view SQL contains ''' or $$; cannot embed it in SP_ENABLE_COST_VIEWS")
    return f"""-- ===== generated by build.py from the V*.sql cost views
CREATE OR REPLACE PROCEDURE METADATA.SP_ENABLE_COST_VIEWS()
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'main'
EXECUTE AS OWNER
AS $$
import json

STATEMENTS = json.loads(r'''{stmts}''')


def main(session):
    \"\"\"Create the cost views; returns per-view status and never raises (USAGE_VIEWER may not be granted yet).\"\"\"
    out = {{}}
    for sql in STATEMENTS:
        name = sql.split("METADATA.", 1)[1].split()[0]
        try:
            session.sql(sql).collect()
            out[name] = "created"
        except Exception as e:
            out[name] = "skipped: " + str(e)[:200]
    return out
$$;"""


def check_leftovers(text: str) -> None:
    bad = []
    for i, line in enumerate(text.splitlines(), 1):
        # Only schemachange variables; the rule library's own {{SOURCE_TABLE}}-style tokens are expected
        if re.search(r"\{\{\s*(framework_db|framework_schema|error_schema)\s*\}\}", line):
            bad.append(f"line {i}: unresolved placeholder: {line.strip()[:120]}")
        if "DQ_FRAMEWORK" in ALLOWED_LEFTOVER.sub("", line):
            bad.append(f"line {i}: hard-coded DQ_FRAMEWORK: {line.strip()[:120]}")
    if bad:
        sys.exit("framework.sql still references the repo deployment:\n  " + "\n  ".join(bad))


def clear_dir(path: str) -> None:
    """Empty a generated folder. Deletes files one by one: shutil.rmtree leaves directories behind
    on the Workspace stage mount, and stale files would otherwise be shipped in the package."""
    for root, _, files in os.walk(path):
        for f in files:
            os.remove(os.path.join(root, f))
    os.makedirs(path, exist_ok=True)


def build_streamlit() -> None:
    dest = os.path.join(OUT, "streamlit")
    clear_dir(dest)
    shutil.copytree(APP_DIR, dest, dirs_exist_ok=True,
                    ignore=lambda d, names: [n for n in names if n in STREAMLIT_SKIP])
    shutil.copytree(STREAMLIT_EXTRA, dest, dirs_exist_ok=True,
                    ignore=lambda d, names: [n for n in names if n in STREAMLIT_SKIP])
    for rel, old, new in STREAMLIT_PATCHES:
        path = os.path.join(dest, rel)
        with open(path, encoding="utf-8") as fh:
            src = fh.read()
        if old not in src:
            sys.exit(f"streamlit patch no longer matches {rel}: {old!r} — update STREAMLIT_PATCHES in build.py")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(src.replace(old, new))


def main() -> None:
    stmts, views, notes = build_sql()
    stmts.append(cost_views_proc(views))
    text = "-- GENERATED by dq_native_app/build.py from the repo. Do not edit; change the repo and rebuild.\n\n"
    text += "\n\n".join(stmts) + "\n"
    check_leftovers(text)

    scripts = os.path.join(OUT, "scripts")
    clear_dir(scripts)
    with open(os.path.join(scripts, "framework.sql"), "w", encoding="utf-8") as fh:
        fh.write(text)
    build_streamlit()

    print(f"scripts/framework.sql: {sum(1 for s in stmts if not s.startswith('-- ====='))} statements, "
          f"{len(views)} cost views in SP_ENABLE_COST_VIEWS")
    print("streamlit/: copied from app/ with", len(STREAMLIT_PATCHES), "patches")
    for n in notes:
        print("  note:", n)


if __name__ == "__main__":
    main()
