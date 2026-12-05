-- =============================================================================
-- tests/test_05_pipeline.sql
-- Purpose : Phase 3 invariants: masked-input guard, immutability, idempotency,
--           1:1 flattening, input cap, typed ranges, task ownership/state,
--           feature-flag bypass (0 AI calls), label isolation.
-- Needs   : at least one SP_DECIDE run (scripts/run_smoke.sh).
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

SELECT 'decision.all_calls_made_by_pipeline' test_name, COUNT_IF(called_by_role <> 'DSP_DEV_PIPELINE_ROLE') = 0 passed,
       COUNT(*) rows_checked, COUNT_IF(called_by_role <> 'DSP_DEV_PIPELINE_ROLE') || ' calls by other roles' detail
FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
UNION ALL
SELECT 'decision.one_success_per_key', COUNT(*) = COUNT(DISTINCT intake_id, input_hash, rubric_version, model), COUNT(*),
       (COUNT(*) - COUNT(DISTINCT intake_id, input_hash, rubric_version, model)) || ' duplicate successes'
FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS WHERE call_kind = 'SKIPPED' OR error IS NULL
UNION ALL
SELECT 'decision.every_parsed_text_has_call',
       COUNT_IF(NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS c WHERE c.intake_id = t.intake_id)) = 0,
       COUNT(*), COUNT_IF(NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS c WHERE c.intake_id = t.intake_id)) || ' parsed rows without a call'
FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT t
UNION ALL
-- Retention (no row lost): every intake row reaches the queue; every parsed row came from the queue.
-- A backlog of queued-but-unparsed rows is not loss; it is reported in DETAIL.
SELECT 'retention.every_intake_queued_and_parsed_rows_traceable',
       COUNT_IF(q.intake_id IS NULL) = 0
       AND (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT t
             WHERE NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE x WHERE x.intake_id = t.intake_id)) = 0,
       COUNT(*), COUNT_IF(q.intake_id IS NULL) || ' unqueued; backlog=' ||
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE x
         WHERE NOT EXISTS (SELECT 1 FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT t WHERE t.intake_id = x.intake_id))
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE r
LEFT JOIN DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q ON q.intake_id = r.intake_id
WHERE r.source_system = 'synthetic'
UNION ALL
SELECT 'flatten.one_flat_row_per_call',
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS) = (SELECT COUNT(DISTINCT call_id) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT)
       AND (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT) = (SELECT COUNT(DISTINCT call_id) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT),
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS),
       'calls=' || (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS) || ' flat=' || (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT)
UNION ALL
SELECT 'decision.input_within_cap', COUNT_IF(input_chars > (SELECT max_input_chars FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC)) = 0
       AND COUNT_IF(input_truncated) > 0, COUNT(*), COUNT_IF(input_truncated) || ' truncated; max=' || MAX(input_chars)
FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS
UNION ALL
SELECT 'flatten.typed_ranges',
       COUNT_IF(complexity_label NOT BETWEEN 1 AND 5 OR complexity_expected NOT BETWEEN 1 AND 5
             OR fraud_p NOT BETWEEN 0 AND 1 OR vulnerable_p NOT BETWEEN 0 AND 1
             OR reason_conf NOT BETWEEN 0 AND 1 OR lane_conf NOT BETWEEN 0 AND 1 OR document_type_conf NOT BETWEEN 0 AND 1) = 0
       AND COUNT_IF(reason IS NULL OR lane IS NULL OR complexity_label IS NULL OR document_type IS NULL) = 0,
       COUNT(*), 'successful MODEL rows checked'
FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT WHERE call_kind = 'MODEL' AND error IS NULL
UNION ALL
SELECT 'flatten.skipped_rows_have_no_labels', COUNT_IF(reason IS NOT NULL OR lane IS NOT NULL OR document_type IS NOT NULL) = 0 AND COUNT(*) > 0, COUNT(*),
       LISTAGG(DISTINCT error, ',') FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT WHERE call_kind = 'SKIPPED'
UNION ALL
SELECT 'immutability.pipeline_no_update_delete_on_model_output', COUNT(*) = 0, 1,
       COALESCE(LISTAGG(table_name || ':' || privilege_type, ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE grantee = 'DSP_DEV_PIPELINE_ROLE' AND privilege_type IN ('UPDATE', 'DELETE', 'TRUNCATE')
  AND table_name IN ('DECISION_CALLS', 'DECISION_FLAT', 'DECISION_DEAD_LETTER', 'PIPELINE_RUNS', 'RAW_DISPUTES_INTAKE')
UNION ALL
-- The declared upload type must never reach the model (it would let Decision echo the label).
SELECT 'decision.declared_document_kind_never_read', COUNT_IF(CONTAINS(LOWER(ddl), 'document_kind')) = 0, COUNT(*),
       LISTAGG(p || '=' || IFF(CONTAINS(LOWER(ddl), 'document_kind'), 'reads document_kind', 'clean'), ',')
FROM (SELECT 'SP_PARSE' p, GET_DDL('procedure', 'DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(NUMBER)') ddl
      UNION ALL SELECT 'SP_DECIDE', GET_DDL('procedure', 'DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(NUMBER, NUMBER)'))
UNION ALL
SELECT 'isolation.pipeline_cannot_read_labels', COUNT(*) = 0, 1, COALESCE(LISTAGG(table_name, ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE grantee = 'DSP_DEV_PIPELINE_ROLE' AND table_name IN ('GOLDEN_DISPUTES', 'SMOKE_SET');

SHOW TASKS IN DATABASE DISPUTE_TRIAGE_DEV;
SELECT 'tasks.owned_by_pipeline_and_suspended' test_name,
       COUNT_IF("owner" <> 'DSP_DEV_PIPELINE_ROLE' OR "state" <> 'suspended' OR "warehouse" <> 'DSP_DEV_WH') = 0 AND COUNT(*) = 5 passed,
       COUNT(*) rows_checked, LISTAGG("name" || ':' || "state" || ':' || "owner" || ':' || "warehouse", ',') detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- Masked-input guard (as PIPELINE: it is the role that sees clear narratives).
USE ROLE DSP_DEV_PIPELINE_ROLE;
SELECT 'decision.inputs_never_masked' test_name,
       COUNT_IF(STARTSWITH(text_en, '***MASKED***') OR STARTSWITH(text_en, 'HASH:')) = 0 passed, COUNT(*) rows_checked,
       COUNT_IF(STARTSWITH(text_en, '***MASKED***') OR STARTSWITH(text_en, 'HASH:')) || ' masked inputs' detail
FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT WHERE text_en IS NOT NULL;

-- A non-PIPELINE caller is refused (it would read hashed narratives).
USE ROLE DSP_DEV_ADMIN_ROLE;
CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(1, 5);
SELECT 'decision.refuses_non_pipeline_role' test_name, $1:status::STRING = 'REFUSED' passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- Breaker: DECISION_ENABLED = FALSE via CONFIG.SET_FLAG -> parse AND decide bypass, 0 AI calls,
-- and the flip is logged with reason/source/user. Flag restored after.
CALL DISPUTE_TRIAGE_DEV.CONFIG.SET_FLAG('DECISION_ENABLED', FALSE, 'test_05 breaker check', 'test');
USE ROLE DSP_DEV_PIPELINE_ROLE;
CALL DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(5);
SELECT 'flags.breaker_stops_parse_and_translate' test_name,
       $1:status::STRING = 'BYPASSED' AND $1:documents_parsed::INT = 0 AND $1:translations::INT = 0 passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(5, 5);
SELECT 'flags.breaker_stops_decision' test_name,
       $1:status::STRING = 'BYPASSED' AND $1:model_calls::INT = 0 passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
USE ROLE DSP_DEV_ADMIN_ROLE;
CALL DISPUTE_TRIAGE_DEV.CONFIG.SET_FLAG('DECISION_ENABLED', TRUE, 'test_05 restore after breaker check', 'test');
SELECT 'flags.breaker_flips_logged' test_name,
       COUNT_IF(NOT new_value AND reason = 'test_05 breaker check') >= 1 AND COUNT_IF(new_value) >= 1
       AND COUNT_IF(changed_by IS NULL OR source IS NULL) = 0 passed,
       COUNT(*) rows_checked, LISTAGG(new_value::STRING || ':' || source || ':user_recorded=' || (changed_by IS NOT NULL)::STRING, ',') detail
FROM (SELECT * FROM DISPUTE_TRIAGE_DEV.AUDIT.FLAG_CHANGES WHERE flag_name = 'DECISION_ENABLED' ORDER BY changed_at DESC LIMIT 2);
SELECT 'flags.decision_enabled_restored' test_name, flag_value passed, 1 rows_checked, flag_name || '=' || flag_value detail
FROM DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS WHERE flag_name = 'DECISION_ENABLED';
