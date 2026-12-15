"""Run one or more SQL files against Snowflake with schemachange {{var}} substitution.
Usage: python3 utility/run_sql.py <file.sql> [...]
"""
import os
import sys

import snowflake.connector

VARS = {"framework_db": "DQ_FRAMEWORK", "framework_schema": "METADATA", "error_schema": "DQ_ERRORS"}

conn = snowflake.connector.connect(
    host=os.environ["SNOWFLAKE_HOST"], account=os.environ["SNOWFLAKE_ACCOUNT"],
    token=open(os.environ["SNOWFLAKE_TOKEN_FILE_PATH"]).read().strip(),
    authenticator="oauth", role="DWHBI_DEVELOPER", warehouse="DWHBI_DEVELOPER_WH")

rc = 0
for path in sys.argv[1:]:
    sql = open(path, encoding="utf-8").read()
    for k, v in VARS.items():
        sql = sql.replace("{{" + k + "}}", v)
    try:
        for cur in conn.execute_string(sql, remove_comments=True):
            if cur.description and cur.rowcount and cur.rowcount < 50:
                cols = [d[0] for d in cur.description]
                for row in cur.fetchall():
                    print("   ", dict(zip(cols, row)))
        print("OK  ", path)
    except Exception as e:
        rc = 1
        print("FAIL", path, "::", str(e).splitlines()[0][:400])
sys.exit(rc)
