-- Schema drift follow-up (V1.9.1): alert de-duplication and auto-accept of INFO-only drift. Additive and idempotent.
--   DQ_SCHEMA_DRIFT_LOG.ALERTED_AT       set when a change was emailed; scheduled runs and the daily scan only email
--                                        changes with ALERTED_AT NULL, so a persistent drift is reported once
--   DQ_DATASET.AUTO_ACCEPT_INFO_DRIFT    NULL/TRUE = when a run or scan finds only INFO changes, the live schema becomes
--                                        the baseline and the changes are closed as ACCEPTED by AUTO_INFO

USE DATABASE {{framework_db}};
USE SCHEMA {{framework_schema}};

ALTER TABLE DQ_SCHEMA_DRIFT_LOG ADD COLUMN IF NOT EXISTS ALERTED_AT TIMESTAMP_NTZ(9);

ALTER TABLE DQ_DATASET ADD COLUMN IF NOT EXISTS AUTO_ACCEPT_INFO_DRIFT BOOLEAN;
