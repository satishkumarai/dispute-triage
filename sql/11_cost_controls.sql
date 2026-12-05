-- =============================================================================
-- 11_cost_controls.sql
-- Purpose : DEV cost controls, approved 2026-12-05.
--   * DSP_DEV_WH (XS, 60 s auto-suspend, initially suspended) guarded by
--     resource monitor DSP_DEV_RM: NOTIFY 50% / 75%, SUSPEND 100% (lets
--     running statements finish; no SUSPEND_IMMEDIATE).
--     The monitor caps WAREHOUSE credits only. It does NOT cap Cortex AI
--     function spend; that is the AI ceiling guard (scripts/run_batch.py +
--     CONFIG.SET_FLAG -> DECISION_ENABLED = FALSE).
--   * AUDIT.FLAG_CHANGES + CONFIG.SET_FLAG: every flag flip is logged with
--     who, why and the source (human / spend_guard).
-- Re-check before creating: SHOW RESOURCE MONITORS (2026-12-05: only the
--           insurance project's monitor exists; this adds a separate one).
-- Idempotent: IF NOT EXISTS + ALTER; CREATE OR ALTER TABLE; CREATE OR REPLACE PROCEDURE.
-- Run as  : ACCOUNTADMIN (monitor), then DSP_DEV_ADMIN_ROLE.
-- You should see: monitor DSP_DEV_RM on DSP_DEV_WH; 1 table, 1 procedure.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
CREATE RESOURCE MONITOR IF NOT EXISTS DSP_DEV_RM
  WITH CREDIT_QUOTA = 20 FREQUENCY = MONTHLY START_TIMESTAMP = IMMEDIATELY
  TRIGGERS ON 50 PERCENT DO NOTIFY
           ON 75 PERCENT DO NOTIFY
           ON 100 PERCENT DO SUSPEND;
ALTER RESOURCE MONITOR DSP_DEV_RM SET CREDIT_QUOTA = 20
  TRIGGERS ON 50 PERCENT DO NOTIFY
           ON 75 PERCENT DO NOTIFY
           ON 100 PERCENT DO SUSPEND;

CREATE WAREHOUSE IF NOT EXISTS DSP_DEV_WH
  WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60 AUTO_RESUME = TRUE INITIALLY_SUSPENDED = TRUE
  COMMENT = 'Dispute triage DEV pipeline compute. Guarded by DSP_DEV_RM (warehouse credits only, not AI spend).';
ALTER WAREHOUSE DSP_DEV_WH SET RESOURCE_MONITOR = DSP_DEV_RM AUTO_SUSPEND = 60;
GRANT USAGE ON WAREHOUSE DSP_DEV_WH TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USAGE ON WAREHOUSE DSP_DEV_WH TO ROLE DSP_DEV_ADMIN_ROLE;
GRANT USAGE ON WAREHOUSE DSP_DEV_WH TO ROLE DSP_DEV_ANALYST_ROLE;  -- dashboards + overrides on monitored compute
GRANT USAGE ON WAREHOUSE DSP_DEV_WH TO ROLE DSP_DEV_AUDITOR_ROLE;

USE ROLE DSP_DEV_ADMIN_ROLE;
CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.FLAG_CHANGES (
  change_id   STRING        NOT NULL DEFAULT UUID_STRING() COMMENT 'Change id.',
  flag_name   STRING        NOT NULL COMMENT 'Flag changed.',
  old_value   BOOLEAN                COMMENT 'Value before.',
  new_value   BOOLEAN       NOT NULL COMMENT 'Value after.',
  reason      STRING        NOT NULL COMMENT 'Why (required).',
  source      STRING        NOT NULL COMMENT 'human | spend_guard | test',
  changed_by  STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'User.',
  changed_role STRING       NOT NULL DEFAULT CURRENT_ROLE() COMMENT 'Role.',
  changed_at  TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'When.'
) COMMENT = 'Append-only history of FEATURE_FLAGS changes made through CONFIG.SET_FLAG.';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.FLAG_CHANGES SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.CONFIG.SET_FLAG(P_FLAG STRING, P_VALUE BOOLEAN, P_REASON STRING, P_SOURCE STRING)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Set a feature flag and log old/new value, reason, source, user and role to AUDIT.FLAG_CHANGES atomically.'
  EXECUTE AS CALLER
AS
$$
DECLARE old_v BOOLEAN;
BEGIN
  IF (P_REASON IS NULL OR TRIM(P_REASON) = '') THEN RETURN OBJECT_CONSTRUCT('status', 'ERROR', 'reason', 'P_REASON is required'); END IF;
  SELECT MAX(flag_value) INTO :old_v FROM DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS WHERE flag_name = :P_FLAG;
  BEGIN TRANSACTION;
    UPDATE DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS
       SET flag_value = :P_VALUE, reason = :P_REASON, updated_by = CURRENT_USER(), updated_at = CURRENT_TIMESTAMP()
     WHERE flag_name = :P_FLAG;
    INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.FLAG_CHANGES (flag_name, old_value, new_value, reason, source)
    VALUES (:P_FLAG, :old_v, :P_VALUE, :P_REASON, :P_SOURCE);
  COMMIT;
  RETURN OBJECT_CONSTRUCT('status', 'OK', 'flag', P_FLAG, 'old', old_v, 'new', P_VALUE);
END;
$$;
