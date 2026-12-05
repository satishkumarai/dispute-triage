-- =============================================================================
-- 08_pipeline_tables.sql
-- Purpose : Phase 3 storage: document stage, intake queue, parsed text,
--           immutable Decision calls, typed flat answers, retry + dead letter,
--           run log. Stream on RAW_DISPUTES_INTAKE.
-- Immutability: PIPELINE holds INSERT (no UPDATE/DELETE) on DECISION_CALLS,
--           DECISION_FLAT, DECISION_DEAD_LETTER, AUDIT.PIPELINE_RUNS.
-- Idempotent: CREATE OR ALTER / IF NOT EXISTS; tags via ALTER (CREATE OR ALTER cannot set tags).
-- Run as  : DSP_DEV_ADMIN_ROLE (documents uploaded by scripts/upload_documents.sh)
-- You should see: 1 stage, 1 stream, 7 tables, no errors.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;

-- Documents: server-side encryption is required by AI_PARSE_DOCUMENT.
CREATE STAGE IF NOT EXISTS DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE') DIRECTORY = (ENABLE = TRUE)
  COMMENT = 'Dispute attachments (receipts, merchant letters, statements, police reports). Read by AI_PARSE_DOCUMENT.';
GRANT READ ON STAGE DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS TO ROLE DSP_DEV_PIPELINE_ROLE;

-- Stream: append-only change feed driving the task graph.
CREATE STREAM IF NOT EXISTS DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE_STREAM
  ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE APPEND_ONLY = TRUE
  COMMENT = 'New intake events. Consumed by T_INGEST into PARSED.INTAKE_QUEUE.';
GRANT SELECT ON STREAM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE_STREAM TO ROLE DSP_DEV_PIPELINE_ROLE;

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE (
  intake_id    STRING        NOT NULL COMMENT 'RAW intake event id.',
  dispute_id     STRING        NOT NULL COMMENT 'Business dispute id.',
  source       STRING        NOT NULL COMMENT 'stream | backfill',
  enqueued_at  TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Queue time.',
  CONSTRAINT pk_intake_queue PRIMARY KEY (intake_id)
) COMMENT = 'Work queue of intake events to parse. Filled from the stream (or backfill); MERGE keeps it unique.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT (
  intake_id        STRING        NOT NULL COMMENT 'RAW intake event id.',
  dispute_id         STRING        NOT NULL COMMENT 'Business dispute id.',
  channel          STRING        NOT NULL COMMENT 'Intake channel.',
  source_kind      STRING        NOT NULL COMMENT 'narrative | transcript | document',
  parse_status     STRING        NOT NULL COMMENT 'OK | EMPTY | PARSE_ERROR | TRANSLATE_ERROR | MASKED_INPUT',
  parse_error      STRING                 COMMENT 'Error text from AI_PARSE_DOCUMENT / AI_TRANSLATE.',
  detected_english BOOLEAN                COMMENT 'Language hint en, or English stopword heuristic matched.',
  translated       BOOLEAN       NOT NULL COMMENT 'AI_TRANSLATE was applied.',
  original_chars   NUMBER(9,0)            COMMENT 'Length of source text before translation.',
  text_en          STRING                 COMMENT 'English text used for Decision (before cap).',
  parser_version   STRING        NOT NULL COMMENT 'Parse logic version.',
  parsed_at        TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Parse time.',
  parse_run_id     STRING                 COMMENT 'SP_PARSE run id (AUDIT.PIPELINE_RUNS).',
  CONSTRAINT pk_dispute_text PRIMARY KEY (intake_id)
) COMMENT = 'Normalized English dispute text: narrative, transcript, or AI_PARSE_DOCUMENT output, AI_TRANSLATE when non-English. Never contains the declared document kind.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS (
  call_id          STRING        NOT NULL COMMENT 'Unique call id.',
  run_id           STRING        NOT NULL COMMENT 'SP_DECIDE run id (AUDIT.PIPELINE_RUNS).',
  dispute_id         STRING        NOT NULL COMMENT 'Business dispute id.',
  intake_id        STRING        NOT NULL COMMENT 'RAW intake event id.',
  input_hash       STRING        NOT NULL COMMENT 'SHA-256 of the exact state sent (after cap). Idempotency key part.',
  rubric_version   STRING        NOT NULL COMMENT 'Rubric version used. Idempotency key part.',
  model            STRING        NOT NULL COMMENT 'Model name. Idempotency key part.',
  call_kind        STRING        NOT NULL COMMENT 'MODEL (AI call made) | SKIPPED (no call, e.g. empty input).',
  input_chars      NUMBER(9,0)            COMMENT 'Characters sent as state.',
  input_truncated  BOOLEAN                COMMENT 'State was cut to rubric max_input_chars.',
  attempt_no       NUMBER(3,0)   NOT NULL COMMENT '1 = first attempt; >1 = retry.',
  response         VARIANT                COMMENT 'Raw Decision response (answers object). Never modified.',
  error            STRING                 COMMENT 'AI_COMPLETE error text or SKIPPED_* reason; NULL on success.',
  called_by_role   STRING        NOT NULL COMMENT 'CURRENT_ROLE() at call time (must be PIPELINE).',
  called_at        TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Call time.'
) COMMENT = 'Immutable log of every Snowflake Decision call. Insert-only; one success per (intake_id, input_hash, rubric_version, model).';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT (
  call_id               STRING        NOT NULL COMMENT 'DECISION_CALLS.call_id.',
  dispute_id            STRING        NOT NULL COMMENT 'Business dispute id.',
  intake_id             STRING        NOT NULL COMMENT 'RAW intake event id.',
  input_hash            STRING        NOT NULL COMMENT 'Copied from call.',
  rubric_version        STRING        NOT NULL COMMENT 'Copied from call.',
  model                 STRING        NOT NULL COMMENT 'Copied from call.',
  call_kind             STRING        NOT NULL COMMENT 'MODEL | SKIPPED.',
  error                 STRING                 COMMENT 'Copied from call; non-NULL routes to needs_human.',
  reason                STRING                 COMMENT 'choice dispute_reason: selected key.',
  reason_p              FLOAT                  COMMENT 'choice: probability of selected key.',
  reason_conf           FLOAT                  COMMENT 'choice: Decision confidence (1 - H/ln n).',
  reason_probs          OBJECT                 COMMENT 'choice: probability per option.',
  complexity_label      NUMBER(1,0)            COMMENT 'score: most probable level mapped to 1-5 (argmax + 1).',
  complexity_expected   FLOAT                  COMMENT 'score: probability-weighted level + 1 (1.0-5.0).',
  complexity_conf       FLOAT                  COMMENT 'score: Decision confidence.',
  complexity_probs      OBJECT                 COMMENT 'score: probability per level, keys "0".."4".',
  fraud_p               FLOAT                  COMMENT 'noul: probability a first-party fraud indicator is present.',
  fraud_conf            FLOAT                  COMMENT 'noul: derived |2p-1| (project convention, not Snowflake).',
  vulnerable_p          FLOAT                  COMMENT 'noul: probability of a vulnerability circumstance.',
  vulnerable_conf       FLOAT                  COMMENT 'noul: derived |2p-1|.',
  document_type         STRING                 COMMENT 'choice: document type seen in the content (no_document when none).',
  document_type_p       FLOAT                  COMMENT 'choice: probability of selected type.',
  document_type_conf    FLOAT                  COMMENT 'choice: Decision confidence.',
  lane                  STRING                 COMMENT 'choice: suggested handling lane (routing decides).',
  lane_p                FLOAT                  COMMENT 'choice: probability of selected lane.',
  lane_conf             FLOAT                  COMMENT 'choice: Decision confidence.',
  lane_probs            OBJECT                 COMMENT 'choice: probability per lane.',
  called_at             TIMESTAMP_LTZ NOT NULL COMMENT 'Call time.',
  flattened_at          TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Flatten time.'
) COMMENT = 'Typed Decision answers, one row per DECISION_CALLS row. Derived without AI calls.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY (
  intake_id        STRING        NOT NULL COMMENT 'RAW intake event id.',
  dispute_id         STRING        NOT NULL COMMENT 'Business dispute id.',
  rubric_version   STRING        NOT NULL COMMENT 'Rubric version being retried.',
  input_hash       STRING        NOT NULL COMMENT 'State hash of the failed attempt.',
  attempts         NUMBER(3,0)   NOT NULL COMMENT 'Attempts so far.',
  next_attempt_at  TIMESTAMP_LTZ NOT NULL COMMENT 'Not retried before this time. Backoff 5*2^n min, capped at 240.',
  last_error       STRING                 COMMENT 'Latest error text.',
  updated_at       TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Last change.',
  CONSTRAINT pk_decision_retry PRIMARY KEY (intake_id, rubric_version)
) COMMENT = 'Pending retries for failed Decision calls (capped exponential backoff). Rows leave on success or move to DEAD_LETTER.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_DEAD_LETTER (
  intake_id        STRING        NOT NULL COMMENT 'RAW intake event id.',
  dispute_id         STRING        NOT NULL COMMENT 'Business dispute id.',
  rubric_version   STRING        NOT NULL COMMENT 'Rubric version.',
  input_hash       STRING        NOT NULL COMMENT 'State hash.',
  attempts         NUMBER(3,0)   NOT NULL COMMENT 'Attempts made.',
  last_error       STRING                 COMMENT 'Final error.',
  dead_at          TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'When retries were exhausted.'
) COMMENT = 'Disputes whose Decision call failed MAX_ATTEMPTS times. Routed to needs_human; investigate per runbook.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (
  run_id      STRING        NOT NULL COMMENT 'Run id.',
  step        STRING        NOT NULL COMMENT 'ENQUEUE | PARSE | DECIDE | FLATTEN',
  status      STRING        NOT NULL COMMENT 'OK | PAUSED | BYPASSED | ERROR',
  rows_in     NUMBER                 COMMENT 'Rows selected for the step.',
  ai_calls    NUMBER                 COMMENT 'AI function invocations made (MODEL calls, parses, translations).',
  errors      NUMBER                 COMMENT 'Rows that ended in error.',
  detail      VARIANT                COMMENT 'Step-specific counters.',
  run_role    STRING        NOT NULL COMMENT 'CURRENT_ROLE().',
  query_tag   STRING                 COMMENT 'QUERY_TAG used, for cost attribution.',
  logged_at   TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Log time.'
) COMMENT = 'Append-only run log for every pipeline step.';

-- Tags (CREATE OR ALTER cannot set them).
ALTER TABLE DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE         SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'derived';
ALTER TABLE DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT           SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'derived';
ALTER TABLE DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT MODIFY COLUMN text_en SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'narrative';
ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS     SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'model_output';
ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT      SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'model_output';
ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY     SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'derived';
ALTER TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_DEAD_LETTER SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'derived';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS         SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';

-- Retry is the only mutable DECISION table for PIPELINE.
GRANT UPDATE, DELETE ON TABLE DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY TO ROLE DSP_DEV_PIPELINE_ROLE;
