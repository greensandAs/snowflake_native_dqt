"""Run a SQL test script statement by statement and print every result set (compact, one line per row).
Usage: python3 utility/run_test.py demo/08_incremental_test.sql > demo/_results/08.out
"""
import io
import os
import sys

import snowflake.connector
from snowflake.connector.util_text import split_statements

VARS = {"framework_db": "DQ_FRAMEWORK", "framework_schema": "METADATA", "error_schema": "DQ_ERRORS"}
QUIET = ("INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "USE", "ALTER", "TRUNCATE", "DROP")

conn = snowflake.connector.connect(
    host=os.environ["SNOWFLAKE_HOST"], account=os.environ["SNOWFLAKE_ACCOUNT"],
    token=open(os.environ["SNOWFLAKE_TOKEN_FILE_PATH"]).read().strip(),
    authenticator="oauth", role="DWHBI_DEVELOPER", warehouse="DWHBI_DEVELOPER_WH")
src = open(sys.argv[1], encoding="utf-8").read()
for k, v in VARS.items():
    src = src.replace("{{" + k + "}}", v)

n = 0
for stmt, _ in split_statements(io.StringIO(src), remove_comments=True):
    if not stmt.strip():
        continue
    n += 1
    head = " ".join(stmt.split())[:110]
    try:
        cur = conn.cursor()
        cur.execute(stmt)
        if cur.description and not head.upper().startswith(QUIET):
            cols = [d[0] for d in cur.description]
            print(f"\n[{n}] {head}")
            for r in cur.fetchmany(25):
                print("    " + " | ".join(f"{c}={' '.join(str(v).split())}" for c, v in zip(cols, r)))
        else:
            print(f"[{n}] ok: {head[:90]}")
    except Exception as e:
        print(f"\n[{n}] ERROR: {head}\n    {' '.join(str(e).split())[:500]}")
    sys.stdout.flush()
