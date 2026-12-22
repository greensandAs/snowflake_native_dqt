-- Business-aware DQ (V1.9.2): end-to-end test of business context, impact scoring, agent tools and the agent,
-- on dataset 8031 (RI_ORDERS -> RI_CUSTOMER) from demo/10.
-- Prerequisites: deploy.py --phase tables, procedures (V1.9.2 and the new procedures), demo/10 steps 0-4 run
-- (rules 80311 and 80312 fail, 80313 passes, 80314 inactive). Step 6 also needs deploy.py --phase ai.
-- Run step by step and compare with the "Expect" comments. Re-runnable: step 0 resets what this script creates.
-- Co-authored with CoCo

USE ROLE DWHBI_DEVELOPER;
USE WAREHOUSE DWHBI_DEVELOPER_WH;
USE SCHEMA DQ_FRAMEWORK.METADATA;

-- ── 0. Reset ─────────────────────────────────────────────────────────────────────────────────
DELETE FROM DQ_BUSINESS_IMPACT_RESULTS WHERE DATASET_ID = 8031;
DELETE FROM DQ_BUSINESS_RUN_NARRATIVE  WHERE DATASET_RUN_ID IN (SELECT DATASET_RUN_ID FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8031);
DELETE FROM DQ_RULE_BUSINESS_IMPACT    WHERE RULE_CONFIG_ID BETWEEN 80311 AND 80319;
DELETE FROM DQ_COLUMN_BUSINESS_MAP     WHERE DATASET_ID = 8031;
DELETE FROM DQ_DATASET_BUSINESS_MAP    WHERE DATASET_ID = 8031;
DELETE FROM DQ_BUSINESS_CONTEXT_SUGGESTIONS WHERE DATASET_ID = 8031;
DELETE FROM DQ_BUSINESS_KPI      WHERE KPI_NAME = 'Billed revenue (demo)';
DELETE FROM DQ_BUSINESS_PROCESS  WHERE PROCESS_NAME = 'Order-to-Cash (demo)';
DELETE FROM DQ_BUSINESS_DOMAIN   WHERE DOMAIN_NAME = 'Finance (demo)';
DELETE FROM DQ_BUSINESS_DOCS     WHERE TITLE = 'Billing data contract (demo)';

-- ── 1. Business context ──────────────────────────────────────────────────────────────────────
INSERT INTO DQ_BUSINESS_DOMAIN (DOMAIN_NAME, DESCRIPTION, OWNER_NAME, OWNER_EMAIL)
VALUES ('Finance (demo)', 'Revenue, billing and receivables', 'Finance Ops', 'finance-ops@example.com');
INSERT INTO DQ_BUSINESS_PROCESS (DOMAIN_ID, PROCESS_NAME, DESCRIPTION, CRITICALITY, SLA_DESCRIPTION)
SELECT DOMAIN_ID, 'Order-to-Cash (demo)', 'Orders are invoiced to the customer account and collected', 5,
       'Every order invoiced within 24 hours'
FROM DQ_BUSINESS_DOMAIN WHERE DOMAIN_NAME = 'Finance (demo)';
INSERT INTO DQ_BUSINESS_KPI (PROCESS_ID, KPI_NAME, DESCRIPTION, CONSUMERS, IS_REGULATORY)
SELECT PROCESS_ID, 'Billed revenue (demo)', 'Revenue invoiced in the period', 'CFO dashboard, month-end close', FALSE
FROM DQ_BUSINESS_PROCESS WHERE PROCESS_NAME = 'Order-to-Cash (demo)';
INSERT INTO DQ_DATASET_BUSINESS_MAP (DATASET_ID, PROCESS_ID, KPI_ID, BUSINESS_ENTITY, DOWNSTREAM_CONSUMERS, IS_PRIMARY)
SELECT 8031, p.PROCESS_ID, k.KPI_ID, 'Order', 'Billing run, finance mart', TRUE
FROM DQ_BUSINESS_PROCESS p JOIN DQ_BUSINESS_KPI k ON k.PROCESS_ID = p.PROCESS_ID
WHERE p.PROCESS_NAME = 'Order-to-Cash (demo)';
INSERT INTO DQ_COLUMN_BUSINESS_MAP (DATASET_ID, COLUMN_NAME, BUSINESS_TERM, DEFINITION, IS_CDE, IS_PII, IS_VALUE_COLUMN) VALUES
    (8031, 'CUSTOMER_ID', 'Bill-to customer', 'Customer account the order is invoiced to', TRUE, FALSE, FALSE),
    (8031, 'AMOUNT', 'Order value', 'Net order amount in USD', TRUE, FALSE, TRUE);
-- 80311 (orphan customer): the order value cannot be invoiced -> SUM_OF_COLUMN (value column AMOUNT from the column map)
-- 80312 (customer not current): manual re-assignment by billing, 25 USD per order -> FIXED_PER_RECORD
INSERT INTO DQ_RULE_BUSINESS_IMPACT (RULE_CONFIG_ID, IMPACT_TYPE, IMPACT_MODEL, COST_PER_RECORD, CONSEQUENCE_TEXT, RECOMMENDED_ACTION) VALUES
    (80311, 'REVENUE', 'SUM_OF_COLUMN', NULL, 'Orders whose customer does not exist cannot be invoiced, so their value is not billed.',
     'Create or merge the missing customer accounts in the customer master, then re-run billing.'),
    (80312, 'COST', 'FIXED_PER_RECORD', 25, 'Orders on a closed customer account are rejected by billing and re-assigned by hand.',
     'Move the orders to the current account of the customer.');
INSERT INTO DQ_BUSINESS_DOCS (TITLE, DOC_TYPE, DOMAIN_ID, CONTENT)
SELECT 'Billing data contract (demo)', 'DATA_CONTRACT', DOMAIN_ID,
       'Every order must reference an existing, current customer account. Orders that fail are held from billing until fixed.'
FROM DQ_BUSINESS_DOMAIN WHERE DOMAIN_NAME = 'Finance (demo)';

-- ── 2. Run: failed rules are scored at the end of the run ────────────────────────────────────
CALL EXECUTE_DQ_RULES_MASTER(8031, 2);
-- Expect: 300
SET RUN_ID = (SELECT MAX(DATASET_RUN_ID) FROM DQ_DATASET_RUN_LOG WHERE DATASET_ID = 8031);
SELECT STATUS, LOG_MESSAGE FROM DQ_RULE_AUDIT_LOG WHERE DATASET_RUN_ID = $RUN_ID AND STEP_NAME = 'BUSINESS_IMPACT';
-- Expect: COMPLETED, "Business impact scored: {... "scored": 2, "amount_at_risk": 205 ...}"

SELECT RULE_CONFIG_ID, PROCESS_NAME, KPI_NAME, IMPACT_TYPE, IMPACT_MODEL, FAILED_RECORDS, CAPTURED_RECORDS,
       IMPACTED_ENTITIES, IMPACT_AMOUNT, CURRENCY, AMOUNT_BASIS, IMPACT_SCORE, IMPACT_TIER, OWNER_NAME, STATUS
FROM VW_DQ_BUSINESS_IMPACT WHERE DATASET_RUN_ID = $RUN_ID ORDER BY RULE_CONFIG_ID;
-- Expect (both HIGH severity, criticality 5, >= 10 % failing, CDE column, KPI not regulatory -> score about 91, P1):
--   80311  Order-to-Cash (demo)  Billed revenue (demo)  REVENUE  SUM_OF_COLUMN     2  2  2  130.00  USD  CAPTURED_ROWS  ~91  P1  Finance Ops  SCORED
--   80312  Order-to-Cash (demo)  Billed revenue (demo)  COST     FIXED_PER_RECORD  3  3  3   75.00  USD  PER_RECORD     ~91  P1  Finance Ops  SCORED
-- (130 = orders 6 and 7, amounts 60 + 70. 80313 passed and is not scored.)

SELECT KPI_NAME, RULES_CHECKED, RULES_FAILING, PASS_RATE, AMOUNT_AT_RISK FROM VW_DQ_KPI_HEALTH WHERE KPI_NAME = 'Billed revenue (demo)';
-- Expect: 3 rules checked (80311-80313), 2 failing, pass rate 33.3, amount at risk 205.00

-- ── 3. Re-scoring applies a changed impact model to an earlier run ───────────────────────────
UPDATE DQ_BUSINESS_KPI SET IS_REGULATORY = TRUE, REGULATION = 'SOX' WHERE KPI_NAME = 'Billed revenue (demo)';
UPDATE DQ_RULE_BUSINESS_IMPACT SET COST_PER_RECORD = 40 WHERE RULE_CONFIG_ID = 80312;
CALL SP_SCORE_BUSINESS_IMPACT($RUN_ID);
-- Expect: {"scored": 2, "amount_at_risk": 250, "tiers": {"P1": 2, ...}, "max_score": 100, ...}
SELECT RULE_CONFIG_ID, IMPACT_AMOUNT, IMPACT_SCORE, SCORE_FACTORS:regulatory_multiplier AS MULT
FROM DQ_BUSINESS_IMPACT_RESULTS WHERE DATASET_RUN_ID = $RUN_ID ORDER BY 1;
-- Expect: 80311 130.00 100.0 1.2; 80312 120.00 100.0 1.2 (rows replaced, not duplicated)
UPDATE DQ_BUSINESS_KPI SET IS_REGULATORY = FALSE, REGULATION = NULL WHERE KPI_NAME = 'Billed revenue (demo)';
UPDATE DQ_RULE_BUSINESS_IMPACT SET COST_PER_RECORD = 25 WHERE RULE_CONFIG_ID = 80312;
CALL SP_SCORE_BUSINESS_IMPACT($RUN_ID);

-- ── 4. Agent tools ───────────────────────────────────────────────────────────────────────────
CALL SP_AGENT_GET_ERROR_RECORDS($RUN_ID, 80311, 10);
-- Expect: captured_records 2, records for ORDER_ID 6 (CUSTOMER_ID 99, AMOUNT 60) and 7 (98, 70), business_impact with
--         IMPACT_AMOUNT 130, masked_columns []
UPDATE DQ_COLUMN_BUSINESS_MAP SET IS_PII = TRUE WHERE DATASET_ID = 8031 AND COLUMN_NAME = 'CUSTOMER_ID';
CALL SP_AGENT_GET_ERROR_RECORDS($RUN_ID, 80311, 10);
-- Expect: CUSTOMER_ID is "***MASKED***" in both records; masked_columns ["CUSTOMER_ID"]
UPDATE DQ_COLUMN_BUSINESS_MAP SET IS_PII = FALSE WHERE DATASET_ID = 8031 AND COLUMN_NAME = 'CUSTOMER_ID';
CALL SP_AGENT_GET_ERROR_RECORDS($RUN_ID, 80313, 10);
-- Expect: 80313 passed only via mostly 0.7, so its 2 captured rows (orders 6, 7) are returned with note null.
--         The "rule passed" note appears only for a passing rule with no captured rows.
CALL SP_AGENT_EXPLAIN_RULE_IMPACT(80312);
-- Expect: business_context Order-to-Cash (demo) / Finance Ops, impact_model FIXED_PER_RECORD 25, impact_result for the
--         latest run, recent_outcomes, gaps []; downstream_objects or a lineage_note (Enterprise Edition only)

-- ── 5. AI suggestions and run briefing (AI credits) ──────────────────────────────────────────
CALL SP_SUGGEST_BUSINESS_CONTEXT(8031);
-- Expect: {"status": "OK", "columns": 3, "rules": 3 or 4, ...}
SELECT TARGET_TYPE, TARGET_KEY, SUGGESTION FROM DQ_BUSINESS_CONTEXT_SUGGESTIONS WHERE DATASET_ID = 8031 AND STATUS = 'PENDING';
-- Expect: AMOUNT suggested as value column; rule consequences in business language; only known columns and rule ids
CALL SP_SCORE_BUSINESS_IMPACT($RUN_ID, TRUE);
SELECT NARRATIVE FROM DQ_BUSINESS_RUN_NARRATIVE WHERE DATASET_RUN_ID = $RUN_ID;
-- Expect: a short briefing naming Order-to-Cash, 205 USD, Finance Ops and [rule 80311] / [rule 80312]

-- ── 6. Agent (after deploy.py --phase ai; the search service may need up to its 1 hour target lag) ──
SELECT TRY_PARSE_JSON(SNOWFLAKE.CORTEX.DATA_AGENT_RUN('DQ_FRAMEWORK.METADATA.DQ_BUSINESS_IMPACT_AGENT',
    $${"messages": [{"role": "user", "content": [{"type": "text",
       "text": "How do the current error records of RI_ORDERS impact the business? Show two examples."}]}], "stream": false}$$)) AS RESP;
-- Expect: an answer that names Order-to-Cash (demo), 205 USD at risk, Finance Ops, rules 80311 / 80312 with the run id,
--         and orders 6 and 7 as examples (tool calls to dq_impact_analyst, explain_rule_impact, get_error_records)
SELECT TRY_PARSE_JSON(SNOWFLAKE.CORTEX.DATA_AGENT_RUN('DQ_FRAMEWORK.METADATA.DQ_BUSINESS_IMPACT_AGENT',
    $${"messages": [{"role": "user", "content": [{"type": "text",
       "text": "What does our billing data contract say about orders without a customer?"}]}], "stream": false}$$)) AS RESP;
-- Expect: cites "Billing data contract (demo)" from business_glossary
