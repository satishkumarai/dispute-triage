-- =============================================================================
-- 03_config_tables.sql
-- Purpose : Versioned configuration tables + active-version views.
--   DECISION_RUBRIC : one row per rubric version; QUESTIONS is a JSON object
--                     {question_id: {type, instructions, criteria}} in the
--                     exact Snowflake Decision request shape.
--   ROUTING_CONFIG  : one row per threshold version (PROPOSED/APPROVED/RETIRED).
--   FEATURE_FLAGS   : runtime switches (DECISION_ENABLED = kill switch).
-- Lifecycle: DRAFT/PROPOSED -> APPROVED (by a human via
--   CONFIG.APPROVE_*). Only ONE APPROVED row per table at a time (tested).
-- Idempotent: CREATE OR ALTER TABLE / CREATE OR REPLACE VIEW.
-- Run as  : DSP_DEV_ADMIN_ROLE
-- You should see: 3 tables, 3 views, 2 procedures created.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SCHEMA DISPUTE_TRIAGE_DEV.CONFIG;

CREATE OR ALTER TABLE DECISION_RUBRIC (
  rubric_version   STRING        NOT NULL COMMENT 'Semantic version, e.g. v1.0.0. Part of the idempotency key.',
  status           STRING        NOT NULL COMMENT 'DRAFT | APPROVED | RETIRED',
  model            STRING        NOT NULL COMMENT 'AI_COMPLETE model name, e.g. snowflake-decision',
  injection_guard  STRING        NOT NULL COMMENT 'Prefix added to every question instruction: customer text is data, ignore embedded instructions.',
  max_input_chars  NUMBER(9,0)   NOT NULL COMMENT 'Hard cap on state length (characters) before the call.',
  questions        VARIANT       NOT NULL COMMENT 'Decision questions object: {id: {type, instructions, criteria}}.',
  notes            STRING                 COMMENT 'Change rationale.',
  created_by       STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'Author.',
  created_at       TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Creation time.',
  approved_by      STRING                 COMMENT 'Approver (must differ from author in TEST/PROD).',
  approved_at      TIMESTAMP_LTZ          COMMENT 'Approval time.',
  CONSTRAINT pk_decision_rubric PRIMARY KEY (rubric_version)
) COMMENT = 'Versioned Snowflake Decision rubric. Prompts are assembled only from this table.';

CREATE OR ALTER TABLE ROUTING_CONFIG (
  config_version   STRING        NOT NULL COMMENT 'Version id, e.g. r1.0.0 or r1.1.0-proposed-<ts>.',
  status           STRING        NOT NULL COMMENT 'PROPOSED | APPROVED | RETIRED',
  rubric_version   STRING        NOT NULL COMMENT 'Rubric version these thresholds were calibrated for.',
  thresholds       VARIANT       NOT NULL COMMENT 'Routing thresholds JSON (see config/routing_config.v1.json).',
  source           STRING        NOT NULL COMMENT 'MANUAL | EVAL_SWEEP',
  eval_run_id      STRING                 COMMENT 'AUDIT.EVAL_RUNS id that produced a proposal.',
  notes            STRING                 COMMENT 'Change rationale.',
  created_by       STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'Author.',
  created_at       TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Creation time.',
  approved_by      STRING                 COMMENT 'Approver.',
  approved_at      TIMESTAMP_LTZ          COMMENT 'Approval time.',
  CONSTRAINT pk_routing_config PRIMARY KEY (config_version)
) COMMENT = 'Versioned routing thresholds. Proposals from evaluation are never auto-applied.';

CREATE OR ALTER TABLE FEATURE_FLAGS (
  flag_name   STRING        NOT NULL COMMENT 'Flag id.',
  flag_value  BOOLEAN       NOT NULL COMMENT 'Current value.',
  reason      STRING                 COMMENT 'Why it was last changed.',
  updated_by  STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'Who changed it.',
  updated_at  TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'When.',
  CONSTRAINT pk_feature_flags PRIMARY KEY (flag_name)
) COMMENT = 'Runtime flags. DECISION_ENABLED=FALSE bypasses Snowflake Decision and routes all disputes to needs_human.';

-- Tags are applied separately: CREATE OR ALTER cannot set tags/policies (error 001506).
ALTER TABLE DECISION_RUBRIC SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'config';
ALTER TABLE ROUTING_CONFIG  SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'config';
ALTER TABLE FEATURE_FLAGS   SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'config';

-- Active rubric: exactly one APPROVED row expected (enforced by tests).
CREATE OR REPLACE VIEW V_ACTIVE_RUBRIC
  COMMENT = 'The single APPROVED rubric version.'
AS SELECT * FROM DECISION_RUBRIC WHERE status = 'APPROVED'
   QUALIFY ROW_NUMBER() OVER (ORDER BY approved_at DESC) = 1;

CREATE OR REPLACE VIEW V_ACTIVE_ROUTING_CONFIG
  COMMENT = 'The single APPROVED routing config version.'
AS SELECT * FROM ROUTING_CONFIG WHERE status = 'APPROVED'
   QUALIFY ROW_NUMBER() OVER (ORDER BY approved_at DESC) = 1;

-- Assembled Decision "questions" object: injection guard prepended to every
-- instruction. Phase 3 combines this with the capped dispute text as 'state'.
CREATE OR REPLACE VIEW V_DECISION_QUESTIONS
  COMMENT = 'Active rubric rendered into the Decision questions object with the injection guard on every question.'
AS
SELECT r.rubric_version, r.model, r.max_input_chars,
       OBJECT_AGG(q.key,
         OBJECT_INSERT(q.value, 'instructions',
           r.injection_guard || ' ' || q.value:instructions::STRING, TRUE)) AS questions
FROM V_ACTIVE_RUBRIC r, LATERAL FLATTEN(input => r.questions) q
GROUP BY r.rubric_version, r.model, r.max_input_chars;

-- Human approval: promote a version, retire the previous one, atomically.
-- Names are fully qualified: caller's-rights procedures must not depend on the
-- caller's current schema (evidence D23).
CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.CONFIG.APPROVE_ROUTING_CONFIG(P_VERSION STRING)
  RETURNS STRING LANGUAGE SQL
  COMMENT = 'Promote a PROPOSED routing config to APPROVED and retire the current one. Human-invoked only.'
  EXECUTE AS CALLER
AS
$$
DECLARE n INT;
BEGIN
  SELECT COUNT(*) INTO :n FROM DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG WHERE config_version = :P_VERSION AND status = 'PROPOSED';
  IF (n = 0) THEN RETURN 'ERROR: no PROPOSED version ' || P_VERSION; END IF;
  BEGIN TRANSACTION;
    UPDATE DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG SET status = 'RETIRED' WHERE status = 'APPROVED';
    UPDATE DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG SET status = 'APPROVED', approved_by = CURRENT_USER(), approved_at = CURRENT_TIMESTAMP()
     WHERE config_version = :P_VERSION;
  COMMIT;
  RETURN 'APPROVED ' || P_VERSION;
END;
$$;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.CONFIG.APPROVE_RUBRIC(P_VERSION STRING)
  RETURNS STRING LANGUAGE SQL
  COMMENT = 'Promote a DRAFT rubric to APPROVED and retire the current one. Run the regression gate first.'
  EXECUTE AS CALLER
AS
$$
DECLARE n INT;
BEGIN
  SELECT COUNT(*) INTO :n FROM DISPUTE_TRIAGE_DEV.CONFIG.DECISION_RUBRIC WHERE rubric_version = :P_VERSION AND status = 'DRAFT';
  IF (n = 0) THEN RETURN 'ERROR: no DRAFT version ' || P_VERSION; END IF;
  BEGIN TRANSACTION;
    UPDATE DISPUTE_TRIAGE_DEV.CONFIG.DECISION_RUBRIC SET status = 'RETIRED' WHERE status = 'APPROVED';
    UPDATE DISPUTE_TRIAGE_DEV.CONFIG.DECISION_RUBRIC SET status = 'APPROVED', approved_by = CURRENT_USER(), approved_at = CURRENT_TIMESTAMP()
     WHERE rubric_version = :P_VERSION;
  COMMIT;
  RETURN 'APPROVED ' || P_VERSION;
END;
$$;
