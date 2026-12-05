-- =============================================================================
-- 10_tasks.sql
-- Purpose : Task graph, owned by DSP_DEV_PIPELINE_ROLE, created SUSPENDED.
--   T_ENQUEUE (root, 5 min, only when the stream has data)
--     -> T_PARSE -> T_DECIDE -> T_FLATTEN
--   T_RETRY_SWEEP (hourly, standalone): retries due failures and flattens.
--   Resuming is a separate, approved step (scripts/resume_tasks.sql).
-- Idempotent: CREATE OR ALTER TASK; ownership grant is a no-op when held.
-- Run as  : DSP_DEV_ADMIN_ROLE
-- Approved run protocol: batches run through procedures (scripts/run_batch.py),
--           not tasks. Tasks stay suspended until a separate approval.
-- You should see: 5 tasks, state = suspended, owner = DSP_DEV_PIPELINE_ROLE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SCHEMA DISPUTE_TRIAGE_DEV.PARSED;

CREATE OR ALTER TASK T_ENQUEUE
  WAREHOUSE = DSP_DEV_WH SCHEDULE = '5 MINUTE'
  COMMENT = 'Root: move new intake from RAW_DISPUTES_INTAKE_STREAM to INTAKE_QUEUE. Skipped when the stream is empty.'
  WHEN SYSTEM$STREAM_HAS_DATA('DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE_STREAM')
  AS CALL DISPUTE_TRIAGE_DEV.PARSED.SP_ENQUEUE();

CREATE OR ALTER TASK T_PARSE
  WAREHOUSE = DSP_DEV_WH
  COMMENT = 'Parse documents and translate non-English text (max 200 rows per run).'
  AFTER T_ENQUEUE
  AS CALL DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(200);

CREATE OR ALTER TASK T_DECIDE
  WAREHOUSE = DSP_DEV_WH
  COMMENT = 'One snowflake-decision call per new (input_hash, rubric_version); max 200 per run, 5 attempts before dead letter.'
  AFTER T_PARSE
  AS CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(200, 5);

CREATE OR ALTER TASK T_FLATTEN
  WAREHOUSE = DSP_DEV_WH
  COMMENT = 'Type new Decision responses into DECISION_FLAT.'
  AFTER T_DECIDE
  AS CALL DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN();

CREATE OR ALTER TASK T_RETRY_SWEEP
  WAREHOUSE = DSP_DEV_WH SCHEDULE = '60 MINUTE'
  COMMENT = 'Hourly: retry due Decision failures (backoff in DECISION_RETRY) and flatten. Not part of the stream graph.'
  AS
  EXECUTE IMMEDIATE $$
  BEGIN
    CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(200, 5);
    CALL DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN();
  END;
  $$;

-- Tasks run as their owner: PIPELINE -> clear narratives, refused otherwise.
GRANT OWNERSHIP ON TASK T_FLATTEN     TO ROLE DSP_DEV_PIPELINE_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON TASK T_DECIDE      TO ROLE DSP_DEV_PIPELINE_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON TASK T_PARSE       TO ROLE DSP_DEV_PIPELINE_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON TASK T_ENQUEUE     TO ROLE DSP_DEV_PIPELINE_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON TASK T_RETRY_SWEEP TO ROLE DSP_DEV_PIPELINE_ROLE COPY CURRENT GRANTS;
