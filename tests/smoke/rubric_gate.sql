-- =============================================================================
-- tests/smoke/rubric_gate.sql   (6 AI calls - run manually before APPROVE_RUBRIC)
-- Purpose : Pre-approval gate for a DRAFT rubric. Builds the DRAFT questions
--           exactly as CONFIG.V_DECISION_QUESTIONS does (injection guard
--           prefixed) and runs them on a fixed 6-dispute sample. Results are
--           NOT written to DECISION_CALLS: the DRAFT is not active.
--           Sample (2026-12-05, v1.1.0): 2 merchant letters, 2 police reports,
--           1 receipt, 1 dispute without a document.
-- Run as  : DSP_DEV_PIPELINE_ROLE (clear narratives; holds USE AI FUNCTIONS).
-- You should see: 6 rows; DOCUMENT_TYPE matches the expected type for each.
-- =============================================================================
USE ROLE DSP_DEV_PIPELINE_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;
ALTER SESSION SET QUERY_TAG = 'dsp:gate:v1.1.0';

WITH r AS (SELECT * FROM DISPUTE_TRIAGE_DEV.CONFIG.DECISION_RUBRIC WHERE rubric_version = 'v1.1.0' AND status = 'DRAFT'),
q AS (SELECT r.max_input_chars,
             OBJECT_AGG(f.key, OBJECT_INSERT(f.value, 'instructions', r.injection_guard || ' ' || f.value:instructions::STRING, TRUE)) questions
      FROM r, LATERAL FLATTEN(input => r.questions) f GROUP BY r.max_input_chars),
t AS (SELECT dispute_id, source_kind, LEFT(text_en, (SELECT max_input_chars FROM q)) state
      FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT
      WHERE dispute_id IN ('DSP-DEV-00030','DSP-DEV-00038','DSP-DEV-00091','DSP-DEV-00093','DSP-DEV-00110','DSP-DEV-00181')
        AND parse_status = 'OK'),
a AS (SELECT t.dispute_id, t.source_kind,
             PARSE_JSON(AI_COMPLETE(model => 'snowflake-decision',
                        prompt => TO_JSON(OBJECT_CONSTRUCT('state', t.state, 'questions', q.questions)))):answers ans
      FROM t CROSS JOIN q)
SELECT dispute_id, source_kind,
       ans:document_type:choice::STRING document_type,
       ROUND(GET(ans:document_type:probabilities, ans:document_type:choice::STRING)::FLOAT, 3) document_type_p,
       ans:dispute_reason:choice::STRING reason,
       ARRAY_SIZE(OBJECT_KEYS(ans)) n_answers
FROM a ORDER BY dispute_id;
ALTER SESSION UNSET QUERY_TAG;
