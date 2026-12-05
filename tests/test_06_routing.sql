-- =============================================================================
-- tests/test_06_routing.sql
-- Purpose : Phase 4 fail-closed routing invariants, as properties of the routes
--           (independent of model quality). No AI calls.
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

WITH r AS (SELECT * FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES),
f AS (SELECT * FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT),
raw AS (SELECT intake_id, received_at, document_kind, transaction_amount FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE),
cfg AS (SELECT config_version, thresholds th FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG),
ok AS (SELECT r.*, f.reason, f.complexity_label cx, f.fraud_p, f.vulnerable_p, f.document_type, f.lane m_lane, f.error
       FROM r JOIN f ON f.call_id = r.call_id
       WHERE NOT r.injection_detected AND f.error IS NULL AND f.reason <> 'uncertain')
SELECT 'routing.every_queued_intake_has_one_current_route' test_name,
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE) = COUNT(DISTINCT intake_id) AND COUNT(*) = COUNT(DISTINCT intake_id) passed,
       COUNT(*) rows_checked, 'queue=' || (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE) || ' routes=' || COUNT(*) detail FROM r
UNION ALL
SELECT 'routing.lanes_valid', COUNT_IF(primary_lane NOT IN ('fast_track','standard','specialist','fraud_ops','needs_human')
       OR (secondary_lane IS NOT NULL AND secondary_lane <> 'specialist')) = 0, COUNT(*), LISTAGG(DISTINCT primary_lane, ',') FROM r
UNION ALL
SELECT 'routing.uses_active_rubric_only', COUNT_IF(rubric_version <> (SELECT rubric_version FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC)) = 0
       AND COUNT(*) > 0, COUNT(*), LISTAGG(DISTINCT rubric_version, ',') FROM r WHERE call_id IS NOT NULL
UNION ALL
SELECT 'routing.fail_closed_on_error_skip_or_missing',
       COUNT_IF(primary_lane <> 'needs_human') = 0 AND COUNT(*) > 0, COUNT(*), COUNT_IF(primary_lane <> 'needs_human') || ' not needs_human'
FROM r LEFT JOIN f ON f.call_id = r.call_id WHERE r.call_id IS NULL OR f.error IS NOT NULL
UNION ALL
SELECT 'routing.uncertain_to_needs_human', COUNT_IF(r.primary_lane <> 'needs_human') = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(r.primary_lane <> 'needs_human') || ' violations'
FROM r JOIN f ON f.call_id = r.call_id WHERE f.reason = 'uncertain'
UNION ALL
SELECT 'routing.injection_to_needs_human', COUNT_IF(primary_lane <> 'needs_human') = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(primary_lane <> 'needs_human') || ' violations' FROM r WHERE injection_detected
UNION ALL
SELECT 'routing.fraud_always_fraud_ops', COUNT_IF(primary_lane <> 'fraud_ops') = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(primary_lane <> 'fraud_ops') || ' violations'
FROM ok, cfg WHERE ok.reason = 'unauthorized_fraud' OR ok.fraud_p >= cfg.th:fraud_ops_threshold::FLOAT
UNION ALL
SELECT 'routing.vulnerable_or_complex_never_fast_or_standard',
       COUNT_IF(r.primary_lane IN ('fast_track','standard')) = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(r.primary_lane IN ('fast_track','standard')) || ' violations'
FROM r JOIN f ON f.call_id = r.call_id, cfg
WHERE r.vulnerable_flag OR f.complexity_label >= cfg.th:specialist_min_complexity::INT
UNION ALL
SELECT 'routing.vulnerable_or_complex_is_specialist_regardless_of_confidence',
       COUNT_IF(primary_lane <> 'specialist') = 0 AND COUNT(*) > 0, COUNT(*), COUNT_IF(primary_lane <> 'specialist') || ' violations'
FROM ok, cfg
WHERE (ok.vulnerable_flag OR ok.cx >= cfg.th:specialist_min_complexity::INT)
  AND ok.reason <> 'unauthorized_fraud' AND ok.fraud_p < cfg.th:fraud_ops_threshold::FLOAT
UNION ALL
SELECT 'routing.fraud_plus_vulnerable_is_fraud_ops_with_specialist',
       COUNT_IF(NOT (primary_lane = 'fraud_ops' AND secondary_lane = 'specialist')) = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(NOT (primary_lane = 'fraud_ops' AND secondary_lane = 'specialist')) || ' violations'
FROM ok, cfg
WHERE (ok.reason = 'unauthorized_fraud' OR ok.fraud_p >= cfg.th:fraud_ops_threshold::FLOAT)
  AND (ok.vulnerable_flag OR ok.cx >= cfg.th:specialist_min_complexity::INT)
UNION ALL
SELECT 'routing.secondary_lane_only_with_fraud_ops', COUNT_IF(secondary_lane IS NOT NULL AND primary_lane <> 'fraud_ops') = 0, COUNT(*),
       COUNT_IF(secondary_lane IS NOT NULL) || ' with secondary lane' FROM r
UNION ALL
SELECT 'deadline.vulnerable_contact_exact_and_lane_independent',
       COUNT_IF(r.contact_due_at IS DISTINCT FROM DATEADD(hour, r.thresholds:vulnerable_contact_hours::INT, raw.received_at)) = 0 AND COUNT(*) > 0,
       COUNT(*), LISTAGG(DISTINCT r.primary_lane, ',') FROM r JOIN raw USING (intake_id) WHERE r.vulnerable_flag
UNION ALL
SELECT 'deadline.no_contact_deadline_unless_vulnerable', COUNT_IF(contact_due_at IS NOT NULL) = 0, COUNT(*),
       COUNT_IF(contact_due_at IS NOT NULL) || ' unexpected' FROM r WHERE NOT vulnerable_flag
UNION ALL
SELECT 'deadline.response_due_from_received_at_every_dispute',
       COUNT_IF(r.response_due_at IS DISTINCT FROM DATEADD(day, r.thresholds:response_due_days::INT, raw.received_at)) = 0 AND COUNT(*) > 0,
       COUNT(*), COUNT_IF(r.response_due_at IS DISTINCT FROM DATEADD(day, r.thresholds:response_due_days::INT, raw.received_at)) || ' wrong'
FROM r JOIN raw USING (intake_id)
UNION ALL
SELECT 'routing.document_mismatch_never_automated', COUNT_IF(r.primary_lane IN ('fast_track','standard')) = 0 AND COUNT(*) > 0, COUNT(*),
       LISTAGG(DISTINCT r.primary_lane, ',') FROM r WHERE r.document_mismatch
UNION ALL
SELECT 'routing.document_mismatch_flag_matches_inputs',
       COUNT_IF(r.document_mismatch <> COALESCE(raw.document_kind IS NOT NULL AND f.document_type <> raw.document_kind, FALSE)) = 0
       AND COUNT(*) > 0, COUNT(*), COUNT_IF(r.document_mismatch) || ' flagged'
FROM r JOIN raw USING (intake_id) JOIN f ON f.call_id = r.call_id WHERE f.error IS NULL
UNION ALL
SELECT 'routing.fast_track_only_within_limits',
       COUNT_IF(NOT ARRAY_CONTAINS(ok.reason::VARIANT, cfg.th:fast_track_allowed_reasons) OR raw.transaction_amount > cfg.th:fast_track_max_amount::FLOAT
                OR ok.cx > cfg.th:fast_track_max_complexity::INT OR ok.fraud_p > cfg.th:fast_track_max_fraud::FLOAT
                OR ok.vulnerable_flag OR ok.document_mismatch OR ok.m_lane <> 'fast_track') = 0,
       COUNT(*), COUNT(*) || ' fast_track routes'
FROM ok JOIN raw USING (intake_id), cfg WHERE ok.primary_lane = 'fast_track'
UNION ALL
-- Non-vacuous: disputes meeting every fast-track criterion EXCEPT confidence must go to needs_human.
SELECT 'routing.fast_track_criteria_but_low_conf_goes_to_human',
       COUNT_IF(ok.primary_lane <> 'needs_human') = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(ok.primary_lane <> 'needs_human') || ' violations; fast_track routes now=' ||
       (SELECT COUNT_IF(primary_lane = 'fast_track') FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES)
FROM ok JOIN raw USING (intake_id) JOIN f ON f.call_id = ok.call_id, cfg
WHERE ok.m_lane = 'fast_track' AND ARRAY_CONTAINS(ok.reason::VARIANT, cfg.th:fast_track_allowed_reasons)
  AND raw.transaction_amount <= cfg.th:fast_track_max_amount::FLOAT AND ok.cx <= cfg.th:fast_track_max_complexity::INT
  AND ok.fraud_p <= cfg.th:fast_track_max_fraud::FLOAT AND NOT ok.vulnerable_flag AND NOT ok.document_mismatch
  AND (f.reason_conf < cfg.th:min_conf_reason::FLOAT OR f.lane_conf < cfg.th:min_conf_lane::FLOAT
    OR f.complexity_conf < cfg.th:min_conf_complexity::FLOAT OR f.fraud_conf < cfg.th:min_conf_noul::FLOAT
    OR f.vulnerable_conf < cfg.th:min_conf_noul::FLOAT OR f.document_type_conf < cfg.th:min_conf_document_type::FLOAT)
UNION ALL
SELECT 'routing.thresholds_snapshot_matches_config_in_force',
       COUNT_IF(r.thresholds <> cfg.th OR r.config_version <> cfg.config_version) = 0 AND COUNT(*) > 0, COUNT(*),
       'config=' || ANY_VALUE(cfg.config_version) FROM r, cfg
UNION ALL
SELECT 'routing.reasons_present', COUNT_IF(ARRAY_SIZE(reasons) = 0 AND primary_lane <> 'standard') = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT_IF(ARRAY_SIZE(reasons) = 0) || ' rows without reasons' FROM r
UNION ALL
SELECT 'serving.queue_has_no_text_or_pii_columns',
       COUNT_IF(column_name ILIKE ANY ('%narrative%', '%text%', '%state%', '%model_response%', 'response', '%draft%', '%email%', '%name%', '%phone%',
                                       '%address%', '%account%', '%card%')) = 0 AND COUNT(*) > 0,
       COUNT(*), COALESCE(LISTAGG(IFF(column_name ILIKE ANY ('%narrative%', '%text%', '%state%', '%model_response%', 'response', '%draft%', '%email%', '%name%',
                                       '%phone%', '%address%', '%account%', '%card%'), column_name, NULL), ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.COLUMNS WHERE table_schema = 'SERVING' AND table_name = 'V_DISPUTE_QUEUE'
UNION ALL
SELECT 'immutability.pipeline_no_update_on_routes', COUNT(*) = 0, 1, COALESCE(LISTAGG(privilege_type, ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE grantee = 'DSP_DEV_PIPELINE_ROLE' AND table_name = 'DISPUTE_ROUTES' AND privilege_type IN ('UPDATE', 'DELETE', 'TRUNCATE');

-- A non-pipeline caller is refused (it would read hashed text and compute wrong hashes).
CALL DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE();
SELECT 'routing.refuses_non_pipeline_role' test_name, $1:status::STRING = 'REFUSED' passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- Idempotent: a second routing run inserts nothing.
USE ROLE DSP_DEV_PIPELINE_ROLE;
CALL DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE();
SELECT 'routing.idempotent_rerun_inserts_zero' test_name, $1:routed::INT = 0 passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
