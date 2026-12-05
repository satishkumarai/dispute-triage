-- =============================================================================
-- sql/ops/reprocess_documents.sql   (operational; NOT run by deploy.sh)
-- Purpose : Re-parse disputes whose source document changed (e.g. a corrected
--           PDF revision). Deletes their PARSED.DISPUTE_TEXT rows so SP_PARSE
--           picks them up again, and logs the action in AUDIT.PIPELINE_RUNS.
--           DECISION_CALLS / DECISION_FLAT are NOT touched: the old calls stay
--           as immutable history. The new text has a new input_hash, so
--           SP_DECIDE makes one new call; routing uses the call whose
--           input_hash matches the current text.
-- Usage   : set the id list below, run as DSP_DEV_ADMIN_ROLE, then run the
--           next batch (scripts/run_batch.py).
-- 2026-12-05: 16 bank statements, generator DOC_REVISION 2 (docs/evidence_log.md D13).
-- You should see: one OBJECT with deleted = number of already-parsed ids.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_REPROCESS_DOCUMENTS(P_DISPUTE_IDS ARRAY, P_REASON STRING)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Admin-only: delete DISPUTE_TEXT for document disputes so they are re-parsed; logs reason. Never touches Decision output.'
  EXECUTE AS CALLER
AS
$$
DECLARE run_id STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  IF (CURRENT_ROLE() <> 'DSP_DEV_ADMIN_ROLE') THEN
    RETURN OBJECT_CONSTRUCT('status', 'REFUSED', 'reason', 'admin only');
  END IF;
  IF (P_REASON IS NULL OR TRIM(P_REASON) = '') THEN
    RETURN OBJECT_CONSTRUCT('status', 'ERROR', 'reason', 'P_REASON is required');
  END IF;
  DELETE FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT
   WHERE source_kind = 'document' AND ARRAY_CONTAINS(dispute_id::VARIANT, :P_DISPUTE_IDS);
  n := SQLROWCOUNT;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, detail, run_role)
  SELECT :run_id, 'REPROCESS', 'OK', :n, 0, 0,
         OBJECT_CONSTRUCT('reason', :P_REASON, 'requested', ARRAY_SIZE(:P_DISPUTE_IDS), 'deleted_text_rows', :n), CURRENT_ROLE();
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'status', 'OK', 'deleted', n);
END;
$$;

CALL DISPUTE_TRIAGE_DEV.PARSED.SP_REPROCESS_DOCUMENTS(
  ['DSP-DEV-00263','DSP-DEV-00265','DSP-DEV-00274','DSP-DEV-00275','DSP-DEV-00280','DSP-DEV-00285',
   'DSP-DEV-00294','DSP-DEV-00306','DSP-DEV-00308','DSP-DEV-00318','DSP-DEV-00321','DSP-DEV-00322',
   'DSP-DEV-00327','DSP-DEV-00474','DSP-DEV-00476','DSP-DEV-00479'],
  'generator DOC_REVISION 2: bank statements used a date independent of the customer text (unintended fraud indicator c)');
