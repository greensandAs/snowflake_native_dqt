-- DQ handler with ERROR_FLAG toggle to skip failed-record and primary-key capture
-- V1.9.2: single GROUP BY key aggregate; scope NEW_VS_ALL checks window keys against the whole table
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};
CREATE OR REPLACE PROCEDURE SP_UNIQUENESS_CHECK("RULE" VARIANT)
RETURNS NUMBER(38, 0)
LANGUAGE SQL
EXECUTE AS CALLER
AS '
DECLARE
    v_capture_rows NUMBER DEFAULT 0; -- rows written by SP_CAPTURE_FAILED_ROWS (V1.9.0)
    v_error_flag BOOLEAN DEFAULT TRUE;
    v_sql TEXT;
    v_result RESULTSET;
    v_total INT DEFAULT 0;
    v_unexpected INT DEFAULT 0;
    v_percent FLOAT DEFAULT 0;
    v_status_code NUMBER;
    v_allowed_deviation FLOAT DEFAULT 0;
    v_error_message STRING;
    v_step STRING DEFAULT ''INITIALIZATION'';
    v_run_id NUMBER DEFAULT -1;
    v_column_nm STRING;
    v_database_name STRING;
    v_schema_name STRING;
    v_table_name STRING;
    v_data_asset_id NUMBER;
    v_check_config_id NUMBER;
    v_expectation_id NUMBER;
    v_run_name STRING;
    v_data_asset_name STRING;
    v_expectation_name STRING;
    v_dq_db_name STRING;
    v_dq_schema_name STRING;
    v_success_code NUMBER;
    v_failed_code NUMBER;
    v_execution_error NUMBER;
    v_failed_records_table STRING;
    v_failed_rows_cnt_limit NUMBER;
    v_kwargs_variant VARIANT;
    v_batch_id NUMBER DEFAULT -1;
    v_procedure_name STRING;
    v_stage_path STRING;
    v_input_rule_str STRING;
    v_log_message STRING;
    v_rows_inserted NUMBER DEFAULT 0;
    v_failed_rows_threshold INT DEFAULT 10000000;
    v_dimension STRING;
    v_observed_value VARIANT;

    v_dataset_type STRING;
    v_sql_query STRING;
    v_from_clause STRING;
    v_column_expr STRING;
    -- V1.9.2: one key aggregate (v_keys_sql) drives counts, failed rows, keys and value counts
    v_uniq_scope STRING DEFAULT ''FULL'';   -- FULL | INCREMENTAL | NEW_VS_ALL (set by the orchestrator)
    v_full_src STRING;                    -- source without the incremental window
    v_rows_src STRING;                    -- where failed rows are read: window, or whole table for NEW_VS_ALL
    v_not_blank STRING;
    v_keys_sql STRING;
    v_dup_filter STRING;

    v_unique_count INT DEFAULT 0;
    v_missing_count INT DEFAULT 0;
    v_unexpected_percent_total FLOAT DEFAULT 0;
    v_unexpected_percent_nonmissing FLOAT DEFAULT 0;
    v_missing_percent FLOAT DEFAULT 0;

    v_key_column_names STRING;
    v_pk_column_names STRING;
    v_ck_column_names STRING;
    v_key_construct_expr STRING;
    v_key_parts_list STRING;
    v_partial_unexpected_list VARIANT;

    v_clean_dataset_name STRING;
    v_full_target_table_name STRING;

    v_column_profile VARIANT;
    v_value_counts VARIANT;
    v_col_unique_count NUMBER;
    v_col_unique_percent FLOAT;

BEGIN
    v_input_rule_str := TO_VARCHAR(RULE);

    v_step := ''CONFIG_LOADING'';
    v_procedure_name := COALESCE(RULE:PROCEDURE_NAME::STRING, ''SP_UNIQUENESS_CHECK2'');
    v_run_id := COALESCE(RULE:DATASET_RUN_ID::NUMBER, -1);
    v_check_config_id := COALESCE(RULE:RULE_CONFIG_ID::NUMBER, -1);

    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Loading configuration'');

    BEGIN
        v_sql := ''SELECT DQ_DB_NAME, DQ_SCHEMA_NAME, SUCCESS_CODE, FAILED_CODE, EXECUTION_ERROR FROM DQ_JOB_EXEC_CONFIG LIMIT 1'';
        v_result := (EXECUTE IMMEDIATE v_sql);
        LET v_config_cursor CURSOR FOR v_result;
        FOR config_record IN v_config_cursor DO
            v_dq_db_name := config_record.DQ_DB_NAME;
            v_dq_schema_name := config_record.DQ_SCHEMA_NAME;
            v_success_code := config_record.SUCCESS_CODE;
            v_failed_code := config_record.FAILED_CODE;
            v_execution_error := config_record.EXECUTION_ERROR;
            BREAK;
        END FOR;

        IF (v_dq_db_name IS NULL OR v_dq_schema_name IS NULL) THEN
            v_error_message := ''Required Configuration parameter is missing in DQ_JOB_EXEC_CONFIG'';
            v_status_code := 400;
            UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
            RETURN v_status_code;
        END IF;
        v_status_code := v_execution_error; 
    EXCEPTION
        WHEN OTHER THEN
            v_error_message := ''Error loading config: '' || SQLERRM;
            v_status_code := 400;
            UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
            RETURN v_status_code;
    END;
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = ''Config Loaded'' WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''RULE_PARSING'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', :v_input_rule_str);

    BEGIN
        v_column_nm := RULE:COLUMN_NAME::STRING;
        v_database_name := RULE:DATABASE_NAME::STRING;
        v_schema_name := RULE:SCHEMA_NAME::STRING;
        v_table_name := RULE:TABLE_NAME::STRING;
        v_dataset_type := RULE:DATASET_TYPE::STRING;
        v_sql_query := RULE:CUSTOM_SQL::STRING;
        v_data_asset_name := RULE:DATASET_NAME::STRING;
        v_kwargs_variant := PARSE_JSON(RULE:KWARGS);
        v_error_flag := COALESCE(RULE:ERROR_FLAG::BOOLEAN, TRUE);
        v_allowed_deviation := COALESCE(v_kwargs_variant:mostly::FLOAT, 1.0);
        v_failed_rows_cnt_limit := v_kwargs_variant:failed_row_count::NUMBER;
        v_expectation_id := COALESCE(RULE:EXPECTATION_ID::NUMBER, -1);
        v_dimension := RULE:DIMENSION;
        v_data_asset_id := COALESCE(RULE:DATASET_ID::NUMBER, -1);
        v_run_name := RULE:RUN_NAME::STRING;
        v_expectation_name := RULE:EXPECTATION_NAME::STRING;
        v_key_column_names := RULE:KEY_COLUMN_NAMES::STRING;

        IF (v_column_nm IS NULL) THEN
            v_error_message := ''COLUMN_NAME is required.'';
            v_status_code := v_execution_error;
            UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
            RETURN v_status_code;
        END IF;

        IF (UPPER(v_dataset_type) = ''QUERY'') THEN
             IF (v_sql_query IS NULL) THEN
                 v_error_message := ''CUSTOM_SQL is required for QUERY type.'';
                 v_status_code := v_execution_error;
                 RETURN v_status_code;
             END IF;
             v_full_src := ''('' || v_sql_query || '') AS custom_query_source'';
             v_from_clause := FN_DQ_WINDOW_SOURCE(v_full_src, RULE);
             v_column_expr := ''"'' || v_column_nm || ''"'';
        ELSE
             IF (v_database_name IS NULL OR v_table_name IS NULL) THEN
                 v_error_message := ''DATABASE_NAME and TABLE_NAME are required for TABLE type.'';
                 v_status_code := v_execution_error;
                 RETURN v_status_code;
             END IF;
             v_full_src := ''"'' || v_database_name || ''"."'' || v_schema_name || ''"."'' || v_table_name || ''"'';
             v_from_clause := FN_DQ_WINDOW_SOURCE(v_full_src, RULE);
             v_column_expr := ''"'' || v_column_nm || ''"'';
        END IF;

        -- NEW_VS_ALL only applies when the orchestrator also passed a window (otherwise v_from_clause = v_full_src)
        v_uniq_scope := IFF(UPPER(COALESCE(RULE:UNIQ_SCOPE::STRING, '''')) = ''NEW_VS_ALL'' AND v_from_clause <> v_full_src,
                            ''NEW_VS_ALL'', IFF(v_from_clause <> v_full_src, ''INCREMENTAL'', ''FULL''));
        v_not_blank := v_column_expr || '' IS NOT NULL AND TRIM(COALESCE('' || v_column_expr || ''::STRING, '''''''')) <> '''''''''';
        -- One row per key with its row count. NEW_VS_ALL: only keys present in the window, counted across the whole table
        v_keys_sql := ''SELECT '' || v_column_expr || '' AS col_val, COUNT(*) AS cnt FROM '' ||
                      IFF(v_uniq_scope = ''NEW_VS_ALL'',
                          v_full_src || '' WHERE '' || v_not_blank || '' AND '' || v_column_expr || '' IN (SELECT '' || v_column_expr ||
                          '' FROM '' || v_from_clause || '' WHERE '' || v_not_blank || '')'',
                          v_from_clause || '' WHERE '' || v_not_blank) || '' GROUP BY 1'';
        v_dup_filter := '' WHERE '' || v_not_blank || '' AND '' || v_column_expr ||
                        '' IN (SELECT col_val FROM ('' || v_keys_sql || '') WHERE cnt > 1)'';
        v_rows_src := IFF(v_uniq_scope = ''NEW_VS_ALL'', v_full_src, v_from_clause);
    EXCEPTION
        WHEN OTHER THEN
            v_error_message := ''Parsing Error: '' || SQLERRM;
            v_status_code := v_execution_error;
            UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
            RETURN v_status_code;
    END;
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = ''Rule Parsed'' WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''MAIN_QUERY'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Validation'');

    IF (v_error_message IS NULL) THEN
        BEGIN
            -- V1.9.2: one pass. FULL / INCREMENTAL group the (windowed) source once; the NULL/blank group holds the
            -- missing rows. NEW_VS_ALL reports the window rows, failing those whose key occurs more than once in the table.
            IF (v_uniq_scope = ''NEW_VS_ALL'') THEN
                v_sql := ''WITH k AS ('' || v_keys_sql || '') '' ||
                         ''SELECT COUNT(*) AS total_count, '' ||
                         ''COUNT(DISTINCT IFF('' || v_not_blank || '', '' || v_column_expr || '', NULL)) AS unique_count, '' ||
                         ''COUNT_IF(NOT ('' || v_not_blank || '')) AS missing_count, '' ||
                         ''COUNT_IF(k.cnt > 1) AS unexpected_count '' ||
                         ''FROM '' || v_from_clause || '' LEFT JOIN k ON k.col_val = '' || v_column_expr;
            ELSE
                v_sql := ''SELECT COALESCE(SUM(cnt), 0) AS total_count, COUNT(col_val) AS unique_count, '' ||
                         ''COALESCE(SUM(IFF(col_val IS NULL, cnt, 0)), 0) AS missing_count, '' ||
                         ''COALESCE(SUM(IFF(col_val IS NOT NULL AND cnt > 1, cnt, 0)), 0) AS unexpected_count '' ||
                         ''FROM (SELECT IFF('' || v_not_blank || '', '' || v_column_expr || '', NULL) AS col_val, COUNT(*) AS cnt '' ||
                         ''FROM '' || v_from_clause || '' GROUP BY 1)'';
            END IF;

            v_result := (EXECUTE IMMEDIATE v_sql);
            LET v_cursor CURSOR FOR v_result;
            FOR record IN v_cursor DO
                v_total := COALESCE(record.total_count, 0);
                v_unique_count := COALESCE(record.unique_count, 0);
                v_missing_count := COALESCE(record.missing_count, 0);
                v_unexpected := COALESCE(record.unexpected_count, 0);
                BREAK;
            END FOR;
            
            v_missing_percent := CASE WHEN v_total = 0 THEN 0 ELSE (v_missing_count::FLOAT / v_total) END;
            v_unexpected_percent_total := CASE WHEN v_total = 0 THEN 0 ELSE (v_unexpected::FLOAT) / v_total END;
            v_unexpected_percent_nonmissing := CASE WHEN (v_total - v_missing_count) = 0 THEN 0 ELSE (v_unexpected::FLOAT / (v_total - v_missing_count)) END;
            v_percent := v_unexpected_percent_total;

            v_status_code := CASE WHEN (1.0 - v_percent) >= v_allowed_deviation THEN v_success_code ELSE v_failed_code END;
            v_log_message := ''Uniqueness adherence: '' || ((1.0 - v_percent) * 100)::STRING || ''%. Required: '' || (v_allowed_deviation * 100)::STRING || ''%.'';

            v_observed_value := OBJECT_CONSTRUCT(
                ''observed_uniqueness_percent'', (1.0 - v_percent) * 100,
                ''unique_count'', v_unique_count,
                ''element_count'', v_total,
                ''missing_count'', v_missing_count,
                ''unexpected_count'', v_unexpected
            );
        EXCEPTION
            WHEN OTHER THEN
                v_error_message := ''Validation Error: '' || SQLERRM;
                v_status_code := v_execution_error;
                UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
                RETURN v_status_code;
        END;
    END IF;
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = :v_log_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''CAPTURE_FAILED_KEYS'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Key Capture'');

    IF (v_unexpected > 0 AND UPPER(v_dataset_type) = ''TABLE'' AND v_error_flag = TRUE) THEN
        BEGIN
            v_sql := ''SELECT PRIMARY_KEY_COLUMNS FROM DQ_DATASET WHERE DATASET_ID = '' || v_data_asset_id;
            v_result := (EXECUTE IMMEDIATE v_sql);
            LET v_pk_cursor CURSOR FOR v_result;
            FOR pk_record IN v_pk_cursor DO
                v_pk_column_names := ARRAY_TO_STRING(PARSE_JSON(pk_record.PRIMARY_KEY_COLUMNS):primary_key, '','');
                BREAK;
            END FOR;
            v_key_column_names := COALESCE(v_pk_column_names, v_key_column_names);

            IF (v_key_column_names IS NOT NULL) THEN
                SELECT LISTAGG('''''''' || TRIM(value) || '''''''' || '', '' || TRIM(value), '', '') WITHIN GROUP (ORDER BY seq)
                INTO v_key_parts_list FROM TABLE(SPLIT_TO_TABLE(:v_key_column_names, '',''));
                v_key_construct_expr := ''OBJECT_CONSTRUCT('' || v_key_parts_list || '')'';

                v_sql := ''INSERT INTO DQ_FAILED_ROW_KEYS (DATASET_RUN_ID, RULE_CONFIG_ID, DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, FAILED_KEY) SELECT '' ||
                         v_run_id || '', '' || v_check_config_id || '', '''''' || COALESCE(v_database_name, ''N/A'') || '''''', '''''' || COALESCE(v_schema_name, ''N/A'') || '''''', '''''' || COALESCE(v_table_name, ''N/A'') || '''''', '' || v_key_construct_expr ||
                         '' FROM '' || v_rows_src || v_dup_filter ||
                         CASE WHEN v_failed_rows_cnt_limit > 0 THEN '' LIMIT '' || v_failed_rows_cnt_limit ELSE '''' END;
                EXECUTE IMMEDIATE v_sql;
                v_rows_inserted := SQLROWCOUNT;
                v_log_message := v_rows_inserted || '' keys captured.'';
            ELSE
                 v_log_message := ''Skipped key capture - No Primary Key found.'';
            END IF;
        EXCEPTION
             WHEN OTHER THEN 
                v_log_message := ''Key Capture Failed: '' || SQLERRM;
        END;
    ELSEIF (v_unexpected > 0 AND UPPER(v_dataset_type) = ''TABLE'' AND v_error_flag = FALSE) THEN
        v_log_message := ''Error record capture skipped due to configuration (ERROR_FLAG = FALSE).'';
    ELSE
         v_log_message := ''Skipped key capture - No unexpected rows or Query type.'';
    END IF;
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = :v_log_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''INSERT_FAILED_RECORDS'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Failed Records'');

    IF (v_unexpected > 0 AND v_error_flag = TRUE) THEN
        BEGIN
            v_clean_dataset_name := REGEXP_REPLACE(v_data_asset_name, ''[^a-zA-Z0-9]'', ''_'');
            v_failed_records_table := v_clean_dataset_name || ''_DQ_FAILURE'';
            v_full_target_table_name := ''"'' || v_dq_db_name || ''"."DQ_ERRORS"."'' || v_failed_records_table || ''"'';
            
            v_sql := ''CREATE TABLE IF NOT EXISTS '' || v_full_target_table_name || '' AS SELECT '' ||
                     v_run_id || ''::NUMBER(38,0) AS DATASET_RUN_ID, '' ||
                     v_data_asset_id || ''::NUMBER(38,0) AS DATASET_ID, '' ||
                     v_check_config_id || ''::NUMBER(38,0) AS RULE_CONFIG_ID, '' ||
                     ''CURRENT_TIMESTAMP()::TIMESTAMP_LTZ AS DQ_LOAD_TIMESTAMP, * FROM '' || v_from_clause || '' WHERE 1=0'';
            EXECUTE IMMEDIATE v_sql;

            -- NEW_VS_ALL: the window rows and their older copies, so both sides of each duplicate are visible
            v_sql := ''INSERT INTO '' || v_full_target_table_name || '' SELECT '' || v_run_id || '', '' || v_data_asset_id || '', '' || v_check_config_id || '', CURRENT_TIMESTAMP(), * FROM '' || v_rows_src ||
                     v_dup_filter ||
                     CASE WHEN v_failed_rows_cnt_limit > 0 THEN '' LIMIT '' || v_failed_rows_cnt_limit ELSE '''' END;
            CALL SP_CAPTURE_FAILED_ROWS(:v_sql) INTO :v_capture_rows;
            v_rows_inserted := v_capture_rows;
            v_log_message := v_rows_inserted || '' records stored in '' || v_failed_records_table;
        EXCEPTION
             WHEN OTHER THEN 
                v_log_message := ''Failed Record Capture Error: '' || SQLERRM;
                UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_log_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
                RETURN 400;
        END;
    ELSEIF (v_unexpected > 0 AND v_error_flag = FALSE) THEN
        v_log_message := ''Error record capture skipped due to configuration (ERROR_FLAG = FALSE).'';
    ELSE
        v_log_message := ''No failed records to capture.'';
    END IF;
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = :v_log_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''COMPUTE_ERROR_METRICS'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Computing column profile metrics for error records'');
    
    IF (v_unexpected > 0) THEN
        BEGIN
            v_sql := ''SELECT COUNT(*) AS unique_cnt, '' ||
                     ''CASE WHEN SUM(cnt) > 0 THEN (COUNT(*)::FLOAT / SUM(cnt)) * 100 ELSE 0 END AS unique_pct '' ||
                     ''FROM ('' || v_keys_sql || '') WHERE cnt > 1'';
            
            v_result := (EXECUTE IMMEDIATE v_sql);
            LET v_profile_cursor CURSOR FOR v_result;
            FOR profile_rec IN v_profile_cursor DO
                v_col_unique_count := profile_rec.unique_cnt;
                v_col_unique_percent := profile_rec.unique_pct;
                BREAK;
            END FOR;
            
            v_column_profile := OBJECT_CONSTRUCT(
                ''column_name'', v_column_nm,
                ''error_total_count'', v_unexpected,
                ''error_unique_percent'', v_col_unique_percent,
                ''error_unique_count'', v_col_unique_count,
                ''missing_percentage'', v_missing_percent * 100,
                ''missing_count'', v_missing_count
            );
            
            v_sql := ''SELECT OBJECT_AGG(TRIM(col_val::STRING), cnt) AS value_counts FROM ('' ||
                     ''SELECT col_val, cnt FROM ('' || v_keys_sql || '') WHERE cnt > 1 ORDER BY cnt DESC LIMIT 1000)'';
            
            v_result := (EXECUTE IMMEDIATE v_sql);
            LET v_vc_cursor CURSOR FOR v_result;
            FOR vc_rec IN v_vc_cursor DO
                v_value_counts := OBJECT_CONSTRUCT(''value_counts_without_nan'', vc_rec.value_counts);
                BREAK;
            END FOR;
            
            v_log_message := ''Column profile and value counts computed for error records'';
        EXCEPTION
            WHEN OTHER THEN
                v_error_message := ''Error computing error metrics: '' || SQLERRM;
                v_column_profile := NULL;
                v_value_counts := NULL;
                v_log_message := ''Warning: Could not compute error metrics - '' || SQLERRM;
        END;
    ELSE
        v_column_profile := NULL;
        v_value_counts := NULL;
        v_log_message := ''No error records - skipping metrics computation'';
    END IF;
    
    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = :v_log_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;

    v_step := ''INSERT_DQ_RESULTS_TABLE'';
    INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, STATUS, LOG_MESSAGE)
    VALUES (:v_run_id, :v_check_config_id, :v_procedure_name, :v_step, CURRENT_TIMESTAMP(), ''STARTED'', ''Results'');

    IF (v_error_message IS NULL) THEN
        BEGIN
            LET v_details_obj VARIANT := OBJECT_CONSTRUCT(''column'', v_column_nm, ''mostly'', v_allowed_deviation, ''uniqueness_scope'', v_uniq_scope);
            LET v_results_obj VARIANT := OBJECT_CONSTRUCT(''element_count'', v_total, ''unexpected_count'', v_unexpected, ''unexpected_percent'', v_percent * 100, ''failed_records_table'', v_failed_records_table, ''missing_count'', v_missing_count);

            LET v_safe_details_str STRING := REPLACE(REPLACE(TO_JSON(v_details_obj), ''\\\\'', ''\\\\\\\\''), '''''''', '''''''''''');
            LET v_safe_results_str STRING := REPLACE(REPLACE(TO_JSON(v_results_obj), ''\\\\'', ''\\\\\\\\''), '''''''', '''''''''''');
            LET v_safe_rule_str STRING := REPLACE(REPLACE(COALESCE(RULE::STRING, ''null''), ''\\\\'', ''\\\\\\\\''), '''''''', '''''''''''');

            v_sql := ''INSERT INTO "'' || v_dq_db_name || ''"."'' || v_dq_schema_name || ''".DQ_RULE_RESULTS (
                BATCH_ID, DATASET_RUN_ID, DATASET_ID, RULE_CONFIG_ID, EXPECTATION_ID, RUN_NAME, RUN_TIMESTAMP, DATASET_NAME,
                EXPECTATION_CONFIG, IS_SUCCESS, RESULTS, EXPECTATION_NAME, DETAILS, ELEMENT_COUNT,
                MISSING_COUNT, MISSING_PERCENT, OBSERVED_VALUE, PARTIAL_UNEXPECTED_COUNTS, PARTIAL_UNEXPECTED_INDEX_LIST, PARTIAL_UNEXPECTED_LIST,
                UNEXPECTED_COUNT, UNEXPECTED_PERCENT, UNEXPECTED_PERCENT_NONMISSING, UNEXPECTED_PERCENT_TOTAL, UNEXPECTED_ROWS, DATA_ROWS, FAILED_ROWS, DIMENSION
                ) SELECT '' || 
                COALESCE(v_batch_id::STRING, ''null'') || '', '' || COALESCE(v_run_id::STRING, ''null'') || '', '' || COALESCE(v_data_asset_id::STRING, ''null'') || '', '' ||
                COALESCE(v_check_config_id::STRING, ''null'') || '', '' || COALESCE(v_expectation_id::STRING, ''null'') || '', '''''' || REPLACE(COALESCE(v_run_name, ''null''), '''''''', '''''''''''') || '''''', CURRENT_TIMESTAMP(), '''''' || REPLACE(COALESCE(v_data_asset_name, ''null''), '''''''', '''''''''''') || '''''', 
                PARSE_JSON('''''' || v_safe_rule_str || ''''''), '' || 
                CASE WHEN v_status_code = v_success_code THEN ''TRUE'' ELSE ''FALSE'' END || '', 
                PARSE_JSON('''''' || v_safe_results_str || ''''''), '''''' || REPLACE(COALESCE(v_expectation_name, ''null''), '''''''', '''''''''''') || '''''', 
                PARSE_JSON('''''' || v_safe_details_str || ''''''), '' ||
                COALESCE(v_total::STRING, ''null'') || '', '' ||
                COALESCE(v_missing_count::STRING, ''null'') || '', '' ||
                COALESCE(v_missing_percent*100::STRING, ''null'') || '', '' ||
                ''PARSE_JSON('''''' || REPLACE(COALESCE(v_observed_value::STRING, ''null''), '''''''', '''''''''''') || ''''''), '' ||
                ''PARSE_JSON('''''' || REPLACE(COALESCE(v_value_counts::STRING, ''null''), '''''''', '''''''''''') || ''''''), NULL::VARIANT, NULL::VARIANT, '' ||
                COALESCE(v_unexpected::STRING, ''null'') || '', '' ||
                COALESCE(v_percent*100::STRING, ''null'') || '', '' ||
                COALESCE(v_unexpected_percent_nonmissing*100::STRING, ''null'') || '', '' ||
                COALESCE(v_unexpected_percent_total*100::STRING, ''null'') || '', PARSE_JSON('''''' || REPLACE(COALESCE(v_column_profile::STRING, ''null''), '''''''', '''''''''''') || ''''''), NULL::VARIANT, NULL::VARIANT, '''''' || COALESCE(v_dimension, ''null'') || '''''''';
            
            EXECUTE IMMEDIATE v_sql;
        EXCEPTION
            WHEN OTHER THEN
                v_error_message := ''Result Insert Failed: '' || SQLERRM;
                UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''FAILED'', ERROR_MESSAGE = :v_error_message WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
                RETURN 400;
        END;
    END IF;

    UPDATE DQ_RULE_AUDIT_LOG SET END_TIMESTAMP = CURRENT_TIMESTAMP(), STATUS = ''COMPLETED'', LOG_MESSAGE = ''Results stored'' WHERE DATASET_RUN_ID = :v_run_id AND RULE_CONFIG_ID = :v_check_config_id AND STEP_NAME = :v_step;
    RETURN v_status_code;

EXCEPTION
    WHEN OTHER THEN
        INSERT INTO DQ_RULE_AUDIT_LOG (DATASET_RUN_ID, RULE_CONFIG_ID, PROCEDURE_NAME, STEP_NAME, START_TIMESTAMP, END_TIMESTAMP, STATUS, ERROR_MESSAGE)
        VALUES (COALESCE(:v_run_id, -1), COALESCE(:v_check_config_id, -1), COALESCE(:v_procedure_name, ''SP_UNIQUENESS_CHECK''), ''UNKNOWN'', CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP(), ''FAILED'', SQLERRM);
        RETURN 400;
END;
';
