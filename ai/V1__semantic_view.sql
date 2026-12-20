-- Business-aware DQ (V1.9.2): semantic view for Cortex Analyst / the DQ business impact agent.
-- Deployed by deploy.py --phase ai (after tables and procedures). Not part of the Native App build.
-- Logical tables are the V1.9.2 views:
--   impact      VW_DQ_BUSINESS_IMPACT         one row per failed rule and run, valued in business terms
--   results     VW_DQ_RULE_RESULTS_BUSINESS   every evaluated rule (passed and failed) with business context
--   kpi_health  VW_DQ_KPI_HEALTH              KPI status from the latest run of each rule feeding it
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE SEMANTIC VIEW SV_DQ_BUSINESS_IMPACT
  TABLES (
    impact AS {{framework_db}}.{{framework_schema}}.VW_DQ_BUSINESS_IMPACT
      PRIMARY KEY (DATASET_RUN_ID, RULE_CONFIG_ID)
      WITH SYNONYMS = ('business impact', 'data quality issues', 'failed rules', 'error impact')
      COMMENT = 'One row per failed DQ rule per dataset run, with the business process, KPI, owner, impact amount and Business Impact Score',
    results AS {{framework_db}}.{{framework_schema}}.VW_DQ_RULE_RESULTS_BUSINESS
      PRIMARY KEY (DATASET_RUN_ID, RULE_CONFIG_ID)
      WITH SYNONYMS = ('rule results', 'checks', 'dq results')
      COMMENT = 'Every evaluated DQ rule per run, passed or failed, with its business domain, process and KPI. Use for pass rates',
    kpi_health AS {{framework_db}}.{{framework_schema}}.VW_DQ_KPI_HEALTH
      PRIMARY KEY (KPI_ID)
      WITH SYNONYMS = ('kpi status', 'kpi health', 'report health')
      COMMENT = 'Current health of each business KPI, from the latest run of every rule that feeds it'
  )
  DIMENSIONS (
    impact.run_id AS impact.DATASET_RUN_ID COMMENT = 'Dataset run id',
    impact.rule_config_id AS impact.RULE_CONFIG_ID WITH SYNONYMS = ('rule id', 'rule') COMMENT = 'DQ rule id',
    impact.run_date AS impact.RUN_DATE WITH SYNONYMS = ('date', 'day') COMMENT = 'Date of the DQ run',
    impact.run_timestamp AS impact.RUN_TIMESTAMP COMMENT = 'Time of the DQ run',
    impact.dataset_name AS impact.DATASET_NAME WITH SYNONYMS = ('dataset', 'table') COMMENT = 'Checked dataset',
    impact.project_name AS impact.PROJECT_NAME COMMENT = 'DQ project',
    impact.business_unit AS impact.BU_NAME WITH SYNONYMS = ('bu') COMMENT = 'Business unit of the project',
    impact.domain_name AS impact.DOMAIN_NAME WITH SYNONYMS = ('business domain', 'domain') COMMENT = 'Business domain, e.g. Finance, Sales',
    impact.process_name AS impact.PROCESS_NAME WITH SYNONYMS = ('business process', 'process') COMMENT = 'Business process that uses the dataset',
    impact.process_criticality AS impact.PROCESS_CRITICALITY COMMENT = 'Process criticality from 1 (low) to 5 (business critical)',
    impact.kpi_name AS impact.KPI_NAME WITH SYNONYMS = ('kpi', 'metric', 'report') COMMENT = 'Business KPI affected by the rule',
    impact.is_regulatory AS impact.IS_REGULATORY WITH SYNONYMS = ('compliance', 'regulatory') COMMENT = 'TRUE when the KPI is used for regulatory reporting',
    impact.regulation AS impact.REGULATION COMMENT = 'Regulation of the KPI, e.g. SOX, GDPR',
    impact.expectation_name AS impact.EXPECTATION_NAME WITH SYNONYMS = ('check', 'check type') COMMENT = 'DQ check type of the rule',
    impact.column_name AS impact.COLUMN_NAME COMMENT = 'Checked column',
    impact.business_term AS impact.BUSINESS_TERM WITH SYNONYMS = ('business field') COMMENT = 'Business meaning of the checked column',
    impact.is_cde AS impact.IS_CDE WITH SYNONYMS = ('critical data element') COMMENT = 'TRUE when the column is a critical data element',
    impact.dq_dimension AS impact.DIMENSION COMMENT = 'DQ dimension, e.g. COMPLETENESS, VALIDITY, INTEGRITY',
    impact.severity AS impact.SEVERITY COMMENT = 'Rule severity: CRITICAL, HIGH, MEDIUM, LOW',
    impact.impact_type AS impact.IMPACT_TYPE COMMENT = 'REVENUE, COST, COMPLIANCE, CUSTOMER_EXPERIENCE or OPERATIONAL',
    impact.impact_model AS impact.IMPACT_MODEL COMMENT = 'How the amount was valued: FIXED_PER_RECORD, SUM_OF_COLUMN, FIXED_PER_FAILURE, CUSTOM_SQL, NONE',
    impact.impact_tier AS impact.IMPACT_TIER WITH SYNONYMS = ('priority', 'tier') COMMENT = 'Priority P1 (highest) to P4',
    impact.currency AS impact.CURRENCY COMMENT = 'Currency of the impact amount',
    impact.amount_basis AS impact.AMOUNT_BASIS COMMENT = 'CAPTURED_ROWS, EXTRAPOLATED, PER_RECORD, PER_FAILURE or CUSTOM_SQL',
    impact.owner_name AS impact.OWNER_NAME WITH SYNONYMS = ('owner', 'responsible team') COMMENT = 'Business owner to act on the issue',
    impact.owner_email AS impact.OWNER_EMAIL COMMENT = 'Owner email',
    impact.consequence_text AS impact.CONSEQUENCE_TEXT COMMENT = 'What goes wrong in the business when the rule fails',
    impact.recommended_action AS impact.RECOMMENDED_ACTION COMMENT = 'First action the owner should take',
    impact.scoring_status AS impact.STATUS COMMENT = 'SCORED, NO_MODEL, UNMAPPED or AMOUNT_FAILED',
    impact.is_latest_for_rule AS impact.IS_LATEST_FOR_RULE WITH SYNONYMS = ('current', 'open', 'latest')
      COMMENT = 'TRUE on the most recent scored failure of each rule; use for current or open issues',

    results.result_run_id AS results.DATASET_RUN_ID COMMENT = 'Dataset run id of the rule result',
    results.result_rule_id AS results.RULE_CONFIG_ID COMMENT = 'Rule id of the rule result',
    results.result_date AS results.RUN_DATE COMMENT = 'Date of the rule result',
    results.result_dataset AS results.DATASET_NAME COMMENT = 'Dataset of the rule result',
    results.result_domain AS results.DOMAIN_NAME COMMENT = 'Business domain of the rule result',
    results.result_process AS results.PROCESS_NAME COMMENT = 'Business process of the rule result',
    results.result_kpi AS results.KPI_NAME COMMENT = 'KPI of the rule result',
    results.result_dimension AS results.DIMENSION COMMENT = 'DQ dimension of the rule result',
    results.result_severity AS results.SEVERITY COMMENT = 'Severity of the rule result',
    results.result_check AS results.EXPECTATION_NAME COMMENT = 'Check type of the rule result',
    results.result_passed AS results.IS_SUCCESS COMMENT = 'TRUE when the rule passed',

    kpi_health.kpi AS kpi_health.KPI_NAME COMMENT = 'Business KPI',
    kpi_health.kpi_process AS kpi_health.PROCESS_NAME COMMENT = 'Process of the KPI',
    kpi_health.kpi_domain AS kpi_health.DOMAIN_NAME COMMENT = 'Domain of the KPI',
    kpi_health.kpi_is_regulatory AS kpi_health.IS_REGULATORY COMMENT = 'TRUE for regulatory KPIs',
    kpi_health.kpi_last_checked_at AS kpi_health.LAST_CHECKED_AT COMMENT = 'Last time a rule feeding the KPI ran'
  )
  METRICS (
    impact.amount_at_risk AS SUM(impact.IMPACT_AMOUNT)
      WITH SYNONYMS = ('revenue at risk', 'cost of bad data', 'financial impact', 'money at risk')
      COMMENT = 'Sum of impact amounts. Rules without an impact model have no amount and are not included',
    impact.failed_records AS SUM(impact.FAILED_RECORDS) WITH SYNONYMS = ('error records', 'bad records') COMMENT = 'Failed records',
    impact.impacted_entities AS SUM(impact.IMPACTED_ENTITIES) WITH SYNONYMS = ('affected customers', 'affected records')
      COMMENT = 'Distinct business keys (customers, orders, ...) affected',
    impact.failed_rule_count AS COUNT(impact.RULE_CONFIG_ID) COMMENT = 'Number of failed rule results',
    impact.p1_issue_count AS SUM(IFF(impact.IMPACT_TIER = 'P1', 1, 0)) WITH SYNONYMS = ('critical issues') COMMENT = 'P1 failures',
    impact.avg_impact_score AS AVG(impact.IMPACT_SCORE) COMMENT = 'Average Business Impact Score (0 to 100)',
    impact.max_impact_score AS MAX(impact.IMPACT_SCORE) COMMENT = 'Highest Business Impact Score (0 to 100)',

    results.rules_evaluated AS COUNT(results.RULE_CONFIG_ID) COMMENT = 'Evaluated rule results',
    results.rules_failed AS SUM(IFF(results.IS_SUCCESS, 0, 1)) COMMENT = 'Failed rule results',
    results.pass_rate_pct AS 100 * SUM(IFF(results.IS_SUCCESS, 1, 0)) / NULLIF(COUNT(results.RULE_CONFIG_ID), 0)
      WITH SYNONYMS = ('pass rate', 'dq score', 'quality score') COMMENT = 'Percent of evaluated rules that passed',

    kpi_health.kpi_amount_at_risk AS SUM(kpi_health.AMOUNT_AT_RISK) COMMENT = 'Amount at risk for the KPI from the latest failures',
    kpi_health.kpi_rules_failing AS SUM(kpi_health.RULES_FAILING) COMMENT = 'Rules feeding the KPI that fail in their latest run',
    kpi_health.kpi_pass_rate AS AVG(kpi_health.PASS_RATE) COMMENT = 'Percent of rules feeding the KPI that passed in their latest run'
  )
  COMMENT = 'Business impact of data quality failures: amount at risk, affected KPIs, processes, owners and priority'
  AI_SQL_GENERATION 'Amounts are in the currency column; never add amounts of different currencies, group by currency. For current or open issues filter is_latest_for_rule = TRUE. Rules without an impact model have NULL amounts: say so instead of treating them as zero. Order impact lists by max_impact_score or amount_at_risk descending. Use the results table only for pass rates and counts of evaluated rules.';
