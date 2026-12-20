-- Business-aware DQ (V1.9.2): Cortex Agent that explains how DQ error records affect the business.
-- Tools: Cortex Analyst on SV_DQ_BUSINESS_IMPACT, Cortex Search on CSS_DQ_BUSINESS_GLOSSARY, and two custom procedure
-- tools (SP_AGENT_GET_ERROR_RECORDS, SP_AGENT_EXPLAIN_RULE_IMPACT; procedures/R__sp_business_agent_tools.sql).
-- Deployed by deploy.py --phase ai, after V1__semantic_view.sql and V2__glossary_search.sql.
-- Used by the app page "Ask DQ Agent" (SNOWFLAKE.CORTEX.DATA_AGENT_RUN) and in Snowflake Intelligence.
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE AGENT DQ_BUSINESS_IMPACT_AGENT
  COMMENT = 'Explains the business impact of data quality failures and error records'
  PROFILE = '{"display_name": "DQ Business Impact Agent", "color": "orange"}'
  FROM SPECIFICATION
  $$
  models:
    orchestration: auto

  orchestration:
    budget:
      seconds: 120
      tokens: 32000

  instructions:
    orchestration: >
      Use dq_impact_analyst for any number, ranking, trend or comparison: amount at risk, failed records, affected
      entities, pass rates, P1 issues, KPI health, by domain, process, KPI, owner, dataset or date.
      Use business_glossary for meaning and policy: what a business term, process or KPI is, why a rule matters,
      data contracts, SLAs and policies.
      Use explain_rule_impact when the user names one rule (rule id) or asks why a failure matters, who is affected
      or what is downstream. Use get_error_records when the user wants examples of the bad records of a rule in a run;
      first find the run id and rule id with dq_impact_analyst if the user did not give them.
      For a question like "how do these errors impact the business", combine: the numbers from dq_impact_analyst,
      the rule context from explain_rule_impact, and two or three example records from get_error_records.
    response: >
      Answer for a business audience first, then give technical detail. Lead with the impact: which business process
      and KPI are affected, the amount at risk with its currency, how many records and entities, the priority tier,
      the owner, and the recommended first action. Then list the rules involved with their rule id and run id in
      brackets, for example [rule 80311, run 7]. Never invent amounts: when no impact model is configured, say so and
      suggest configuring one in Business Context. Never show values of masked columns. Keep answers short; use a
      table when you list more than three rules.
    sample_questions:
      - question: "Which data quality issues put the most money at risk this week?"
      - question: "How do the current error records impact Order-to-Cash?"
      - question: "Why does rule 80311 matter, and who should fix it?"
      - question: "Show me examples of the bad records behind the top P1 issue."
      - question: "Which KPIs are unhealthy right now?"

  tools:
    - tool_spec:
        type: "cortex_analyst_text_to_sql"
        name: "dq_impact_analyst"
        description: >
          Answers quantitative questions about data quality business impact: amount at risk, failed records,
          impacted entities, Business Impact Score, P1 to P4 tiers, pass rates and KPI health, by domain, process,
          KPI, owner, dataset, rule and date.
    - tool_spec:
        type: "cortex_search"
        name: "business_glossary"
        description: >
          Searches the business glossary: domains, processes, KPIs, business terms of columns, what goes wrong when a
          rule fails, and policies, data contracts and SLAs.
    - tool_spec:
        type: "generic"
        name: "get_error_records"
        description: >
          Returns up to max_rows example failed records of one rule in one DQ run, with the rule outcome, its business
          impact and why there may be no records. Personal data columns are masked.
        input_schema:
          type: object
          properties:
            run_id:
              type: integer
              description: "Dataset run id (DATASET_RUN_ID)"
            rule_config_id:
              type: integer
              description: "DQ rule id (RULE_CONFIG_ID)"
            max_rows:
              type: integer
              description: "Number of records to return, 1 to 50; default 20"
          required: ["run_id", "rule_config_id"]
    - tool_spec:
        type: "generic"
        name: "explain_rule_impact"
        description: >
          Explains one DQ rule in business terms: what it checks, the dataset, business process, KPI, owner, impact
          model, the latest or given run impact, the last 10 outcomes, downstream objects and missing business context.
        input_schema:
          type: object
          properties:
            rule_config_id:
              type: integer
              description: "DQ rule id (RULE_CONFIG_ID)"
            run_id:
              type: integer
              description: "Optional dataset run id; the latest scored failure is used when omitted"
          required: ["rule_config_id"]

  tool_resources:
    dq_impact_analyst:
      semantic_view: "{{framework_db}}.{{framework_schema}}.SV_DQ_BUSINESS_IMPACT"
      execution_environment:
        type: "warehouse"
        warehouse: "DWHBI_DEVELOPER_WH"
    business_glossary:
      search_service: "{{framework_db}}.{{framework_schema}}.CSS_DQ_BUSINESS_GLOSSARY"
      max_results: 5
      id_column: "DOC_KEY"
      title_column: "TITLE"
    get_error_records:
      type: "procedure"
      identifier: "{{framework_db}}.{{framework_schema}}.SP_AGENT_GET_ERROR_RECORDS"
      execution_environment:
        type: "warehouse"
        warehouse: "DWHBI_DEVELOPER_WH"
    explain_rule_impact:
      type: "procedure"
      identifier: "{{framework_db}}.{{framework_schema}}.SP_AGENT_EXPLAIN_RULE_IMPACT"
      execution_environment:
        type: "warehouse"
        warehouse: "DWHBI_DEVELOPER_WH"
  $$;

-- Early-access users (role created by infra/V0.0.0__platform_setup.sql) use the agent in Snowflake Intelligence.
-- Tools run with the caller's role: Analyst needs SELECT on the semantic view and its views; the two procedure
-- tools run with owner rights, so no grant on DQ_ERRORS is needed.
GRANT USAGE ON AGENT DQ_BUSINESS_IMPACT_AGENT TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON SEMANTIC VIEW SV_DQ_BUSINESS_IMPACT TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON VIEW VW_DQ_BUSINESS_IMPACT TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON VIEW VW_DQ_RULE_RESULTS_BUSINESS TO ROLE DQ_APP_EARLY_ACCESS;
GRANT SELECT ON VIEW VW_DQ_KPI_HEALTH TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON CORTEX SEARCH SERVICE CSS_DQ_BUSINESS_GLOSSARY TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON PROCEDURE SP_AGENT_GET_ERROR_RECORDS(NUMBER, NUMBER, NUMBER) TO ROLE DQ_APP_EARLY_ACCESS;
GRANT USAGE ON PROCEDURE SP_AGENT_EXPLAIN_RULE_IMPACT(NUMBER, NUMBER) TO ROLE DQ_APP_EARLY_ACCESS;
