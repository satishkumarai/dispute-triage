-- =============================================================================
-- tests/test_08_observability.sql
-- Purpose : Phase 6 audit trail, overrides (incl. safety refusal), dashboards,
--           cost reconciliation, drift check, merchant-pattern summaries
--           (idempotent, informational only, masked). No AI calls.
-- Needs   : scripts/load_ai_cost.sql run after the last AI call.
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

CALL DISPUTE_TRIAGE_DEV.AUDIT.SP_DRIFT_CHECK(50, 0.10, 0.05);

SELECT 'audit.one_routed_event_per_route_row' test_name,
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES) =
       (SELECT COUNT(DISTINCT route_id) FROM DISPUTE_TRIAGE_DEV.AUDIT.AUDIT_LOG WHERE event_type = 'ROUTED')
       AND COUNT_IF(event_type = 'ROUTED') = COUNT(DISTINCT IFF(event_type = 'ROUTED', route_id, NULL)) passed,
       COUNT_IF(event_type = 'ROUTED') rows_checked,
       'routes=' || (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES) || ' routed_events=' || COUNT_IF(event_type = 'ROUTED') detail
FROM DISPUTE_TRIAGE_DEV.AUDIT.AUDIT_LOG
UNION ALL
SELECT 'audit.routed_events_carry_required_fields',
       COUNT_IF(rubric_version IS NULL OR config_version IS NULL OR thresholds IS NULL OR lane IS NULL OR response_due_at IS NULL
                OR (input_hash IS NULL AND NOT ARRAY_CONTAINS('no_decision_result'::VARIANT, reasons))) = 0 AND COUNT(*) > 0,
       COUNT(*), COUNT_IF(probabilities:reason IS NOT NULL) || ' with probabilities'
FROM DISPUTE_TRIAGE_DEV.AUDIT.AUDIT_LOG WHERE event_type = 'ROUTED' AND rubric_version IS NOT NULL
UNION ALL
SELECT 'audit.append_only_by_privilege', COUNT(*) = 0, 1, COALESCE(LISTAGG(grantee || ':' || privilege_type, ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE table_name IN ('AUDIT_LOG', 'MERCHANT_SUMMARIES') AND privilege_type IN ('UPDATE', 'DELETE', 'TRUNCATE')
  AND grantee IN ('DSP_DEV_PIPELINE_ROLE', 'DSP_DEV_ANALYST_ROLE', 'DSP_DEV_AUDITOR_ROLE')
UNION ALL
SELECT 'observability.ai_cost_loaded_and_reconciles',
       ABS(SUM(credits) - (SELECT SUM(credits) FROM DISPUTE_TRIAGE_DEV.AUDIT.AI_COST_DAILY)) < 1e-9 AND SUM(credits) > 0
       AND COUNT(DISTINCT function_name) >= 3,
       COUNT(*), 'credits=' || ROUND(SUM(credits), 6) || ' functions=' || LISTAGG(DISTINCT function_name, ',')
FROM DISPUTE_TRIAGE_DEV.SERVING.V_DASH_AI_COST
UNION ALL
SELECT 'observability.drift_check_logged', COUNT(*) > 0 AND COUNT_IF(status NOT IN ('OK', 'DRIFT', 'INSUFFICIENT_DATA')) = 0,
       COUNT(*), LISTAGG(DISTINCT status, ',') FROM DISPUTE_TRIAGE_DEV.AUDIT.DRIFT_CHECKS
UNION ALL
SELECT 'observability.deadline_dashboard_covers_all_lanes',
       SUM(disputes) = (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES)
       AND SUM(contact_deadlines) = (SELECT COUNT_IF(vulnerable_flag) FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES),
       COUNT(*), 'contact deadlines=' || SUM(contact_deadlines) FROM DISPUTE_TRIAGE_DEV.SERVING.V_DASH_DEADLINES
UNION ALL
SELECT 'merchant.summaries_cover_every_eligible_merchant',
       (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.SERVING.V_MERCHANT_PATTERNS) =
       (SELECT COUNT(*) FROM (SELECT w.merchant_name FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES r
                               JOIN DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE w ON w.intake_id = r.intake_id
                               WHERE w.merchant_name IS NOT NULL AND NOT r.injection_detected AND r.call_id IS NOT NULL
                               GROUP BY 1 HAVING COUNT(*) >= (SELECT thresholds:merchant_summary_min_disputes::INT
                                                               FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG)))
       AND COUNT(*) > 0, COUNT(*), COUNT(*) || ' summaries'
FROM DISPUTE_TRIAGE_DEV.ENRICH.MERCHANT_SUMMARIES WHERE error IS NULL
UNION ALL
SELECT 'merchant.idempotent_one_summary_per_input_set', COUNT(*) = COUNT(DISTINCT merchant_name, input_hash) AND COUNT(*) > 0, COUNT(*),
       (COUNT(*) - COUNT(DISTINCT merchant_name, input_hash)) || ' duplicates'
FROM DISPUTE_TRIAGE_DEV.ENRICH.MERCHANT_SUMMARIES
UNION ALL
SELECT 'merchant.second_run_made_zero_calls', ai_calls = 0 AND status = 'OK', 1, 'last run ai_calls=' || ai_calls
FROM DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS WHERE step = 'MERCHANT_SUMMARY' AND status = 'OK'
QUALIFY ROW_NUMBER() OVER (ORDER BY logged_at DESC) = 1
UNION ALL
-- Informational only: routing and evaluation code never reads the summaries.
SELECT 'merchant.never_read_by_routing', COUNT_IF(CONTAINS(UPPER(d), 'MERCHANT_SUMMARIES')) = 0, COUNT(*),
       LISTAGG(p || '=' || IFF(CONTAINS(UPPER(d), 'MERCHANT_SUMMARIES'), 'reads summaries', 'clean'), ',')
FROM (SELECT 'SP_ROUTE' p, GET_DDL('procedure', 'DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE()') d
      UNION ALL SELECT 'ROUTE_LANE', GET_DDL('function', 'DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_LANE(OBJECT, VARIANT)')
      UNION ALL SELECT 'ROUTE_FEATURES', GET_DDL('function', 'DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_FEATURES(VARCHAR)'));

SHOW ALERTS IN SCHEMA DISPUTE_TRIAGE_DEV.AUDIT;
SELECT 'observability.drift_alert_suspended' test_name, COUNT_IF("state" <> 'suspended') = 0 AND COUNT(*) = 1 passed,
       COUNT(*) rows_checked, LISTAGG("name" || ':' || "state", ',') detail FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- Summary text is masked like a narrative: AUDITOR sees hashes.
GRANT USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.ENRICH TO ROLE DSP_DEV_AUDITOR_ROLE;
USE ROLE DSP_DEV_AUDITOR_ROLE;
SELECT 'merchant.summary_masked_for_auditor' test_name, COUNT_IF(NOT STARTSWITH(summary, 'HASH:')) = 0 AND COUNT(*) > 0 passed,
       COUNT(*) rows_checked, COUNT_IF(STARTSWITH(summary, 'HASH:')) || ' hashed' detail
FROM DISPUTE_TRIAGE_DEV.SERVING.V_MERCHANT_PATTERNS;
USE ROLE DSP_DEV_ADMIN_ROLE;
REVOKE USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.ENRICH FROM ROLE DSP_DEV_AUDITOR_ROLE;

-- Overrides: invalid input rejected; fraud/vulnerable cannot be pushed into automation;
-- a valid override is recorded with actor and never alters routes.
USE ROLE DSP_DEV_ANALYST_ROLE;
CALL DISPUTE_TRIAGE_DEV.SERVING.SP_RECORD_OVERRIDE('DSP-DEV-00001', 'approve_refund', 'should be rejected by validation');
SELECT 'override.rejects_invalid_lane' test_name, $1:status::STRING = 'ERROR' passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
CALL DISPUTE_TRIAGE_DEV.SERVING.SP_RECORD_OVERRIDE('DSP-DEV-00001', 'standard', 'short');
SELECT 'override.requires_reason' test_name, $1:status::STRING = 'ERROR' passed, 1 rows_checked, $1::STRING detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
USE ROLE DSP_DEV_ADMIN_ROLE;
EXECUTE IMMEDIATE $$
DECLARE fraud_id STRING; safe_id STRING; r1 VARIANT; res RESULTSET;
BEGIN
  SELECT MIN(dispute_id) INTO :fraud_id FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES WHERE primary_lane = 'fraud_ops';
  SELECT MIN(dispute_id) INTO :safe_id FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES
   WHERE primary_lane = 'needs_human' AND NOT vulnerable_flag AND NOT injection_detected
     AND NOT ARRAY_CONTAINS('unauthorized_claim'::VARIANT, reasons) AND NOT ARRAY_CONTAINS('first_party_fraud_threshold'::VARIANT, reasons);
  USE ROLE DSP_DEV_ANALYST_ROLE;
  r1 := (CALL DISPUTE_TRIAGE_DEV.SERVING.SP_RECORD_OVERRIDE(:fraud_id, 'fast_track', 'TEST: must be refused for fraud (test_08)'));
  -- Records one TEST override per run (AUDIT_LOG is append-only; filter with override_reason LIKE 'TEST:%').
  CALL DISPUTE_TRIAGE_DEV.SERVING.SP_RECORD_OVERRIDE(:safe_id, 'standard', 'TEST: analyst override path check (test_08)');
  USE ROLE DSP_DEV_ADMIN_ROLE;
  res := (SELECT 'override.refuses_fraud_into_automation' test_name, :r1:status::STRING = 'REFUSED' passed, 1 rows_checked,
                 :fraud_id || ': ' || :r1::STRING detail
          UNION ALL
          SELECT 'override.recorded_with_actor_and_route_unchanged',
                 COUNT(*) >= 1 AND COUNT_IF(actor IS NULL OR override_from IS NULL OR actor_role <> 'DSP_DEV_ANALYST_ROLE') = 0
                 AND (SELECT primary_lane FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES WHERE dispute_id = :safe_id) = ANY_VALUE(override_from),
                 COUNT(*), 'from=' || ANY_VALUE(override_from) || ' to=' || ANY_VALUE(lane)
          FROM DISPUTE_TRIAGE_DEV.AUDIT.AUDIT_LOG
          WHERE event_type = 'OVERRIDE' AND dispute_id = :safe_id AND STARTSWITH(override_reason, 'TEST:')
          UNION ALL
          SELECT 'override.refused_attempt_not_logged', COUNT(*) = 0, 1, COUNT(*) || ' OVERRIDE events for the refused fraud dispute'
          FROM DISPUTE_TRIAGE_DEV.AUDIT.AUDIT_LOG WHERE event_type = 'OVERRIDE' AND dispute_id = :fraud_id AND lane = 'fast_track');
  RETURN TABLE(res);
END;
$$;

-- Dashboards are readable by AUDITOR and expose no PII or dispute text.
USE ROLE DSP_DEV_AUDITOR_ROLE;
SELECT 'serving.auditor_reads_dashboards' test_name, COUNT(*) > 0 passed, COUNT(*) rows_checked, 'lane mix rows' detail
FROM DISPUTE_TRIAGE_DEV.SERVING.V_DASH_LANE_MIX;
USE ROLE DSP_DEV_ADMIN_ROLE;
SELECT 'serving.dashboards_have_no_text_or_pii_columns' test_name,
       COUNT_IF(column_name ILIKE ANY ('%narrative%', '%text_en%', '%draft%', '%email%', '%phone%', '%customer%', '%address%',
                                       '%account%', '%card%', '%summary%')) = 0 AND COUNT(*) > 0 passed,
       COUNT(*) rows_checked,
       COALESCE(LISTAGG(IFF(column_name ILIKE ANY ('%narrative%', '%text_en%', '%draft%', '%email%', '%phone%', '%customer%', '%address%',
                                                   '%account%', '%card%', '%summary%'), table_name || '.' || column_name, NULL), ','), 'none') detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.COLUMNS WHERE table_schema = 'SERVING' AND table_name LIKE 'V_DASH%';
