-- DQ rules master orchestrator: full + selective (Option B) rule execution with RUN_SCOPE tracking
-- V1.8.0: P_MODE (AUTO | FULL | INCREMENTAL) - incremental window, per-rule scope and dataset watermark
-- V1.9.0: schema drift check before the rules run; DQ_DATASET.DRIFT_POLICY = WARN | SKIP_BROKEN | BLOCK; returns 409
--         when rules were skipped or the run was blocked by drift
-- V1.9.1: a failed drift check blocks the run (409) unless DRIFT_POLICY = WARN
-- V1.9.2: uniqueness rules default to scope NEW_VS_ALL in incremental runs (UNIQ_SCOPE in the rule payload)
-- V1.10: rules mapped to SP_DQ_CHECK_ENGINE run as one engine call per scope group (one scan for row and aggregate rules)
-- Business impact (V1.9.2 DDL): failed rules are scored for business impact (SP_SCORE_BUSINESS_IMPACT) at the end of the run, best-effort
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
-- The 3-argument version would stay as an ambiguous overload next to the new signature
DROP PROCEDURE IF EXISTS EXECUTE_DQ_RULES_MASTER(NUMBER, NUMBER, VARCHAR);
CREATE OR REPLACE PROCEDURE EXECUTE_DQ_RULES_MASTER("P_DATASET_ID" NUMBER(38, 0), "P_PARALLEL_JOBS" NUMBER(38, 0) DEFAULT 2, "P_RULE_CONFIG_IDS" VARCHAR DEFAULT NULL, "P_MODE" VARCHAR DEFAULT 'AUTO')
RETURNS NUMBER(38, 0)
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python', 'pandas')
HANDLER = 'main'
EXECUTE AS CALLER
AS '
import snowflake.snowpark as snowpark
import datetime
import json
import re
from json.decoder import JSONDecodeError

def main(session: snowpark.Session, P_DATASET_ID, P_PARALLEL_JOBS, P_RULE_CONFIG_IDS=None, P_MODE="AUTO"):

    # --- Helper to quote SQL identifiers ---
    def q_ident(name: str) -> str:
        """Quotes an identifier for safe SQL use."""
        if name is None: return "NULL"
        name = name.strip(''"'') 
        return ''"'' + name.replace(''"'', ''""'') + ''"''

    # --- Framework location: read from DQ_JOB_EXEC_CONFIG (single source of truth) ---
    # Must use fully-qualified reference because EXECUTE AS CALLER means the session
    # context is the caller''s (e.g. USER$ASLAM.PUBLIC), not the procedure''s home schema.
    _DEFAULT_FQN = "DQ_FRAMEWORK.METADATA"
    try:
        _cfg_row = session.sql(
            f"SELECT DQ_DB_NAME, DQ_SCHEMA_NAME FROM {_DEFAULT_FQN}.DQ_JOB_EXEC_CONFIG LIMIT 1"
        ).collect()[0]
        FRAMEWORK_DB = q_ident(_cfg_row["DQ_DB_NAME"])
        FRAMEWORK_SCHEMA = q_ident(_cfg_row["DQ_SCHEMA_NAME"])
    except Exception:
        FRAMEWORK_DB = q_ident("DQ_FRAMEWORK")
        FRAMEWORK_SCHEMA = q_ident("METADATA")
    FRAMEWORK_PATH = f"{FRAMEWORK_DB}.{FRAMEWORK_SCHEMA}"

    def _cost_log(anchor_type, dataset_id=None, run_id=None, rule_config_id=None, query_id=None):
        """Best-effort: record an anchor query id for cost attribution (V1.6.0 views). Never raises."""
        try:
            if not query_id:
                job = session.sql("SELECT 1").collect_nowait()
                job.result()
                query_id = job.query_id
            session.sql(f"INSERT INTO {FRAMEWORK_PATH}.DQ_COST_QUERY_LOG "
                        f"(QUERY_ID, ANCHOR_TYPE, COMPONENT, DATASET_ID, RUN_ID, RULE_CONFIG_ID) VALUES (?, ?, ?, TRY_TO_NUMBER(?), NULLIF(?, ''''), TRY_TO_NUMBER(?))",
                        params=[query_id, anchor_type, "DQ_RUN", "" if dataset_id is None else str(dataset_id),
                                "" if run_id is None else str(run_id), "" if rule_config_id is None else str(rule_config_id)]).collect()
        except Exception as e:
            print(f"cost log skipped: {e}")

    # Pin the active schema so unqualified refs in handlers resolve to the framework
    try:
        session.sql(f"USE SCHEMA {FRAMEWORK_PATH}").collect()
    except Exception:
        pass

    # --- Define Stage (Ensure @ is present for file operations) ---
    DQ_STAGE_NAME = f"@{FRAMEWORK_PATH}.DQ_FAILURES_STAGE" 

    def parallel_worker(worker_session, rule_config, config):
        """Execute a single SQL DQ rule and return its execution status and audit data."""
        start_time = datetime.datetime.now()
        
        try:
            sp_name = rule_config.get("SP_NAME")
            if not sp_name:
                end_time = datetime.datetime.now()
                return {
                    "status": "ERROR",
                    "code": config.get("EXECUTION_ERROR", 400),
                    "audit_log": {
                        "rule_config_id": rule_config.get("RULE_CONFIG_ID"),
                        "status": "ERROR",
                        "start_time": start_time,
                        "end_time": end_time,
                        "duration": (end_time - start_time).total_seconds(),
                        "error_message": f"Missing SP_NAME for rule {rule_config.get(''RULE_CONFIG_ID'')}"
                    }
                }
                
            sp_path = f"{FRAMEWORK_PATH}.{q_ident(sp_name)}"
            result = worker_session.call(sp_path, rule_config)
            
            end_time = datetime.datetime.now()
            result_status = "SUCCESS" if str(result) == str(config["SUCCESS_CODE"]) else "FAILURE" if str(result) == str(config["FAILED_CODE"]) else "ERROR"
            
            return {
                "status": result_status,
                "code": result,
                "audit_log": {
                    "rule_config_id": rule_config.get("RULE_CONFIG_ID"),
                    "start_time": start_time,
                    "end_time": end_time,
                    "duration": (end_time - start_time).total_seconds()
                }
            }
        except Exception as e:
            end_time = datetime.datetime.now()
            return {
                "status": "ERROR",
                "code": config.get("EXECUTION_ERROR", 400),
                "audit_log": {
                    "rule_config_id": rule_config.get("RULE_CONFIG_ID"),
                    "status": "ERROR",
                    "start_time": start_time,
                    "end_time": end_time,
                    "duration": (end_time - start_time).total_seconds(),
                    "error_message": f"Error during call to {sp_name}: {str(e)}"
                }
            }


    # =========================================================================
    # CHECK ENGINE (V1.10): rules mapped to SP_DQ_CHECK_ENGINE run as ONE call per scope group, so all row/aggregate
    # rules on the dataset share one table scan (schema rules need none). Each rule gets its own code, counted like a handler result.
    # =========================================================================
    ROW_ENGINE = "SP_DQ_CHECK_ENGINE"

    def run_row_engine(engine_rules):
        groups = {}
        for rc in engine_rules:
            groups.setdefault(rc.get("RUN_MODE") or "FULL", []).append(rc)
        jobs = []
        for mode, grp in groups.items():
            start_time = datetime.datetime.now()
            rules_json = json.dumps(grp, default=str).replace("\\\\", "\\\\\\\\").replace("''", "\\\\''")
            try:
                job = session.sql(f"CALL {FRAMEWORK_PATH}.{ROW_ENGINE}(PARSE_JSON(''{rules_json}'')::ARRAY)").collect_nowait()
                jobs.append((grp, job, start_time, None))
            except Exception as e:
                jobs.append((grp, None, start_time, str(e)[:500]))
        out = []
        for grp, job, start_time, err in jobs:
            codes = {}
            if job is not None:
                try:
                    rows = job.result()
                    res = rows[0][0] if rows else None
                    res = json.loads(res) if isinstance(res, str) else (res or {})
                    codes = res.get("codes") or {}
                    _cost_log("RULE", grp[0].get("DATASET_ID"), grp[0].get("DATASET_RUN_ID"), None, query_id=job.query_id)
                except Exception as e:
                    err = str(e)[:500]
            end_time = datetime.datetime.now()
            for rc in grp:
                code = codes.get(str(rc.get("RULE_CONFIG_ID")), config.get("EXECUTION_ERROR", 400))
                status = ("SUCCESS" if str(code) == str(config["SUCCESS_CODE"])
                          else "FAILURE" if str(code) == str(config["FAILED_CODE"]) else "ERROR")
                entry = {"rule_config_id": rc.get("RULE_CONFIG_ID"), "start_time": start_time, "end_time": end_time,
                         "duration": (end_time - start_time).total_seconds()}
                if status == "ERROR":
                    entry["status"] = "ERROR"
                    entry["error_message"] = err or f"{ROW_ENGINE} returned code {code}"
                out.append({"status": status, "code": code, "audit_log": entry})
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "ROW_ENGINE",
                                  f"{len(engine_rules)} row rule(s) in {len(groups)} engine call(s)",
                                  jobs[0][2] if jobs else datetime.datetime.now(), datetime.datetime.now(),
                                  "COMPLETED" if all(j[3] is None for j in jobs) else "WARNING", None))
        return out

    def execute_rules_async(session, rule_configs, config, parallel_jobs):
        """
        Execute rules using Snowflake async queries with batched concurrency.
        Fires up to `parallel_jobs` rules at a time, waits for the batch to complete,
        then fires the next batch. This prevents overwhelming the warehouse while
        still achieving true server-side parallelism within each batch.
        """

        def _dispatch_one(rc):
            """Fire a single rule async. Returns (job_info_dict)."""
            sp_name = rc.get("SP_NAME")
            if not sp_name:
                return {
                    "rule_config": rc,
                    "async_job": None,
                    "immediate_result": {
                        "status": "ERROR",
                        "code": config.get("EXECUTION_ERROR", 400),
                        "audit_log": {
                            "rule_config_id": rc.get("RULE_CONFIG_ID"),
                            "status": "ERROR",
                            "start_time": datetime.datetime.now(),
                            "end_time": datetime.datetime.now(),
                            "duration": 0,
                            "error_message": f"Missing SP_NAME for rule {rc.get(''RULE_CONFIG_ID'')}"
                        }
                    }
                }

            sp_path = f"{FRAMEWORK_PATH}.{q_ident(sp_name)}"
            # Escape backslashes first, then quotes, so regex patterns and quoted values survive the SQL literal
            rule_json = json.dumps(rc).replace("\\\\", "\\\\\\\\").replace("''", "\\\\''")
            call_sql = f"CALL {sp_path}(PARSE_JSON(''{rule_json}''))"
            start_time = datetime.datetime.now()

            try:
                async_job = session.sql(call_sql).collect_nowait()
                return {
                    "rule_config": rc,
                    "async_job": async_job,
                    "start_time": start_time,
                    "immediate_result": None
                }
            except Exception as e:
                return {
                    "rule_config": rc,
                    "async_job": None,
                    "immediate_result": {
                        "status": "ERROR",
                        "code": config.get("EXECUTION_ERROR", 400),
                        "audit_log": {
                            "rule_config_id": rc.get("RULE_CONFIG_ID"),
                            "status": "ERROR",
                            "start_time": start_time,
                            "end_time": datetime.datetime.now(),
                            "duration": 0,
                            "error_message": f"Async dispatch failed for {sp_name}: {str(e)}"
                        }
                    }
                }

        def _collect_one(job_info):
            """Collect result from one async job. Returns result dict."""
            if job_info["immediate_result"]:
                return job_info["immediate_result"]

            rc = job_info["rule_config"]
            async_job = job_info["async_job"]
            start_time = job_info["start_time"]
            sp_name = rc.get("SP_NAME", "UNKNOWN")

            try:
                query_result = async_job.result()
                end_time = datetime.datetime.now()
                _cost_log("RULE", rc.get("DATASET_ID"), rc.get("DATASET_RUN_ID"),
                          rc.get("RULE_CONFIG_ID"), query_id=async_job.query_id)

                if query_result and len(query_result) > 0:
                    result_code = query_result[0][0]
                else:
                    result_code = config.get("EXECUTION_ERROR", 400)

                result_status = ("SUCCESS" if str(result_code) == str(config["SUCCESS_CODE"])
                                 else "FAILURE" if str(result_code) == str(config["FAILED_CODE"])
                                 else "ERROR")

                return {
                    "status": result_status,
                    "code": result_code,
                    "audit_log": {
                        "rule_config_id": rc.get("RULE_CONFIG_ID"),
                        "start_time": start_time,
                        "end_time": end_time,
                        "duration": (end_time - start_time).total_seconds()
                    }
                }
            except Exception as e:
                end_time = datetime.datetime.now()
                return {
                    "status": "ERROR",
                    "code": config.get("EXECUTION_ERROR", 400),
                    "audit_log": {
                        "rule_config_id": rc.get("RULE_CONFIG_ID"),
                        "status": "ERROR",
                        "start_time": start_time,
                        "end_time": end_time,
                        "duration": (end_time - start_time).total_seconds(),
                        "error_message": f"Async collect failed for {sp_name}: {str(e)}"
                    }
                }

        # --- Batched execution: fire parallel_jobs at a time, wait, repeat ---
        all_results = []
        batch_size = max(1, int(parallel_jobs))

        for batch_start in range(0, len(rule_configs), batch_size):
            batch = rule_configs[batch_start:batch_start + batch_size]

            # Dispatch entire batch (non-blocking)
            batch_jobs = [_dispatch_one(rc) for rc in batch]

            # Collect entire batch (blocks until all in this batch finish)
            for job_info in batch_jobs:
                all_results.append(_collect_one(job_info))

        return all_results

    def format_for_sql(val, is_string=False):
        if val is None:
            return "NULL"
        if isinstance(val, datetime.datetime):
            val = val.strftime("%Y-%m-%d %H:%M:%S.%f")
            is_string = True
        if is_string:
            escaped_val = str(val).replace("''", "''''")
            return f"''{escaped_val}''"
        return str(val)

    def log_and_return(session, config, master_audit_logs, return_code):
        audit_log_path = f"{config[''DQ_DB_NAME'']}.{config[''DQ_SCHEMA_NAME'']}.DQ_RULE_AUDIT_LOG"
        if master_audit_logs:
            values_list = []
            for log in master_audit_logs:
                run_id_val = format_for_sql(log[0])
                proc_name = format_for_sql(log[1], is_string=True)
                step_name = format_for_sql(log[2], is_string=True)
                log_msg = format_for_sql(log[3], is_string=True)
                start_ts = format_for_sql(log[4], is_string=True)
                end_ts = format_for_sql(log[5], is_string=True)
                status = format_for_sql(log[6], is_string=True)
                error_message = format_for_sql(log[7], is_string=True)
                values_list.append(f"({run_id_val}, {proc_name}, {step_name}, {log_msg}, {start_ts}, {end_ts}, {status}, {error_message})")
            
            insert_sql = f"""
                INSERT INTO {audit_log_path}
                (DATASET_RUN_ID, PROCEDURE_NAME, STEP_NAME, LOG_MESSAGE, START_TIMESTAMP, END_TIMESTAMP, STATUS, ERROR_MESSAGE)
                VALUES {", ".join(values_list)}
            """
            session.sql(insert_sql).collect()
        return return_code

    master_start_time = datetime.datetime.now()
    master_audit_logs = []
    config = {}
    
    run_id_seq_path = f"{FRAMEWORK_PATH}.RUN_ID_SEQ.NEXTVAL"
    run_id = session.sql(f"SELECT {run_id_seq_path}").collect()[0][0]
    _cost_log("ROOT", int(P_DATASET_ID), run_id)

    try:
        step_start_time = datetime.datetime.now()
        config_table_path = f"{FRAMEWORK_PATH}.DQ_JOB_EXEC_CONFIG"
        
        config_sql = f"""
            SELECT SUCCESS_CODE, FAILED_CODE, EXECUTION_ERROR, DQ_DB_NAME, DQ_SCHEMA_NAME
            FROM {config_table_path} LIMIT 1
        """
        config_result = session.sql(config_sql).collect()
        step_end_time = datetime.datetime.now()
        
        if not config_result:
            config = {
                "DQ_DB_NAME": FRAMEWORK_DB, 
                "DQ_SCHEMA_NAME": FRAMEWORK_SCHEMA, 
                "EXECUTION_ERROR": 404
            }
            master_audit_logs.append((0, "EXECUTE_DQ_RULES_MASTER", "CONFIG_LOADING", "Configuration not found in DQ_JOB_EXEC_CONFIG", step_start_time, step_end_time, "FAILED", "Configuration not found in DQ_JOB_EXEC_CONFIG"))
            return log_and_return(session, config, master_audit_logs, 404)
            
        config = config_result[0].as_dict()
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "CONFIG_LOADING","Captured the configuartion details" ,step_start_time, step_end_time, "COMPLETED", None))
    except Exception as e:
        config = {
            "DQ_DB_NAME": FRAMEWORK_DB, 
            "DQ_SCHEMA_NAME": FRAMEWORK_SCHEMA, 
            "EXECUTION_ERROR": 404
        }
        master_audit_logs.append((0, "EXECUTE_DQ_RULES_MASTER", "CONFIG_LOADING", f"Failed to retrieve config: {str(e)}", step_start_time, datetime.datetime.now(), "FAILED", f"Failed to retrieve config: {str(e)}"))
        return log_and_return(session, config, master_audit_logs, 404)

    parallel_jobs = max(1, P_PARALLEL_JOBS or 2)

    step_start_time = datetime.datetime.now()
    try:
        dataset_table_path = f"{FRAMEWORK_PATH}.DQ_DATASET"
        data_asset_df = session.sql(f"SELECT DATASET_ID, DATASET_NAME, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, DATASET_TYPE, CUSTOM_SQL, IS_INCREMENTAL, INCR_DATE_COLUMN_1, INCR_DATE_COLUMN_2, INCR_LOOKBACK_MINUTES, FULL_RUN_EVERY_DAYS FROM {dataset_table_path} WHERE DATASET_ID = {P_DATASET_ID}").collect()
        step_end_time = datetime.datetime.now()
        if not data_asset_df:
            master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "VALIDATE DATASET", f"Dataset ID {P_DATASET_ID} not found.", step_start_time, step_end_time, "FAILED", f"Dataset ID {P_DATASET_ID} not found."))
            return log_and_return(session, config, master_audit_logs, int(config["EXECUTION_ERROR"]))
        data_asset = data_asset_df[0].as_dict()
        db_name, schema_name, table_name, dataset_type, custom_sql = data_asset["DATABASE_NAME"], data_asset["SCHEMA_NAME"], data_asset["TABLE_NAME"], data_asset["DATASET_TYPE"], data_asset["CUSTOM_SQL"]
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "VALIDATE DATASET","Captured the dataset details", step_start_time, step_end_time, "COMPLETED", None))
    except Exception as e:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "VALIDATE DATASET", f"Error validating dataset: {str(e)}", step_start_time, datetime.datetime.now(), "FAILED", f"Error validating dataset: {str(e)}"))
        return log_and_return(session, config, master_audit_logs, int(config["EXECUTION_ERROR"]))
    
    # --- Parse selective rule list (Option B). NULL/empty => FULL run. ---
    selected_rule_ids = []
    run_scope = "FULL"
    if P_RULE_CONFIG_IDS:
        try:
            selected_rule_ids = [int(x.strip()) for x in str(P_RULE_CONFIG_IDS).split(",") if str(x).strip()]
        except Exception:
            selected_rule_ids = []
        if selected_rule_ids:
            run_scope = "SELECTIVE"

    step_start_time = datetime.datetime.now()
    try:
        rules_config_path = f"{FRAMEWORK_PATH}.DQ_RULE_CONFIG"
        exp_master_path = f"{FRAMEWORK_PATH}.DQ_EXPECTATION_MASTER"
        handler_map_path = f"{FRAMEWORK_PATH}.DQ_EXPECTATION_HANDLER_MAPPING"
        
        rule_id_filter = ""
        if selected_rule_ids:
            ids_csv = ", ".join(str(i) for i in selected_rule_ids)
            rule_id_filter = f" AND cc.RULE_CONFIG_ID IN ({ids_csv})"

        # Updated SQL to remove GE specific checks, assuming SQL engine is the default or filtering explicitly for SQL
        rules_sql = f"""
            SELECT cc.RULE_CONFIG_ID, cc.CHECK_TYPE, COALESCE(cc.COLUMN_NAME, '''') AS COLUMN_NAME, COALESCE(cc.EXPECTATION_ID, ''0'') AS EXPECTATION_ID, cc.EXPECTATION_NAME, cc.KWARGS, cc.DQ_ENGINE, cc.DIMENSION, COALESCE(cc.ERROR_FLAG, TRUE) AS ERROR_FLAG, ehm.SP_NAME, cc.INCR_SCOPE, em.CHECK_LEVEL, em.VALIDATION_NAME
            FROM {rules_config_path} cc 
            LEFT JOIN {exp_master_path} em ON cc.expectation_id = em.expectation_id 
            LEFT JOIN {handler_map_path} ehm ON UPPER(em.VALIDATION_NAME) = UPPER(ehm.EXPECTATION_TYPE) AND ehm.IS_ACTIVE = TRUE 
            WHERE cc.DATASET_ID = {data_asset[''DATASET_ID'']} AND SP_NAME IS NOT NULL AND cc.IS_ACTIVE = TRUE AND (cc.DQ_ENGINE IS NULL OR UPPER(cc.DQ_ENGINE) = ''SQL''){rule_id_filter}
        """
        rules_df = session.sql(rules_sql).to_pandas()
        step_end_time = datetime.datetime.now()
    except Exception as e:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RULES_FETCHING", f"Error fetching rules: {str(e)}", step_start_time, datetime.datetime.now(), "FAILED", f"Error fetching rules: {str(e)}"))
        return log_and_return(session, config, master_audit_logs, int(config["EXECUTION_ERROR"]))
    
    if rules_df.empty:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RULES_FETCHING", f"No SQL rules found for dataset_id {P_DATASET_ID}", step_start_time, step_end_time, "FAILED", f"No SQL rules found for dataset_id {P_DATASET_ID}"))
        return log_and_return(session, config, master_audit_logs, int(config["EXECUTION_ERROR"]))
    
    master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RULES_FETCHING", f"Captured {len(rules_df)} SQL rules for dataset_id {P_DATASET_ID}", step_start_time, step_end_time, "COMPLETED", None))

    success_count, failure_count, error_count, total_rules = 0, 0, 0, 0
    error_rule_ids = []

    # =========================================================================
    # SCHEMA DRIFT CHECK (V1.9.0)
    # Live columns vs DQ_DATASET_SCHEMA_BASELINE. BREAKING drift: WARN runs everything, SKIP_BROKEN (default)
    # skips the affected rules, BLOCK runs nothing. Skipped rules get a SKIP_REASON = SCHEMA_DRIFT result row.
    # =========================================================================
    drift, drift_status, drift_policy = {}, "NONE", "SKIP_BROKEN"
    drift_skip_ids, drift_blocked, drift_skipped = set(), False, []
    step_start_time = datetime.datetime.now()
    try:
        drift = session.call(f"{FRAMEWORK_PATH}.SP_CHECK_SCHEMA_DRIFT", int(P_DATASET_ID), True, "RUN", int(run_id))
        drift = json.loads(drift) if isinstance(drift, str) else (drift or {})
        drift_status = {"NO_DRIFT": "NONE"}.get(drift.get("status"), drift.get("status") or "CHECK_FAILED")
        drift_policy = str(drift.get("policy") or "SKIP_BROKEN").upper()
        if drift_status == "BREAKING":
            if drift_policy == "BLOCK":
                drift_blocked = True
                drift_skip_ids = set(int(x) for x in rules_df["RULE_CONFIG_ID"])
            elif drift_policy != "WARN":
                drift_skip_ids = set(int(x) for x in (drift.get("broken_rule_ids") or []))
        _chg = ", ".join((str(c.get("change_type")) + " " + str(c.get("column_name") or "")).strip() for c in (drift.get("changes") or [])[:20])
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "SCHEMA_DRIFT_CHECK",
                                  f"Drift {drift_status} (policy {drift_policy})" + (f": {_chg}" if _chg else "")
                                  + (f"; {drift.get(''error'')}" if drift.get("error") else "")
                                  + ("; INFO changes auto-accepted as the new baseline" if drift.get("auto_accepted") else "")
                                  + (f"; skipping rules {sorted(drift_skip_ids)}" if drift_skip_ids else ""),
                                  step_start_time, datetime.datetime.now(),
                                  "WARNING" if drift_status in ("BREAKING", "CHECK_FAILED") else "COMPLETED", None))
    except Exception as e:
        # V1.9.1: the check procedure itself failed. Logged as an OPEN CHECK_FAILED change so it is alerted once.
        drift_status = "CHECK_FAILED"
        drift = {"error": str(e)[:300]}
        try:
            drift_policy = str(session.sql(f"SELECT COALESCE(DRIFT_POLICY, ''SKIP_BROKEN'') AS P FROM {FRAMEWORK_PATH}.DQ_DATASET WHERE DATASET_ID = ?",
                                           params=[int(P_DATASET_ID)]).collect()[0]["P"]).upper()
        except Exception:
            pass
        try:
            session.sql(f"""
                MERGE INTO {FRAMEWORK_PATH}.DQ_SCHEMA_DRIFT_LOG t
                USING (SELECT ?::NUMBER AS DATASET_ID, ?::NUMBER AS RUN_ID) s
                ON t.DATASET_ID = s.DATASET_ID AND t.STATUS = ''OPEN'' AND t.CHANGE_TYPE = ''CHECK_FAILED''
                WHEN MATCHED THEN UPDATE SET LAST_SEEN_AT = CURRENT_TIMESTAMP(), SEEN_COUNT = t.SEEN_COUNT + 1, LAST_RUN_ID = s.RUN_ID
                WHEN NOT MATCHED THEN INSERT (DATASET_ID, CHANGE_TYPE, SEVERITY, FIRST_RUN_ID, LAST_RUN_ID, CHECK_SOURCE)
                    VALUES (s.DATASET_ID, ''CHECK_FAILED'', ''BREAKING'', s.RUN_ID, s.RUN_ID, ''RUN'')
            """, params=[int(P_DATASET_ID), int(run_id)]).collect()
        except Exception:
            pass
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "SCHEMA_DRIFT_CHECK", f"Drift check failed (policy {drift_policy}): {str(e)[:300]}", step_start_time, datetime.datetime.now(), "WARNING", str(e)[:500]))
    # V1.9.1: a failed check is not proof that the schema is fine. Only WARN runs the rules anyway.
    if drift_status == "CHECK_FAILED" and drift_policy != "WARN":
        drift_blocked = True
        drift_skip_ids = set(int(x) for x in rules_df["RULE_CONFIG_ID"])
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "SCHEMA_DRIFT_CHECK", f"Schema check failed: run blocked (policy {drift_policy}; set WARN to run rules when the check fails)", step_start_time, datetime.datetime.now(), "WARNING", None))
    drift_summary = {"status": drift_status, "policy": drift_policy, "blocked": drift_blocked,
                     "skipped_rule_ids": sorted(drift_skip_ids), "check_error": drift.get("error"),
                     "changes": [{k: c.get(k) for k in ("change_type", "column_name", "new_column_name", "old_type",
                                                         "new_type", "severity", "affected_rule_ids", "affects")}
                                 for c in (drift.get("changes") or [])]}

    # =========================================================================
    # INCREMENTAL WINDOW (V1.8.0)
    # The window is fixed once per run: (watermark - look-back, MAX(date column) at run start].
    # Rules with an incremental scope get it in their payload; FN_DQ_WINDOW_SOURCE wraps their FROM clause.
    # =========================================================================
    def _txt(v):
        return v.strip() if isinstance(v, str) else ""

    def _fmt_ts(v):
        return v.strftime("%Y-%m-%d %H:%M:%S.%f") if v is not None else None

    mode_req = _txt(P_MODE).upper() or "AUTO"
    if mode_req not in ("AUTO", "FULL", "INCREMENTAL"):
        mode_req = "AUTO"
    incr_col = _txt(data_asset.get("INCR_DATE_COLUMN_1")) or _txt(data_asset.get("INCR_DATE_COLUMN_2")) or None
    dataset_incremental = bool(data_asset.get("IS_INCREMENTAL")) and incr_col is not None
    run_mode, window_start, window_end, rows_in_window = "FULL", None, None, None
    update_watermark = False
    incr_payload = {}

    if dataset_incremental:
        step_start_time = datetime.datetime.now()
        try:
            if str(dataset_type).upper() == "QUERY":
                window_src = f"({custom_sql}) AS dq_src"
            else:
                window_src = f"{q_ident(db_name)}.{q_ident(schema_name)}.{q_ident(table_name)}"
            # Window end = latest value, capped at now: a future-dated row (e.g. a 9999-12-31 sentinel) would
            # otherwise become the watermark and hide every later row. Future rows are checked by FULL runs.
            _mx = session.sql(
                f"SELECT MAX(IFF(c <= CURRENT_TIMESTAMP()::TIMESTAMP_NTZ, c, NULL)) AS M, "
                f"COUNT_IF(c > CURRENT_TIMESTAMP()::TIMESTAMP_NTZ) AS FUTURE_ROWS "
                f"FROM (SELECT {q_ident(incr_col)}::TIMESTAMP_NTZ AS c FROM {window_src})").collect()[0]
            max_value = _mx["M"]
            if int(_mx["FUTURE_ROWS"] or 0) > 0:
                master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "INCREMENTAL_WINDOW", f"{int(_mx[''FUTURE_ROWS''])} row(s) have {incr_col} in the future; window end capped at the current time (FULL runs still check them)", step_start_time, datetime.datetime.now(), "WARNING", None))
            wm_rows = session.sql(
                f"SELECT INCR_COLUMN, WATERMARK_VALUE, "
                f"DATEDIFF(''minute'', LAST_FULL_RUN_AT, CURRENT_TIMESTAMP()::TIMESTAMP_NTZ) AS MINS_SINCE_FULL "
                f"FROM {FRAMEWORK_PATH}.DQ_DATASET_WATERMARK WHERE DATASET_ID = ?", params=[int(P_DATASET_ID)]).collect()
            wm = wm_rows[0].as_dict() if wm_rows else {}
            # A watermark taken on a different date column is not valid for this one
            watermark = wm.get("WATERMARK_VALUE") if _txt(wm.get("INCR_COLUMN")).upper() == incr_col.upper() else None
            lookback = int(data_asset.get("INCR_LOOKBACK_MINUTES") or 0)
            full_every = int(data_asset.get("FULL_RUN_EVERY_DAYS") or 0)
            full_due = full_every > 0 and (wm.get("MINS_SINCE_FULL") is None or int(wm["MINS_SINCE_FULL"]) >= full_every * 1440)

            if selected_rule_ids:
                # Selective / retry runs re-check the window of the last full-scope run and never move the watermark
                last = session.sql(
                    f"SELECT DATASET_RUN_ID, RUN_MODE, WINDOW_START, WINDOW_END FROM {FRAMEWORK_PATH}.DQ_DATASET_RUN_LOG "
                    f"WHERE DATASET_ID = ? AND COALESCE(RUN_SCOPE, ''FULL'') = ''FULL'' ORDER BY DATASET_RUN_ID DESC LIMIT 1",
                    params=[int(P_DATASET_ID)]).collect()
                if mode_req != "FULL" and last and last[0]["RUN_MODE"] == "INCREMENTAL" and last[0]["WINDOW_END"] is not None:
                    run_mode, window_start, window_end = "INCREMENTAL", last[0]["WINDOW_START"], last[0]["WINDOW_END"]
                    incr_msg = f"Selective run re-checks the window of run {last[0][''DATASET_RUN_ID'']}"
                else:
                    incr_msg = "Selective run: full scope (last run was not incremental, or FULL requested)"
            else:
                window_end = max_value
                update_watermark = max_value is not None
                if mode_req == "FULL":
                    incr_msg = "Full run requested"
                elif max_value is None:
                    incr_msg = f"No values in {incr_col}: full run"
                elif watermark is None:
                    incr_msg = "No watermark yet: first run checks the whole table and sets it"
                elif mode_req == "AUTO" and full_due:
                    incr_msg = f"Periodic full run (every {full_every} day(s)) is due"
                else:
                    run_mode = "INCREMENTAL"
                    window_start = watermark - datetime.timedelta(minutes=lookback)
                    incr_msg = f"Incremental from watermark {_fmt_ts(watermark)} with {lookback} min look-back"

            if run_mode == "INCREMENTAL":
                incr_payload = {"INCR_ACTIVE": True, "INCR_COL": incr_col,
                                "WINDOW_START": _fmt_ts(window_start), "WINDOW_END": _fmt_ts(window_end)}
                windowed = session.sql(f"SELECT {FRAMEWORK_PATH}.FN_DQ_WINDOW_SOURCE(?, PARSE_JSON(?)) AS S",
                                       params=[window_src, json.dumps(incr_payload)]).collect()[0]["S"]
                rows_in_window = int(session.sql(f"SELECT COUNT(*) AS C FROM {windowed}").collect()[0]["C"])
                incr_msg += f"; window ({_fmt_ts(window_start)}, {_fmt_ts(window_end)}] on {incr_col} has {rows_in_window} row(s)"
            master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "INCREMENTAL_WINDOW", f"Run mode {run_mode}: {incr_msg}", step_start_time, datetime.datetime.now(), "COMPLETED", None))
        except Exception as e:
            run_mode, window_start, window_end, rows_in_window, incr_payload = "FULL", None, None, None, {}
            update_watermark = False
            master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "INCREMENTAL_WINDOW", f"Window calculation failed, falling back to full run: {str(e)[:300]}", step_start_time, datetime.datetime.now(), "WARNING", str(e)[:500]))

    # Rule scope inside an incremental run. Schema checks and whole-table comparisons always use the full table;
    # uniqueness defaults to the full table because a new row can duplicate an older one.
    ALWAYS_FULL = {"expect_table_row_count_to_equal_other_table", "expect_table_row_count_to_equal_source_file",
                   "unexpected_rows_expectation"}
    # V1.9.2: uniqueness defaults to NEW_VS_ALL - keys of the window rows are counted across the whole table, so a new
    # row duplicating an old one is caught without re-reporting old-only duplicates (full runs still report those).
    UNIQUENESS = {"expect_column_values_to_be_unique", "expect_compound_columns_to_be_unique"}

    def _rule_scope(rule):
        """FULL | INCREMENTAL | NEW_VS_ALL (uniqueness only; counts and tagging are those of an incremental rule)."""
        if run_mode != "INCREMENTAL":
            return "FULL"
        vname = _txt(rule["VALIDATION_NAME"]).lower()
        level = _txt(rule["CHECK_LEVEL"]).upper() or "ROW"
        scope = _txt(rule["INCR_SCOPE"]).upper() or "DEFAULT"
        if vname in ALWAYS_FULL or level == "SCHEMA":
            return "FULL"
        if scope == "NEW_VS_ALL":
            return "NEW_VS_ALL" if vname in UNIQUENESS else "INCREMENTAL"
        if scope in ("INCREMENTAL", "FULL"):
            return scope
        if vname in UNIQUENESS:
            return "NEW_VS_ALL"
        return "INCREMENTAL" if level == "ROW" else "FULL"

    rule_configs = []
    skipped_rules = []
    
    sql_rules_to_run = rules_df
    
    if not sql_rules_to_run.empty:
        step_start_time = datetime.datetime.now()
        for _, rule in sql_rules_to_run.iterrows():
            kwargs_str, kwargs_obj = rule["KWARGS"], {}
            if kwargs_str:
                try: kwargs_obj = json.loads(kwargs_str)
                except JSONDecodeError as e:
                    master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "KWARGS_PARSING", f"JSON parsing failed for rule {rule[''RULE_CONFIG_ID'']}: {str(e)}", datetime.datetime.now(), datetime.datetime.now(), "FAILED", f"JSON parsing failed for rule {rule[''RULE_CONFIG_ID'']}: {str(e)}"))
                    error_count += 1
                    continue
            rule_scope = _rule_scope(rule)
            rule_entry = {
                "DATASET_RUN_ID": run_id, "DATASET_ID": data_asset["DATASET_ID"], "RULE_CONFIG_ID": int(rule["RULE_CONFIG_ID"]), "EXPECTATION_ID": rule["EXPECTATION_ID"], "DATABASE_NAME": db_name, "SCHEMA_NAME": schema_name, "TABLE_NAME": table_name, "COLUMN_NAME": rule["COLUMN_NAME"], "EXPECTATION_NAME": rule["EXPECTATION_NAME"], "RUN_NAME": f"DQ_RUN_{run_id}", "DATASET_NAME": data_asset["DATASET_NAME"], "KWARGS": kwargs_obj, "SP_NAME": rule["SP_NAME"], "DATASET_TYPE": dataset_type, "CUSTOM_SQL": custom_sql, "DIMENSION":rule["DIMENSION"], "ERROR_FLAG": bool(rule["ERROR_FLAG"]), "RUN_MODE": "INCREMENTAL" if rule_scope == "NEW_VS_ALL" else rule_scope,
                "UNIQ_SCOPE": rule_scope, "VALIDATION_NAME": rule["VALIDATION_NAME"]
            }
            if int(rule["RULE_CONFIG_ID"]) in drift_skip_ids:
                drift_skipped.append(rule_entry)
                continue
            if rule_scope in ("INCREMENTAL", "NEW_VS_ALL"):
                if rows_in_window == 0:
                    # Nothing new to check: recorded as a NO_NEW_ROWS result instead of calling the handler
                    skipped_rules.append(rule_entry)
                    continue
                rule_entry.update(incr_payload)
            rule_configs.append(rule_entry)

        if rule_configs:
            if P_PARALLEL_JOBS is None or P_PARALLEL_JOBS <= 0:
                parallel_jobs = min(len(rule_configs), 10)
            else:
                parallel_jobs = P_PARALLEL_JOBS
                
            parallel_jobs = min(parallel_jobs, 30)
            
            engine_rules = [rc for rc in rule_configs if str(rc.get("SP_NAME") or "").upper() == ROW_ENGINE]
            handler_rules = [rc for rc in rule_configs if str(rc.get("SP_NAME") or "").upper() != ROW_ENGINE]
            try:
                # Attempt async execution for true server-side parallelism.
                # Each CALL runs in its own server-side execution context.
                # Falls back to sequential if collect_nowait is unavailable.
                results_from_parallel_execution = execute_rules_async(session, handler_rules, config, parallel_jobs)
            except (AttributeError, TypeError):
                # Fallback: collect_nowait not available in this Snowpark version.
                # Run sequentially — still safe and correct.
                results_from_parallel_execution = []
                for rc in handler_rules:
                    results_from_parallel_execution.append(parallel_worker(session, rc, config))
            except Exception as e:
                master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "PARALLEL_EXECUTION", f"Async execution failed, falling back to sequential: {str(e)}", step_start_time, datetime.datetime.now(), "WARNING", str(e)))
                # Fallback to sequential on any unexpected error
                results_from_parallel_execution = []
                for rc in handler_rules:
                    results_from_parallel_execution.append(parallel_worker(session, rc, config))
            if engine_rules:
                try:
                    results_from_parallel_execution += run_row_engine(engine_rules)
                except Exception as e:
                    master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "ROW_ENGINE", f"Row engine failed: {str(e)[:300]}", step_start_time, datetime.datetime.now(), "FAILED", str(e)[:500]))
                    for rc in engine_rules:
                        results_from_parallel_execution.append({"status": "ERROR", "code": config.get("EXECUTION_ERROR", 400),
                            "audit_log": {"rule_config_id": rc.get("RULE_CONFIG_ID"), "status": "ERROR", "error_message": str(e)[:500]}})

            failed_rule_ids = []
            
            try:
                for result in results_from_parallel_execution:
                    total_rules += 1
                    if result["status"] == "SUCCESS":
                        success_count += 1
                    elif result["status"] == "FAILURE":
                        failure_count += 1
                        if "audit_log" in result and "rule_config_id" in result["audit_log"]:
                            failed_rule_ids.append(result["audit_log"]["rule_config_id"])
                    else: 
                        error_count += 1
                        if "audit_log" in result and "rule_config_id" in result["audit_log"]:
                            error_rule_ids.append(result["audit_log"]["rule_config_id"])
            except Exception as e:
                master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RESULT_AGGREGATION", f"Error aggregating results: {str(e)}", step_start_time, datetime.datetime.now(), "FAILED", f"Error aggregating results: {str(e)}"))
                error_count += 1
        
        step_end_time = datetime.datetime.now()
        
        if drift_blocked:
            log_message = (f"Run blocked: schema check failed (policy {drift_policy}): {len(drift_skipped)} rule(s) not run."
                           if drift_status == "CHECK_FAILED" else
                           f"Run blocked by schema drift (policy BLOCK): {len(drift_skipped)} rule(s) not run.")
            log_status = "SCHEMA_DRIFT"
            error_message = None
        elif not rule_configs and error_count == 0:
            log_message = f"No new rows in the window; {len(skipped_rules)} incremental rule(s) recorded as NO_NEW_ROWS."
            log_status = "SKIPPED"
            error_message = None
        elif error_count > 0:
            error_ids_str = ", ".join(map(str, error_rule_ids))
            log_message = f"Rule have Execution error, Please check step of invidulal Rules"
            log_status = "ERROR"
            error_message = f"Execution completed with Execution errors for dataset_id {P_DATASET_ID}. {error_count} rule(s) failed with an error. Errored Rules: {error_ids_str}."
        elif failure_count > 0 and success_count > 0:
            failed_ids_str = ", ".join(map(str, failed_rule_ids))
            log_message = f"Execution completed with partial success for dataset_id {P_DATASET_ID}. {success_count} rule(s) succeeded and {failure_count} rule(s) failed. Failed Rules: {failed_ids_str}."
            log_status = "PARTIAL_SUCCESS"
            error_message = None
        elif success_count > 0 and failure_count == 0 and error_count == 0:
            log_message = f"All {success_count} rules for dataset_id {P_DATASET_ID} executed successfully."
            log_status = "SUCCESS"
            error_message = None
        else: 
            failed_ids_str = ", ".join(map(str, failed_rule_ids))
            log_message = f"All {failure_count} rules for dataset_id {P_DATASET_ID} failed. Failed Rules: {failed_ids_str}."
            log_status = "FAILED"
            error_message = None
        
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "SQL_EXECUTION", log_message, step_start_time, step_end_time, log_status, error_message))

    # =========================================================================
    # TAG RESULTS WITH THEIR SCOPE (V1.8.0)
    # Handlers write the counts; the orchestrator records which scope those counts cover.
    # =========================================================================
    step_start_time = datetime.datetime.now()
    try:
        results_path = f"{FRAMEWORK_PATH}.DQ_RULE_RESULTS"
        incr_ids = [int(rc["RULE_CONFIG_ID"]) for rc in rule_configs if rc.get("RUN_MODE") == "INCREMENTAL"]
        full_ids = [int(rc["RULE_CONFIG_ID"]) for rc in rule_configs if rc.get("RUN_MODE") != "INCREMENTAL"]
        if full_ids:
            session.sql(f"UPDATE {results_path} SET RUN_MODE = ''FULL'' WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID IN ({'', ''.join(map(str, full_ids))})",
                        params=[int(run_id)]).collect()
        if incr_ids:
            session.sql(f"UPDATE {results_path} SET RUN_MODE = ''INCREMENTAL'', WINDOW_START = TRY_TO_TIMESTAMP_NTZ(?), WINDOW_END = TRY_TO_TIMESTAMP_NTZ(?), NO_NEW_ROWS = FALSE "
                        f"WHERE DATASET_RUN_ID = ? AND RULE_CONFIG_ID IN ({'', ''.join(map(str, incr_ids))})",
                        params=[_fmt_ts(window_start), _fmt_ts(window_end), int(run_id)]).collect()
        for rc in skipped_rules:
            session.sql(
                f"INSERT INTO {results_path} (DATASET_RUN_ID, DATASET_ID, RULE_CONFIG_ID, EXPECTATION_ID, RUN_NAME, RUN_TIMESTAMP, "
                f"DATASET_NAME, EXPECTATION_NAME, IS_SUCCESS, DIMENSION, ELEMENT_COUNT, MISSING_COUNT, UNEXPECTED_COUNT, "
                f"UNEXPECTED_PERCENT, DETAILS, RUN_MODE, WINDOW_START, WINDOW_END, NO_NEW_ROWS) "
                f"SELECT ?, ?, ?, TRY_TO_NUMBER(?), ?, CURRENT_TIMESTAMP(), ?, ?, TRUE, ?, 0, 0, 0, 0, PARSE_JSON(?), "
                f"''INCREMENTAL'', TRY_TO_TIMESTAMP_NTZ(?), TRY_TO_TIMESTAMP_NTZ(?), TRUE",
                params=[int(run_id), int(rc["DATASET_ID"]), int(rc["RULE_CONFIG_ID"]), str(rc["EXPECTATION_ID"]), rc["RUN_NAME"],
                        rc["DATASET_NAME"], rc["EXPECTATION_NAME"], rc["DIMENSION"],
                        json.dumps({"no_new_rows": True, "incr_col": incr_col}),
                        _fmt_ts(window_start), _fmt_ts(window_end)]).collect()
        for rc in drift_skipped:
            _rid = int(rc["RULE_CONFIG_ID"])
            _why = [c for c in drift_summary["changes"] if _rid in (c.get("affected_rule_ids") or []) or c.get("affects")]
            session.sql(
                f"INSERT INTO {results_path} (DATASET_RUN_ID, DATASET_ID, RULE_CONFIG_ID, EXPECTATION_ID, RUN_NAME, RUN_TIMESTAMP, "
                f"DATASET_NAME, EXPECTATION_NAME, IS_SUCCESS, DIMENSION, DETAILS, RUN_MODE, SKIP_REASON) "
                f"SELECT ?, ?, ?, TRY_TO_NUMBER(?), ?, CURRENT_TIMESTAMP(), ?, ?, NULL, ?, PARSE_JSON(?), ?, ''SCHEMA_DRIFT''",
                params=[int(run_id), int(rc["DATASET_ID"]), _rid, str(rc["EXPECTATION_ID"]), rc["RUN_NAME"],
                        rc["DATASET_NAME"], rc["EXPECTATION_NAME"], rc["DIMENSION"],
                        json.dumps({"schema_drift": _why, "policy": drift_policy, "check_error": drift_summary.get("check_error")}), rc.get("RUN_MODE")]).collect()
        if incr_ids or full_ids or skipped_rules or drift_skipped:
            master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RESULT_SCOPE_TAGGING", f"Tagged {len(incr_ids)} incremental, {len(full_ids)} full, {len(skipped_rules)} no-new-rows and {len(drift_skipped)} schema-drift result(s)", step_start_time, datetime.datetime.now(), "COMPLETED", None))
    except Exception as e:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RESULT_SCOPE_TAGGING", f"Tagging results with run scope failed: {str(e)[:300]}", step_start_time, datetime.datetime.now(), "WARNING", str(e)[:500]))

    # =========================================================================
    # DATASET-LEVEL CONSOLIDATED FILE GENERATION 
    # =========================================================================
    file_generation_error = False
    final_file_name = ''NULL''
    source_sql_text = None
    failure_view_name = None

    # Only build the failure pivot view when a row-level failure table actually exists.
    # Aggregate / reconciliation checks (e.g. row-count recon) write to DQ_RECON_RESULTS, not <DATASET>_DQ_FAILURE.
    fail_tbl_exists = False
    clean_dataset_name = re.sub(r''[^a-zA-Z0-9]'', ''_'', data_asset["DATASET_NAME"])
    if failure_count > 0:
        try:
            fail_tbl_exists = session.sql(
                f"SELECT COUNT(*) AS C FROM {q_ident(config[''DQ_DB_NAME''])}.INFORMATION_SCHEMA.TABLES "
                f"WHERE TABLE_SCHEMA = ''DQ_ERRORS'' AND TABLE_NAME = ''{clean_dataset_name.upper()}_DQ_FAILURE''"
            ).collect()[0]["C"] > 0
        except Exception:
            fail_tbl_exists = False

    if failure_count > 0 and fail_tbl_exists:
        step_start_time = datetime.datetime.now()
        try:
            # 1. Prepare Table Names and Paths
            clean_dataset_name = re.sub(r''[^a-zA-Z0-9]'', ''_'', data_asset["DATASET_NAME"])
            failure_table_name = f"{q_ident(config[''DQ_DB_NAME''])}.{q_ident(''DQ_ERRORS'')}.{q_ident(clean_dataset_name + ''_DQ_FAILURE'')}"

            # Fetch Metadata for dynamic headers
            rules_config_table = f"{FRAMEWORK_PATH}.DQ_RULE_CONFIG"
            exp_master_table = f"{FRAMEWORK_PATH}.DQ_EXPECTATION_MASTER"

            all_rules_metadata = session.sql(f"""
                SELECT DISTINCT
                    cc.RULE_CONFIG_ID,
                    cc.EXPECTATION_ID,
                    cc.KWARGS,
                    COALESCE(UPPER(REPLACE(cc.COLUMN_NAME, '' '', ''_'')), ''TABLE'') as COL_NAME,
                    COALESCE(em.CHECK_TYPE, ''UNCATEGORIZED'') as CATEGORY,
                    COALESCE(em.DIMENSION, ''UNCATEGORIZED'') as DIMENSION,
                    COALESCE(em.CHECK_LEVEL, ''ROW'') as CHECK_LEVEL
                FROM {FRAMEWORK_PATH}.DQ_RULE_RESULTS r
                JOIN {rules_config_table} cc ON r.RULE_CONFIG_ID = cc.RULE_CONFIG_ID
                JOIN {exp_master_table} em ON cc.EXPECTATION_ID = em.EXPECTATION_ID
                WHERE r.DATASET_ID = {P_DATASET_ID}
                  AND r.DATASET_RUN_ID IN (
                    SELECT DATASET_RUN_ID FROM (
                      SELECT DATASET_RUN_ID FROM {FRAMEWORK_PATH}.DQ_DATASET_RUN_LOG
                      WHERE DATASET_ID = {P_DATASET_ID}
                      AND COALESCE(RUN_SCOPE, ''FULL'') = ''FULL''
                      ORDER BY DATASET_RUN_ID DESC LIMIT 10
                    )
                    UNION
                    SELECT {run_id}
                  )
            """).collect()

            if not all_rules_metadata:
                master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "VIEW_CREATION", "No rule metadata found for view generation. Skipping.", step_start_time, datetime.datetime.now(), "SKIPPED", None))
            else:
                view_dynamic_cols = []
                for r in all_rules_metadata:
                    category = r[''CATEGORY'']
                    rule_id = r[''RULE_CONFIG_ID'']
                    col_name = r[''COL_NAME'']
                    dimension = r[''DIMENSION'']
                    kwargs_json = r[''KWARGS'']
                    exp_id = r[''EXPECTATION_ID'']
                    if kwargs_json:
                        try:
                            args = json.loads(kwargs_json)
                            if exp_id == 10:
                                rmin = args.get(''min_value'', ''MIN'')
                                rmax = args.get(''max_value'', ''MAX'')
                                category = f"RANGE_CHECK({rmin}_{rmax})"
                            elif exp_id == 7:
                                dtype = args.get(''datatype'', ''UNKNOWN'')
                                category = f"DATATYPE_CHECK({dtype})"
                            elif exp_id == 18:
                                lmin = args.get(''min_value'', ''MIN'')
                                lmax = args.get(''max_value'', ''MAX'')
                                category = f"{category}({lmin}_{lmax})"
                        except Exception:
                            category = f"{category}_PARSE_ERROR"
                    header = f''"{col_name}_{dimension}_{category}_{rule_id}"''
                    check_level = r[''CHECK_LEVEL'']
                    if check_level != ''ROW'':
                        fail_label = f"FAIL - {check_level} CHECK"
                        view_col_sql = f"CASE WHEN MAX(IFF(rr.RULE_CONFIG_ID = {rule_id}, rr.IS_SUCCESS, NULL)) IS NULL THEN ''NOT CONFIGURED'' WHEN MAX(IFF(rr.RULE_CONFIG_ID = {rule_id}, rr.IS_SUCCESS, NULL)) = FALSE THEN ''{fail_label}'' ELSE ''PASS'' END AS {header}"
                    else:
                        view_col_sql = f"CASE WHEN COUNT(IFF(f.RULE_CONFIG_ID = {rule_id}, 1, NULL)) = 0 AND MAX(IFF(rr.RULE_CONFIG_ID = {rule_id}, rr.IS_SUCCESS, NULL)) IS NULL THEN ''NOT CONFIGURED'' WHEN COUNT(IFF(f.RULE_CONFIG_ID = {rule_id}, 1, NULL)) = 0 AND MAX(IFF(rr.RULE_CONFIG_ID = {rule_id}, rr.IS_SUCCESS, NULL)) IS NOT NULL THEN ''PASS'' WHEN MAX(IFF(f.RULE_CONFIG_ID = {rule_id}, 1, 0)) = 1 THEN ''FAIL'' ELSE ''PASS'' END AS {header}"
                    view_dynamic_cols.append(view_col_sql)
                view_pivot_sql_fragment = ", ".join(view_dynamic_cols)

                rule_ids = [r[''RULE_CONFIG_ID''] for r in all_rules_metadata]
                rule_ids_csv = ", ".join(map(str, rule_ids))

                view_name = f"{q_ident(config[''DQ_DB_NAME''])}.{q_ident(''DQ_ERRORS'')}.{q_ident(''VW_'' + clean_dataset_name + ''_DQ_FAILURE'')}"
                view_select_sql = f"""SELECT 
                            f.DATASET_RUN_ID,
                            {P_DATASET_ID} AS DATASET_ID,
                            ''{data_asset[''DATASET_NAME'']}'' AS DATASET_NAME,
                            {view_pivot_sql_fragment},
                            f.* EXCLUDE (RULE_CONFIG_ID, DATASET_RUN_ID, DATASET_ID, DQ_LOAD_TIMESTAMP)
                        FROM {failure_table_name} f
                        LEFT JOIN {FRAMEWORK_PATH}.DQ_RULE_RESULTS rr
                            ON f.DATASET_RUN_ID = rr.DATASET_RUN_ID
                            AND rr.RULE_CONFIG_ID IN ({rule_ids_csv})
                        GROUP BY ALL"""
                create_view_sql = f"""
                    CREATE OR REPLACE VIEW {view_name} AS
                    {view_select_sql}
                """
                session.sql(create_view_sql).collect()
                failure_view_name = view_name.replace(''"'', '''')
                master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "VIEW_CREATION", f"Created pivot view {view_name}", step_start_time, datetime.datetime.now(), "COMPLETED", None))

        except Exception as e:
            file_generation_error = True
            master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "FILE_GENERATION_AND_VIEW", f"File generation/view creation failed: {str(e)}", step_start_time, datetime.datetime.now(), "FAILED", str(e)))
    
    end_time = datetime.datetime.now()
    run_time_seconds = (end_time - master_start_time).total_seconds()
    
    # Determine Final Status (Prioritize Execution Error if File Gen Fails)
    if error_count > 0 or file_generation_error:
        final_status = "ERROR"
    elif drift_skipped:
        final_status = "SCHEMA_DRIFT"
    elif failure_count > 0:
        final_status = "FAILURE"
    else:
        final_status = "SUCCESS"
        
    success_percent = (success_count * 100.0) / total_rules if total_rules > 0 else (100 if skipped_rules and not drift_skipped else 0)
    
    try:
        log_and_return(session, config, master_audit_logs, 0)
    except Exception as log_err:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "AUDIT_LOG_FLUSH", f"Failed to flush audit logs: {str(log_err)[:300]}", datetime.datetime.now(), datetime.datetime.now(), "FAILED", str(log_err)[:500]))
    
    try:
        run_log_table_path = f"{config[''DQ_DB_NAME'']}.{config[''DQ_SCHEMA_NAME'']}.DQ_DATASET_RUN_LOG"
        
        final_insert_sql = f"""
            INSERT INTO {run_log_table_path} 
            (DATASET_RUN_ID, DATASET_ID, RUN_TIME, EVALUATED_EXPECTATIONS, SUCCESSFULL_EXPECTATIONS, UNSUCCESSFULL_EXPECTATIONS, ERROR_EXPECTATIONS, RUN_STATUS, CREATED_BY, SUCCESS_PERCENT, CREATED_TIMESTAMP, FAILURE_FILE, SOURCE_SQL, FAILURE_VIEW, RUN_SCOPE, RUN_MODE, WINDOW_START, WINDOW_END, ROWS_IN_WINDOW, RULES_SKIPPED, MAX_VALIDATED_TIMESTAMP) 
            VALUES ({run_id}, {P_DATASET_ID}, {run_time_seconds}, {total_rules}, {success_count}, {failure_count}, {error_count}, ''{final_status}'', ''{session.get_current_user()}'', {success_percent}, ''{master_start_time}'',{final_file_name},{format_for_sql(source_sql_text, is_string=True)},{format_for_sql(failure_view_name, is_string=True)},''{run_scope}'',
                    {format_for_sql(run_mode, is_string=True)}, {format_for_sql(window_start)}, {format_for_sql(window_end)}, {format_for_sql(rows_in_window)}, {len(skipped_rules)}, {format_for_sql(window_end if dataset_incremental else None)})
        """
        session.sql(final_insert_sql).collect()
        # PARSE_JSON is not allowed in a VALUES list, so the drift summary is set separately
        session.sql(f"UPDATE {run_log_table_path} SET DRIFT_STATUS = ?, DRIFT_SUMMARY = PARSE_JSON(?) WHERE DATASET_RUN_ID = ?",
                    params=[drift_status, json.dumps(drift_summary), int(run_id)]).collect()
    except Exception as e:
        master_audit_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "RUN_LOG_INSERT", f"Failed to insert run log: {str(e)}", datetime.datetime.now(), datetime.datetime.now(), "FAILED", f"Failed to insert run log: {str(e)}"))
        try:
            log_and_return(session, config, master_audit_logs, 0)
        except Exception as retry_err:
            session.sql(f"INSERT INTO {FRAMEWORK_PATH}.DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, STEP_NAME, SUB_STEP, STEP_DESCRIPTION, STEP_START_TIMESTAMP, STEP_END_TIMESTAMP, STEP_STATUS, ERROR_MESSAGE) VALUES ({run_id}, ''EXECUTE_DQ_RULES_MASTER'', ''FINAL_LOG_RETRY'', ''Audit log flush failed on retry'', CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP(), ''FAILED'', ''{str(retry_err)[:200]}'')").collect()

    # =========================================================================
    # WATERMARK (V1.8.0): advance only when the run completed without execution errors.
    # Rule failures still advance it - their rows are already in DQ_ERRORS; a FULL run re-checks everything.
    # =========================================================================
    if update_watermark:
        wm_logs = []
        step_start_time = datetime.datetime.now()
        if final_status in ("ERROR", "SCHEMA_DRIFT"):
            wm_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "WATERMARK_UPDATE", f"Run ended in {final_status}: watermark not moved", step_start_time, datetime.datetime.now(), "SKIPPED", None))
        else:
            try:
                session.sql(f"""
                    MERGE INTO {FRAMEWORK_PATH}.DQ_DATASET_WATERMARK t
                    USING (SELECT ?::NUMBER AS DATASET_ID, ?::VARCHAR AS INCR_COLUMN, TRY_TO_TIMESTAMP_NTZ(?) AS WM,
                                  ?::NUMBER AS RUN_ID, ?::VARCHAR AS MODE) s
                    ON t.DATASET_ID = s.DATASET_ID
                    WHEN MATCHED THEN UPDATE SET
                        WATERMARK_VALUE  = IFF(s.MODE = ''INCREMENTAL'' AND UPPER(t.INCR_COLUMN) = UPPER(s.INCR_COLUMN),
                                               GREATEST(COALESCE(t.WATERMARK_VALUE, s.WM), s.WM), s.WM),
                        INCR_COLUMN      = s.INCR_COLUMN,
                        LAST_RUN_ID      = s.RUN_ID,
                        LAST_RUN_MODE    = s.MODE,
                        LAST_FULL_RUN_AT = IFF(s.MODE = ''FULL'', CURRENT_TIMESTAMP()::TIMESTAMP_NTZ, t.LAST_FULL_RUN_AT),
                        UPDATED_BY       = CURRENT_USER(),
                        UPDATED_AT       = CURRENT_TIMESTAMP()
                    WHEN NOT MATCHED THEN INSERT (DATASET_ID, INCR_COLUMN, WATERMARK_VALUE, LAST_RUN_ID, LAST_RUN_MODE, LAST_FULL_RUN_AT)
                        VALUES (s.DATASET_ID, s.INCR_COLUMN, s.WM, s.RUN_ID, s.MODE,
                                IFF(s.MODE = ''FULL'', CURRENT_TIMESTAMP()::TIMESTAMP_NTZ, NULL))
                """, params=[int(P_DATASET_ID), incr_col, _fmt_ts(window_end), int(run_id), run_mode]).collect()
                wm_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "WATERMARK_UPDATE", f"Watermark on {incr_col} set to {_fmt_ts(window_end)} ({run_mode} run)", step_start_time, datetime.datetime.now(), "COMPLETED", None))
            except Exception as e:
                wm_logs.append((run_id, "EXECUTE_DQ_RULES_MASTER", "WATERMARK_UPDATE", f"Watermark update failed: {str(e)[:300]}", step_start_time, datetime.datetime.now(), "FAILED", str(e)[:500]))
        try:
            log_and_return(session, config, wm_logs, 0)
        except Exception:
            pass

    # =========================================================================
    # BUSINESS IMPACT (V1.9.2): value the failed rules in business terms (DQ_BUSINESS_IMPACT_RESULTS).
    # Best-effort: a scoring problem is audit-logged and never changes the return code.
    # =========================================================================
    if failure_count > 0:
        bi_start = datetime.datetime.now()
        try:
            bi_out = session.sql(f"CALL {FRAMEWORK_PATH}.SP_SCORE_BUSINESS_IMPACT(?)", params=[int(run_id)]).collect()
            bi_logs = [(run_id, "EXECUTE_DQ_RULES_MASTER", "BUSINESS_IMPACT", f"Business impact scored: {str(bi_out[0][0])[:400]}", bi_start, datetime.datetime.now(), "COMPLETED", None)]
        except Exception as e:
            bi_logs = [(run_id, "EXECUTE_DQ_RULES_MASTER", "BUSINESS_IMPACT", f"Business impact scoring skipped: {str(e)[:300]}", bi_start, datetime.datetime.now(), "WARNING", str(e)[:500])]
        try:
            log_and_return(session, config, bi_logs, 0)
        except Exception:
            pass

    # Final Return Code Logic
    if error_count > 0 or file_generation_error: 
        return int(config["EXECUTION_ERROR"])
    elif drift_skipped:
        return 409
    elif failure_count > 0: 
        return int(config["FAILED_CODE"])
    else: 
        return int(config["SUCCESS_CODE"])
';
