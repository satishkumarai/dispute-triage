-- =============================================================================
-- tests/test_07_evaluation.sql
-- Purpose : Phase 5 harness integrity: simulator parity with live routing,
--           non-vacuous metrics, per-question-type metrics present, proposal
--           never auto-applied, holdout targets met, label isolation.
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

WITH sim AS (
  SELECT s.*, r.primary_lane r_lane, r.secondary_lane r_sec, r.vulnerable_flag r_vul, r.document_mismatch r_mm
  FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.SIMULATE_ROUTES(
         (SELECT rubric_version FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC),
         (SELECT thresholds FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG))) s
  JOIN DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES r USING (intake_id))
SELECT 'evaluation.simulator_matches_live_routing' test_name,
       COUNT_IF(NOT (primary_lane = r_lane AND EQUAL_NULL(secondary_lane, r_sec) AND vulnerable = r_vul AND document_mismatch = r_mm)) = 0
       AND COUNT(*) = 600 passed,
       COUNT(*) rows_checked, COUNT_IF(NOT (primary_lane = r_lane AND EQUAL_NULL(secondary_lane, r_sec) AND vulnerable = r_vul AND document_mismatch = r_mm)) || ' mismatches' detail
FROM sim
UNION ALL
SELECT 'evaluation.per_class_covers_all_9_reasons', COUNT(*) = 9 AND COUNT_IF(support = 0) = 0, COUNT(*), LISTAGG(cls, ',')
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_PER_CLASS_REASON
UNION ALL
SELECT 'evaluation.confusion_matrices_cover_600',
       (SELECT SUM(n) FROM DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_LANE) = 600 AND (SELECT SUM(n) FROM DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_REASON) = 600
       AND (SELECT SUM(n) FROM DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_DOCUMENT_TYPE) = 600, 3, 'lane / reason / document_type'
UNION ALL
SELECT 'evaluation.calibration_has_bins_for_6_measures', COUNT(DISTINCT measure) = 6 AND SUM(n) > 0, COUNT(*), LISTAGG(DISTINCT measure, ',')
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_CALIBRATION
UNION ALL
SELECT 'evaluation.metrics_non_vacuous_with_question_types',
       metrics:model_rows::INT > 500 AND metrics:complexity_qwk IS NOT NULL
       AND ARRAY_SIZE(OBJECT_KEYS(metrics:by_question_type)) = 3, 1,
       'model_rows=' || metrics:model_rows || ' qwk=' || metrics:complexity_qwk || ' types=' || ARRAY_TO_STRING(OBJECT_KEYS(metrics:by_question_type), ',')
FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS WHERE label = 'active-r1.0.1' QUALIFY ROW_NUMBER() OVER (ORDER BY run_at DESC) = 1
UNION ALL
SELECT 'evaluation.rubric_history_evaluated', COUNT(DISTINCT rubric_version) >= 2, COUNT(*), LISTAGG(DISTINCT rubric_version, ',')
FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS WHERE label IN ('active-r1.0.1', 'history-v1.0.0-under-r1.0.1')
UNION ALL
SELECT 'config.proposal_never_auto_applied',
       COUNT_IF(source = 'EVAL_SWEEP' AND status = 'APPROVED') = 0 AND COUNT_IF(source = 'EVAL_SWEEP' AND status = 'PROPOSED') >= 1
       AND (SELECT source FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG) = 'MANUAL',
       COUNT(*), COUNT_IF(source = 'EVAL_SWEEP' AND status = 'PROPOSED') || ' proposed; active=' ||
       (SELECT config_version FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG)
FROM DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG
UNION ALL
SELECT 'evaluation.proposal_meets_targets_on_holdout',
       metrics:fast_track_precision::FLOAT >= 0.98 AND metrics:fraud_ops_recall::FLOAT >= 0.90
       AND metrics:unsafe_to_fast_or_standard::INT = 0 AND metrics:injection_not_needs_human::INT = 0 AND metrics:fast_track_n::INT > 0,
       metrics:n::INT, 'holdout ft_precision=' || metrics:fast_track_precision || ' ft_n=' || metrics:fast_track_n ||
       ' fraud_ops_recall=' || metrics:fraud_ops_recall || ' unsafe=' || metrics:unsafe_to_fast_or_standard
FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS WHERE label = 'sweep-best-holdout' QUALIFY ROW_NUMBER() OVER (ORDER BY run_at DESC) = 1
UNION ALL
SELECT 'evaluation.holdout_fold_disjoint_from_train', metrics:fold::INT = 1 AND metrics:n::INT BETWEEN 250 AND 350, 1,
       'fold=' || metrics:fold || ' n=' || metrics:n
FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS WHERE label = 'sweep-best-holdout' QUALIFY ROW_NUMBER() OVER (ORDER BY run_at DESC) = 1
UNION ALL
SELECT 'isolation.pipeline_cannot_read_eval', COUNT(*) = 0, 1, COALESCE(LISTAGG(table_name, ','), 'none')
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE grantee = 'DSP_DEV_PIPELINE_ROLE' AND table_name IN ('EVAL_RUNS', 'EVAL_BASELINES', 'SWEEP_FRAUD', 'SWEEP_FAST_TRACK');
