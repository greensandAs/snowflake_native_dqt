-- SCD recon demo, step 2: register project, datasets and one recon rule per dataset (idempotent)
-- Same rule type (expect_table_row_count_to_equal_other_table) handles SCD1 and SCD2 via KWARGS.scd_type
USE SCHEMA DQ_FRAMEWORK.METADATA;

DELETE FROM DQ_PROJECTS    WHERE PROJECT_ID = 901;
DELETE FROM DQ_DATASET     WHERE DATASET_ID IN (9011, 9012);
-- Also clears rules accepted from recommendations (demo step 6) so the demo replays cleanly
DELETE FROM DQ_RULE_CONFIG WHERE RULE_CONFIG_ID IN (90111, 90121) OR DATASET_ID IN (9011, 9012);
DELETE FROM DQ_RULE_RECOMMENDATIONS WHERE DATASET_ID IN (9011, 9012);

INSERT INTO DQ_PROJECTS (PROJECT_ID, BU_NAME, APP_NAME, PROJECT_NAME, PROJECT_DESC, CREATED_BY)
VALUES (901, 'COMMERCIAL', 'PRISM', 'PRISM_MDM_DEMO', 'CORE -> CONFORMED SCD1/SCD2 reconciliation demo', CURRENT_USER());

INSERT INTO DQ_DATASET (DATASET_ID, PROJECT_ID, PROJECT_NAME, DATASET_TYPE, DATASET_NAME,
                        DATABASE_NAME, SCHEMA_NAME, TABLE_NAME, LAYER, DATASET_DESCRIPTION,
                        CREATED_BY, CREATED_TIMESTAMP)
VALUES
    (9011, 901, 'PRISM_MDM_DEMO', 'TABLE', 'PRODUCT_MASTER',
     'PRISM_MDM_DEMO', 'CONFORMED', 'PRODUCT_MASTER', 'CONFORMED', 'Conformed SCD2 product master (one active version per product)',
     CURRENT_USER(), CURRENT_TIMESTAMP()),
    (9012, 901, 'PRISM_MDM_DEMO', 'TABLE', 'CUSTOMER_MASTER',
     'PRISM_MDM_DEMO', 'CONFORMED', 'CUSTOMER_MASTER', 'CONFORMED', 'Conformed SCD1 customer master',
     CURRENT_USER(), CURRENT_TIMESTAMP());

INSERT INTO DQ_RULE_CONFIG (RULE_CONFIG_ID, EXPECTATION_ID, DATASET_ID, EXPECTATION_NAME, EXPECTATION_TYPE,
                            KWARGS, DIMENSION, RULE_DESCRIPTION, CHECK_TYPE, SEVERITY, DQ_ENGINE,
                            IS_ACTIVE, ERROR_FLAG, CREATED_BY, CREATED_TIMESTAMP)
SELECT 90111, 4, 9011, 'expect_table_row_count_to_equal_other_table', 'expect_table_row_count_to_equal_other_table',
       '{"scd_type": 2, "recon_mode": "latest_load", "data_source": "MDM",
         "source_database": "PRISM_MDM_DEMO", "source_schema": "CORE", "source_table": "MDM_PRODUCT",
         "partition_keys": ["PRODUCT_MDM_ID", "BRAND_NAME", "MARKET_NAME", "UNITS_PER_PACKAGE"],
         "business_id_cols": ["PRODUCT_MDM_ID"],
         "active_flag_col": "IS_ACTIVE", "active_value": "Y", "inactive_value": "N",
         "core_insert_date_col": "INSERT_DATE_TIME", "conformed_update_date_col": "UPDATE_DATE_TIME"}',
       'VOLUME', 'SCD2 CORE vs CONFORMED active/inactive count recon', 'ROW_COUNT_MATCH', 'HIGH', 'SQL',
       TRUE, FALSE, CURRENT_USER(), CURRENT_TIMESTAMP()
UNION ALL
SELECT 90121, 4, 9012, 'expect_table_row_count_to_equal_other_table', 'expect_table_row_count_to_equal_other_table',
       '{"scd_type": 1, "recon_mode": "latest_load", "data_source": "MDM",
         "source_database": "PRISM_MDM_DEMO", "source_schema": "CORE", "source_table": "MDM_CUSTOMER",
         "partition_keys": ["CUSTOMER_MDM_ID", "CUSTOMER_NAME", "CITY"],
         "core_insert_date_col": "INSERT_DATE_TIME", "conformed_update_date_col": "UPDATE_DATE_TIME"}',
       'VOLUME', 'SCD1 CORE vs CONFORMED total count recon', 'ROW_COUNT_MATCH', 'HIGH', 'SQL',
       TRUE, FALSE, CURRENT_USER(), CURRENT_TIMESTAMP();
