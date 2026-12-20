-- Business-aware DQ (V1.9.2): Cortex Search service over the business glossary (VW_DQ_BUSINESS_GLOSSARY):
-- domains, processes, KPIs, business terms of columns, rule consequences and the documents in DQ_BUSINESS_DOCS.
-- Deployed by deploy.py --phase ai. Not part of the Native App build.
-- Co-authored with CoCo
USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

CREATE OR REPLACE CORTEX SEARCH SERVICE CSS_DQ_BUSINESS_GLOSSARY
  ON CONTENT
  ATTRIBUTES DOC_TYPE, DOMAIN_NAME, PROCESS_NAME, DATASET_NAME
  WAREHOUSE = DWHBI_DEVELOPER_WH
  TARGET_LAG = '1 hour'
  COMMENT = 'Business glossary for the DQ business impact agent'
AS
SELECT DOC_KEY, DOC_TYPE, TITLE, CONTENT, DOMAIN_NAME, PROCESS_NAME, DATASET_NAME, RULE_CONFIG_ID
FROM {{framework_db}}.{{framework_schema}}.VW_DQ_BUSINESS_GLOSSARY
WHERE CONTENT IS NOT NULL;
