-- =============================================================================
-- 09_pipeline_procs.sql
-- Purpose : Pipeline steps as caller's-rights procedures, called by tasks
--           owned by DSP_DEV_PIPELINE_ROLE (so CURRENT_ROLE() = PIPELINE and
--           masking v2 yields clear narratives; any other role gets hashes,
--           and SP_PARSE / SP_DECIDE refuse to run).
--   SP_ENQUEUE   stream -> PARSED.INTAKE_QUEUE (no AI)
--   SP_BACKFILL  RAW rows by dispute_id -> queue (no AI; for existing rows/smoke)
--   SP_PARSE     queue -> PARSED.DISPUTE_TEXT (AI_PARSE_DOCUMENT, AI_TRANSLATE)
--   SP_DECIDE    DISPUTE_TEXT -> DECISION_CALLS (snowflake-decision), retry, DLQ
--   SP_FLATTEN   DECISION_CALLS -> DECISION_FLAT (no AI)
-- Idempotency: every step selects only work without a persisted result for the
--   same key, so re-running makes zero AI calls.
-- No temporary tables: PIPELINE has no CREATE TABLE privilege, and each AI
--   result is persisted by the same INSERT ... SELECT that produced it.
-- Idempotent DDL: CREATE OR REPLACE PROCEDURE (stateless code objects).
-- Run as  : DSP_DEV_ADMIN_ROLE
-- You should see: 5 procedures created.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_ENQUEUE()
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Consume RAW_DISPUTES_INTAKE_STREAM into PARSED.INTAKE_QUEUE. No AI calls.'
  EXECUTE AS CALLER
AS
$$
DECLARE run_id STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  MERGE INTO DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q
  USING (SELECT intake_id, dispute_id FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE_STREAM) s
  ON q.intake_id = s.intake_id
  WHEN NOT MATCHED THEN INSERT (intake_id, dispute_id, source) VALUES (s.intake_id, s.dispute_id, 'stream');
  n := SQLROWCOUNT;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
  VALUES (:run_id, 'ENQUEUE', 'OK', :n, 0, 0, CURRENT_ROLE());
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'enqueued', n);
END;
$$;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_BACKFILL(P_DISPUTE_IDS ARRAY)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Enqueue existing RAW rows (rows that predate the stream) by dispute_id. NULL = all. No AI calls.'
  EXECUTE AS CALLER
AS
$$
DECLARE run_id STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  MERGE INTO DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q
  USING (SELECT intake_id, dispute_id FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE
          WHERE :P_DISPUTE_IDS IS NULL OR ARRAY_CONTAINS(dispute_id::VARIANT, :P_DISPUTE_IDS)) s
  ON q.intake_id = s.intake_id
  WHEN NOT MATCHED THEN INSERT (intake_id, dispute_id, source) VALUES (s.intake_id, s.dispute_id, 'backfill');
  n := SQLROWCOUNT;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
  VALUES (:run_id, 'ENQUEUE', 'OK', :n, 0, 0, CURRENT_ROLE());
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'enqueued', n);
END;
$$;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(P_LIMIT NUMBER)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Parse documents (AI_PARSE_DOCUMENT OCR) and translate non-English text (AI_TRANSLATE) for queued intake without a DISPUTE_TEXT row.'
  EXECUTE AS CALLER
AS
$$
DECLARE
  run_id STRING DEFAULT UUID_STRING();
  v_enabled BOOLEAN; v_paused BOOLEAN;
  n_in INT; n_doc INT; n_tr INT; n_err INT;
BEGIN
  IF (CURRENT_ROLE() <> 'DSP_DEV_PIPELINE_ROLE') THEN
    RETURN OBJECT_CONSTRUCT('status', 'REFUSED', 'reason', 'run as DSP_DEV_PIPELINE_ROLE; other roles read masked narratives');
  END IF;
  -- Breaker: DECISION_ENABLED = FALSE (or PIPELINE_PAUSED) also stops parse/translate AI spend.
  SELECT COALESCE(MAX(IFF(flag_name = 'DECISION_ENABLED', flag_value, NULL)), FALSE),
         COALESCE(MAX(IFF(flag_name = 'PIPELINE_PAUSED', flag_value, NULL)), TRUE)
    INTO :v_enabled, :v_paused FROM DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS;
  IF (v_paused OR NOT v_enabled) THEN
    INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
    VALUES (:run_id, 'PARSE', IFF(:v_paused, 'PAUSED', 'BYPASSED'), 0, 0, 0, CURRENT_ROLE());
    RETURN OBJECT_CONSTRUCT('run_id', run_id, 'status', IFF(v_paused, 'PAUSED', 'BYPASSED'), 'documents_parsed', 0, 'translations', 0);
  END IF;
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = ''dsp:parse:' || run_id || '''';

  INSERT INTO DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT
    (intake_id, dispute_id, channel, source_kind, parse_status, parse_error, detected_english, translated,
     original_chars, text_en, parser_version, parse_run_id)
  WITH batch AS (
    SELECT q.intake_id, q.dispute_id, r.channel, r.language_hint, r.narrative, r.document_path,
           STARTSWITH(COALESCE(r.narrative, ''), '***MASKED***') OR STARTSWITH(COALESCE(r.narrative, ''), 'HASH:') AS masked
    FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q
    JOIN DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE r ON r.intake_id = q.intake_id
    WHERE NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT t WHERE t.intake_id = q.intake_id)
    ORDER BY q.enqueued_at, q.intake_id
    LIMIT :P_LIMIT),
  -- AI call 1: documents only.
  docs AS (
    SELECT intake_id, AI_PARSE_DOCUMENT(TO_FILE('@DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS', document_path), {'mode': 'OCR'}) AS d
    FROM batch WHERE document_path IS NOT NULL AND NOT masked),
  src AS (
    SELECT b.intake_id, b.dispute_id, b.channel, b.language_hint, b.masked,
           IFF(b.document_path IS NOT NULL, 'document', IFF(b.channel = 'call_transcript', 'transcript', 'narrative')) AS source_kind,
           d.d AS doc,
           IFF(b.document_path IS NOT NULL, d.d:content::STRING || CHR(10) || COALESCE(b.narrative, ''), b.narrative) AS src
    FROM batch b LEFT JOIN docs d ON d.intake_id = b.intake_id),
  lang AS (
    SELECT s.*,
           COALESCE(LENGTH(REGEXP_REPLACE(COALESCE(src, ''), '[[:punct:][:space:]]', '')), 0) < 2 AS is_empty,
           COALESCE(language_hint = 'en', FALSE)
             OR (language_hint IS NULL AND REGEXP_COUNT(LOWER(COALESCE(src, '')), '\\b(the|and|was|my|is|it|of|to|in|on)\\b') >= 3) AS is_english
    FROM src s),
  -- AI call 2: translation only for non-empty, non-English, unmasked, parsed text.
  tr AS (
    -- Cap BEFORE translating: an uncapped 30k-char text cost 32k tokens in the predecessor project.
    SELECT intake_id,
           AI_TRANSLATE(LEFT(src, (SELECT max_input_chars FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC)), '', 'en') AS tr
    FROM lang
    WHERE NOT masked AND NOT is_empty AND NOT is_english AND src IS NOT NULL
      AND NOT (source_kind = 'document' AND doc:content IS NULL))
  SELECT l.intake_id, l.dispute_id, l.channel, l.source_kind,
         CASE WHEN l.masked THEN 'MASKED_INPUT'
              WHEN l.source_kind = 'document' AND l.doc:content IS NULL THEN 'PARSE_ERROR'
              WHEN l.is_empty THEN 'EMPTY'
              WHEN NOT l.is_english AND t.tr IS NULL THEN 'TRANSLATE_ERROR'
              ELSE 'OK' END,
         CASE WHEN l.source_kind = 'document' AND l.doc:content IS NULL THEN LEFT(l.doc::STRING, 2000) END,
         l.is_english, t.tr IS NOT NULL, LENGTH(l.src),
         CASE WHEN l.masked THEN NULL ELSE COALESCE(t.tr, l.src) END,
         'parse-v2', :run_id
  FROM lang l LEFT JOIN tr t ON t.intake_id = l.intake_id;

  SELECT COUNT(*), COUNT_IF(source_kind = 'document' AND parse_status <> 'MASKED_INPUT'), COUNT_IF(translated),
         COUNT_IF(parse_status IN ('PARSE_ERROR', 'TRANSLATE_ERROR', 'MASKED_INPUT'))
    INTO :n_in, :n_doc, :n_tr, :n_err
    FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT WHERE parse_run_id = :run_id;

  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, detail, run_role, query_tag)
  SELECT :run_id, 'PARSE', 'OK', :n_in, :n_doc + :n_tr, :n_err,
         OBJECT_CONSTRUCT('documents_parsed', :n_doc, 'translations', :n_tr), CURRENT_ROLE(), 'dsp:parse:' || :run_id;
  ALTER SESSION UNSET QUERY_TAG;
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'rows', n_in, 'documents_parsed', n_doc, 'translations', n_tr, 'errors', n_err);
END;
$$;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(P_LIMIT NUMBER, P_MAX_ATTEMPTS NUMBER)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'One snowflake-decision call per dispute text lacking a persisted result for (intake_id, input_hash, rubric_version, model). Prompt from CONFIG.V_DECISION_QUESTIONS. Capped-backoff retry, then dead letter.'
  EXECUTE AS CALLER
AS
$$
DECLARE
  run_id STRING DEFAULT UUID_STRING();
  v_enabled BOOLEAN; v_paused BOOLEAN;
  v_rubric STRING; v_model STRING; v_max INT;
  n_skip INT; n_model INT; n_err INT; n_dead INT;
BEGIN
  IF (CURRENT_ROLE() <> 'DSP_DEV_PIPELINE_ROLE') THEN
    RETURN OBJECT_CONSTRUCT('status', 'REFUSED', 'reason', 'run as DSP_DEV_PIPELINE_ROLE; other roles read masked narratives');
  END IF;
  SELECT COALESCE(MAX(IFF(flag_name = 'DECISION_ENABLED', flag_value, NULL)), FALSE),
         COALESCE(MAX(IFF(flag_name = 'PIPELINE_PAUSED', flag_value, NULL)), TRUE)
    INTO :v_enabled, :v_paused FROM DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS;
  IF (v_paused OR NOT v_enabled) THEN
    INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
    VALUES (:run_id, 'DECIDE', IFF(:v_paused, 'PAUSED', 'BYPASSED'), 0, 0, 0, CURRENT_ROLE());
    -- Fail closed: disputes without a Decision result route to needs_human (Phase 4).
    RETURN OBJECT_CONSTRUCT('run_id', run_id, 'status', IFF(v_paused, 'PAUSED', 'BYPASSED'), 'model_calls', 0);
  END IF;

  SELECT rubric_version, model, max_input_chars INTO :v_rubric, :v_model, :v_max
    FROM DISPUTE_TRIAGE_DEV.CONFIG.V_DECISION_QUESTIONS;
  -- AI_COMPLETE requires a literal model name; refuse if the rubric names another model.
  IF (v_model <> 'snowflake-decision') THEN
    RETURN OBJECT_CONSTRUCT('status', 'ERROR', 'reason', 'rubric model ' || v_model || ' not wired; SP_DECIDE calls snowflake-decision only');
  END IF;
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = ''dsp:decide:' || run_id || '''';

  -- Candidates (both statements): no SKIPPED/successful call for the same key,
  -- not dead-lettered, and any retry is due.
  -- 1) No AI call for unusable input: persisted once as SKIPPED, routed to needs_human.
  INSERT INTO DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
    (call_id, run_id, dispute_id, intake_id, input_hash, rubric_version, model, call_kind, input_chars,
     input_truncated, attempt_no, response, error, called_by_role)
  WITH t AS (
    SELECT intake_id, dispute_id, parse_status, LEFT(COALESCE(text_en, ''), :v_max) AS state,
           LENGTH(COALESCE(text_en, '')) > :v_max AS truncated
    FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT),
  cand AS (
    SELECT t.*, SHA2(t.state, 256) AS input_hash
    FROM t
    WHERE (t.parse_status <> 'OK' OR TRIM(t.state) = '')
      AND NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS c
                       WHERE c.intake_id = t.intake_id AND c.rubric_version = :v_rubric AND c.model = :v_model
                         AND c.input_hash = SHA2(t.state, 256) AND (c.call_kind = 'SKIPPED' OR c.error IS NULL)))
  SELECT UUID_STRING(), :run_id, dispute_id, intake_id, input_hash, :v_rubric, :v_model, 'SKIPPED', LENGTH(state),
         truncated, 1, NULL, 'SKIPPED_' || IFF(parse_status = 'OK', 'EMPTY', parse_status), CURRENT_ROLE()
  FROM cand;
  n_skip := SQLROWCOUNT;

  -- 2) The only Decision call site. State = capped dispute text (never the declared document kind); questions = active rubric.
  INSERT INTO DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
    (call_id, run_id, dispute_id, intake_id, input_hash, rubric_version, model, call_kind, input_chars,
     input_truncated, attempt_no, response, error, called_by_role)
  WITH t AS (
    SELECT intake_id, dispute_id, LEFT(COALESCE(text_en, ''), :v_max) AS state,
           LENGTH(COALESCE(text_en, '')) > :v_max AS truncated
    FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT
    WHERE parse_status = 'OK'),
  cand AS (
    SELECT t.*, SHA2(t.state, 256) AS input_hash, COALESCE(rt.attempts, 0) AS prev_attempts
    FROM t LEFT JOIN DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY rt
      ON rt.intake_id = t.intake_id AND rt.rubric_version = :v_rubric
    WHERE TRIM(t.state) <> ''
      AND NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS c
                       WHERE c.intake_id = t.intake_id AND c.rubric_version = :v_rubric AND c.model = :v_model
                         AND c.input_hash = SHA2(t.state, 256) AND (c.call_kind = 'SKIPPED' OR c.error IS NULL))
      AND NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_DEAD_LETTER d
                       WHERE d.intake_id = t.intake_id AND d.rubric_version = :v_rubric)
      AND (rt.intake_id IS NULL OR rt.next_attempt_at <= CURRENT_TIMESTAMP())
    ORDER BY t.intake_id
    LIMIT :P_LIMIT),
  resp AS (
    SELECT c.*,
           AI_COMPLETE(model => 'snowflake-decision',
                       prompt => TO_JSON(OBJECT_CONSTRUCT('state', c.state, 'questions', q.questions)),
                       return_error_details => TRUE) AS r
    FROM cand c CROSS JOIN DISPUTE_TRIAGE_DEV.CONFIG.V_DECISION_QUESTIONS q)
  SELECT UUID_STRING(), :run_id, dispute_id, intake_id, input_hash, :v_rubric, :v_model, 'MODEL', LENGTH(state),
         truncated, prev_attempts + 1, r:value,
         COALESCE(r:error::STRING,
                  IFF(r:value IS NULL, 'NULL_RESPONSE', NULL),
                  IFF(ARRAY_SIZE(OBJECT_KEYS(r:value:answers)) <> 6, 'INCOMPLETE_RESPONSE', NULL)),
         CURRENT_ROLE()
  FROM resp;
  n_model := SQLROWCOUNT;

  SELECT COUNT_IF(error IS NOT NULL) INTO :n_err
    FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS WHERE run_id = :run_id AND call_kind = 'MODEL';

  -- 3) Retry bookkeeping from this run's persisted rows: backoff 5 * 2^attempts min, cap 240.
  MERGE INTO DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY rt
  USING (SELECT intake_id, dispute_id, input_hash, attempt_no, error FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
          WHERE run_id = :run_id AND call_kind = 'MODEL' AND error IS NOT NULL) o
  ON rt.intake_id = o.intake_id AND rt.rubric_version = :v_rubric
  WHEN MATCHED THEN UPDATE SET attempts = o.attempt_no, input_hash = o.input_hash, last_error = o.error,
       next_attempt_at = DATEADD(minute, LEAST(5 * POWER(2, o.attempt_no), 240), CURRENT_TIMESTAMP()),
       updated_at = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT (intake_id, dispute_id, rubric_version, input_hash, attempts, next_attempt_at, last_error)
       VALUES (o.intake_id, o.dispute_id, :v_rubric, o.input_hash, o.attempt_no,
               DATEADD(minute, LEAST(5 * POWER(2, o.attempt_no), 240), CURRENT_TIMESTAMP()), o.error);

  INSERT INTO DISPUTE_TRIAGE_DEV.DECISION.DECISION_DEAD_LETTER (intake_id, dispute_id, rubric_version, input_hash, attempts, last_error)
  SELECT intake_id, dispute_id, rubric_version, input_hash, attempts, last_error
  FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY WHERE rubric_version = :v_rubric AND attempts >= :P_MAX_ATTEMPTS;
  n_dead := SQLROWCOUNT;
  DELETE FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY WHERE rubric_version = :v_rubric AND attempts >= :P_MAX_ATTEMPTS;
  DELETE FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY
   WHERE rubric_version = :v_rubric
     AND intake_id IN (SELECT intake_id FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
                        WHERE run_id = :run_id AND call_kind = 'MODEL' AND error IS NULL);

  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, detail, run_role, query_tag)
  SELECT :run_id, 'DECIDE', 'OK', :n_skip + :n_model, :n_model, :n_err,
         OBJECT_CONSTRUCT('skipped', :n_skip, 'dead_lettered', :n_dead, 'rubric_version', :v_rubric),
         CURRENT_ROLE(), 'dsp:decide:' || :run_id;
  ALTER SESSION UNSET QUERY_TAG;
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'model_calls', n_model, 'skipped', n_skip,
                          'errors', n_err, 'dead_lettered', n_dead, 'rubric_version', v_rubric);
END;
$$;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN()
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Type DECISION_CALLS responses into DECISION_FLAT. Complexity: argmax level + 1. noul confidence = |2p-1|. No AI calls.'
  EXECUTE AS CALLER
AS
$$
DECLARE run_id STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  INSERT INTO DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT
    (call_id, dispute_id, intake_id, input_hash, rubric_version, model, call_kind, error,
     reason, reason_p, reason_conf, reason_probs,
     complexity_label, complexity_expected, complexity_conf, complexity_probs,
     fraud_p, fraud_conf, vulnerable_p, vulnerable_conf,
     document_type, document_type_p, document_type_conf,
     lane, lane_p, lane_conf, lane_probs, called_at)
  WITH c AS (
    SELECT x.*, x.response:answers AS a FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS x
    WHERE NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f WHERE f.call_id = x.call_id)),
  cx AS (
    SELECT c.call_id, MAX_BY(TRY_TO_NUMBER(p.key), p.value::FLOAT) AS lvl
    FROM c, LATERAL FLATTEN(input => c.a:complexity:probabilities) p
    GROUP BY c.call_id)
  SELECT c.call_id, c.dispute_id, c.intake_id, c.input_hash, c.rubric_version, c.model, c.call_kind, c.error,
         c.a:dispute_reason:choice::STRING,
         GET(c.a:dispute_reason:probabilities, c.a:dispute_reason:choice::STRING)::FLOAT,
         c.a:dispute_reason:confidence::FLOAT,
         c.a:dispute_reason:probabilities::OBJECT,
         cx.lvl + 1,
         c.a:complexity:score::FLOAT + 1,
         c.a:complexity:confidence::FLOAT,
         c.a:complexity:probabilities::OBJECT,
         c.a:first_party_fraud_indicators:noul::FLOAT,
         ABS(2 * c.a:first_party_fraud_indicators:noul::FLOAT - 1),
         c.a:vulnerable_customer:noul::FLOAT,
         ABS(2 * c.a:vulnerable_customer:noul::FLOAT - 1),
         c.a:document_type:choice::STRING,
         GET(c.a:document_type:probabilities, c.a:document_type:choice::STRING)::FLOAT,
         c.a:document_type:confidence::FLOAT,
         c.a:handling_lane:choice::STRING,
         GET(c.a:handling_lane:probabilities, c.a:handling_lane:choice::STRING)::FLOAT,
         c.a:handling_lane:confidence::FLOAT,
         c.a:handling_lane:probabilities::OBJECT,
         c.called_at
  FROM c LEFT JOIN cx ON cx.call_id = c.call_id;
  n := SQLROWCOUNT;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
  VALUES (:run_id, 'FLATTEN', 'OK', :n, 0, 0, CURRENT_ROLE());
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'flattened', n);
END;
$$;

GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_ENQUEUE()                TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_BACKFILL(ARRAY)          TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(NUMBER)            TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(NUMBER, NUMBER) TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN()              TO ROLE DSP_DEV_PIPELINE_ROLE;
