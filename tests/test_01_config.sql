-- =============================================================================
-- tests/test_01_config.sql
-- Purpose : Validate config invariants (rubric v1, routing r1, flags). Every
--           test row has TEST_NAME, PASSED, ROWS_CHECKED, DETAIL. A test with
--           ROWS_CHECKED = 0 is FAILED (guards against vacuous passes).
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;
USE SCHEMA DISPUTE_TRIAGE_DEV.CONFIG;

WITH t AS (SELECT thresholds th FROM V_ACTIVE_ROUTING_CONFIG),
prob_keys AS (
  SELECT f.key, f.value FROM t, LATERAL FLATTEN(t.th) f
  WHERE f.key IN ('min_conf_reason','min_conf_lane','min_conf_complexity','min_conf_noul','min_conf_document_type',
                  'fraud_ops_threshold','vulnerable_threshold','fast_track_max_fraud')),
required AS (SELECT column1 k FROM VALUES ('min_conf_reason'),('min_conf_lane'),('min_conf_complexity'),('min_conf_noul'),
  ('min_conf_document_type'),('fraud_ops_threshold'),('vulnerable_threshold'),('specialist_min_complexity'),
  ('fast_track_max_complexity'),('fast_track_max_fraud'),('fast_track_max_amount'),('fast_track_allowed_reasons'),
  ('response_due_days'),('vulnerable_contact_hours'),('merchant_summary_min_disputes'),('drafting_lanes'),('extract_lanes')),
q AS (SELECT f.key qid, f.value v FROM V_DECISION_QUESTIONS d, LATERAL FLATTEN(d.questions) f),
g AS (SELECT injection_guard FROM V_ACTIVE_RUBRIC)
SELECT 'config.one_approved_rubric' test_name, COUNT_IF(status='APPROVED') = 1 passed, COUNT(*) rows_checked,
       COUNT_IF(status='APPROVED') || ' approved' detail FROM DECISION_RUBRIC
UNION ALL
SELECT 'config.one_approved_routing', COUNT_IF(status='APPROVED') = 1, COUNT(*), COUNT_IF(status='APPROVED') || ' approved' FROM ROUTING_CONFIG
UNION ALL
SELECT 'threshold.required_keys', COUNT_IF(t.th[r.k] IS NULL) = 0 AND COUNT(*) = 17, COUNT(*),
       COALESCE(LISTAGG(IFF(t.th[r.k] IS NULL, r.k, NULL), ','), 'all present') FROM required r, t
UNION ALL
SELECT 'threshold.probabilities_in_0_1', COUNT_IF(TRY_TO_DOUBLE(value::STRING) NOT BETWEEN 0 AND 1
       OR TRY_TO_DOUBLE(value::STRING) IS NULL) = 0 AND COUNT(*) = 8, COUNT(*), 'expected 8 keys' FROM prob_keys
UNION ALL
SELECT 'threshold.complexity_bounds',
       th:specialist_min_complexity::INT BETWEEN 1 AND 5 AND th:fast_track_max_complexity::INT BETWEEN 1 AND 5
       AND th:fast_track_max_complexity::INT < th:specialist_min_complexity::INT, COUNT(*) OVER (),
       'fast_track_max=' || th:fast_track_max_complexity || ' specialist_min=' || th:specialist_min_complexity FROM t
UNION ALL
SELECT 'threshold.deadlines_positive',
       th:response_due_days::INT > 0 AND th:vulnerable_contact_hours::INT > 0 AND th:fast_track_max_amount::FLOAT > 0,
       COUNT(*) OVER (), 'due_days=' || th:response_due_days || ' contact_h=' || th:vulnerable_contact_hours FROM t
UNION ALL
SELECT 'threshold.fast_track_only_low_risk_reasons',
       NOT ARRAY_CONTAINS('unauthorized_fraud'::VARIANT, th:fast_track_allowed_reasons) AND ARRAY_SIZE(th:fast_track_allowed_reasons) > 0,
       ARRAY_SIZE(th:fast_track_allowed_reasons), ARRAY_TO_STRING(th:fast_track_allowed_reasons, ',') FROM t
UNION ALL
SELECT 'threshold.no_drafting_for_human_lanes',
       NOT ARRAY_CONTAINS('needs_human'::VARIANT, th:drafting_lanes) AND NOT ARRAY_CONTAINS('fraud_ops'::VARIANT, th:drafting_lanes)
       AND NOT ARRAY_CONTAINS('needs_human'::VARIANT, th:extract_lanes) AND NOT ARRAY_CONTAINS('fraud_ops'::VARIANT, th:extract_lanes),
       ARRAY_SIZE(th:drafting_lanes), ARRAY_TO_STRING(th:drafting_lanes, ',') FROM t
UNION ALL
SELECT 'rubric.question_count_and_types',
       COUNT(*) = 6 AND COUNT_IF(v:type::STRING NOT IN ('choice','score','noul')) = 0, COUNT(*),
       LISTAGG(qid || ':' || v:type::STRING, ',') WITHIN GROUP (ORDER BY qid) FROM q
UNION ALL
SELECT 'rubric.option_limits_2_255',
       COUNT_IF((v:type='choice' AND ARRAY_SIZE(OBJECT_KEYS(v:criteria)) NOT BETWEEN 2 AND 255)
             OR (v:type='score'  AND ARRAY_SIZE(v:criteria) NOT BETWEEN 2 AND 255)) = 0 AND COUNT(*) > 0, COUNT(*), 'docs: 2-255 options/levels' FROM q
UNION ALL
SELECT 'rubric.fail_closed_options_present',
       COUNT_IF(qid='dispute_reason' AND v:criteria:uncertain IS NOT NULL) = 1
       AND COUNT_IF(qid='handling_lane' AND v:criteria:needs_human IS NOT NULL) = 1
       AND COUNT_IF(qid='document_type' AND v:criteria:no_document IS NOT NULL) = 1,
       COUNT(*), 'reason.uncertain + lane.needs_human + document_type.no_document' FROM q
UNION ALL
SELECT 'rubric.lane_options_match_design',
       ARRAY_SORT(OBJECT_KEYS(v:criteria)) = ARRAY_CONSTRUCT('fast_track','fraud_ops','needs_human','specialist','standard'),
       COUNT(*) OVER (), ARRAY_TO_STRING(OBJECT_KEYS(v:criteria), ',') FROM q WHERE qid = 'handling_lane'
UNION ALL
SELECT 'rubric.injection_guard_on_every_question',
       COUNT_IF(NOT STARTSWITH(v:instructions::STRING, g.injection_guard)) = 0 AND COUNT(*) = 6, COUNT(*), 'guard prefix check' FROM q, g
UNION ALL
SELECT 'rubric.complexity_has_5_levels', ARRAY_SIZE(v:criteria) = 5, COUNT(*) OVER (), 'levels=' || ARRAY_SIZE(v:criteria) FROM q WHERE qid = 'complexity'
UNION ALL
SELECT 'flags.required_present', COUNT(*) = 4, COUNT(*), LISTAGG(flag_name || '=' || flag_value, ',') WITHIN GROUP (ORDER BY flag_name) FROM FEATURE_FLAGS
  WHERE flag_name IN ('DECISION_ENABLED','DRAFTING_ENABLED','PIPELINE_PAUSED','MERCHANT_SUMMARY_ENABLED');
