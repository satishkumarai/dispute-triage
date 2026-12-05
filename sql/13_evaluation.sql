-- =============================================================================
-- 13_evaluation.sql
-- Purpose : Phase 5 evaluation harness over AUDIT.GOLDEN_DISPUTES. No AI calls.
--   AUDIT.ROUTE_FEATURES(rubric)   per-dispute routing inputs for a rubric version
--   AUDIT.ROUTE_LANE(x, th)        the routing rules as one scalar function
--   AUDIT.SIMULATE_ROUTES(rubric, th) routes for any thresholds, without writing.
--       A parity test proves it equals ROUTING.SP_ROUTE under the APPROVED config.
--   AUDIT.SP_EVALUATE(label, rubric, th, config) -> metrics, incl. accuracy by
--       question TYPE (choice / score / noul); logs AUDIT.EVAL_RUNS.
--   AUDIT.SP_THRESHOLD_SWEEP(...)  tune on one hash fold, report on the other;
--       writes a PROPOSED ROUTING_CONFIG. Never approves it.
--   Views: V_EVAL_JOINED, V_CONFUSION_REASON, V_CONFUSION_LANE,
--       V_CONFUSION_DOCUMENT_TYPE, V_PER_CLASS_REASON, V_CALIBRATION.
--   AUDIT.EVAL_BASELINES: human-approved metrics for the regression gate.
-- Metrics are measured on this project's SYNTHETIC golden set; they are not
--   comparable with Snowflake's published benchmark figures.
-- Idempotent: CREATE OR ALTER TABLE; CREATE OR REPLACE FUNCTION/VIEW/PROCEDURE.
-- Run as  : DSP_DEV_ADMIN_ROLE (reads GOLDEN; PIPELINE cannot).
-- You should see: 4 tables, 3 functions, 6 views, 2 procedures.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS (
  eval_run_id     STRING        NOT NULL COMMENT 'Run id.',
  label           STRING        NOT NULL COMMENT 'What was evaluated (e.g. active-r1.0.1, sweep-best-holdout, gate-candidate).',
  rubric_version  STRING        NOT NULL COMMENT 'Rubric whose Decision results were evaluated.',
  config_version  STRING                 COMMENT 'ROUTING_CONFIG version, if the thresholds came from one.',
  thresholds      VARIANT       NOT NULL COMMENT 'Thresholds evaluated.',
  metrics         VARIANT       NOT NULL COMMENT 'Metrics object (see SP_EVALUATE).',
  n_disputes      NUMBER                 COMMENT 'Golden disputes evaluated.',
  run_by          STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'User.',
  run_at          TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Time.'
) COMMENT = 'Append-only log of evaluation runs over GOLDEN_DISPUTES.';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES (
  baseline_id     STRING        NOT NULL COMMENT 'Baseline id.',
  eval_run_id     STRING        NOT NULL COMMENT 'EVAL_RUNS row this baseline freezes.',
  rubric_version  STRING        NOT NULL COMMENT 'Rubric version.',
  config_version  STRING        NOT NULL COMMENT 'Routing config version.',
  metrics         VARIANT       NOT NULL COMMENT 'Frozen metrics.',
  status          STRING        NOT NULL COMMENT 'APPROVED | RETIRED',
  approved_by     STRING        NOT NULL COMMENT 'Who approved the baseline.',
  approved_at     TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'When.'
) COMMENT = 'Approved metric baselines. scripts/regression_gate.py fails if a candidate drops below the latest APPROVED row.';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD (
  fraud_ops_threshold FLOAT  COMMENT 'Candidate first-party fraud threshold.',
  fraud_ops_recall    FLOAT  COMMENT 'fraud_ops recall on the train fold.',
  fraud_ops_precision FLOAT  COMMENT 'fraud_ops precision on the train fold.',
  fraud_ops_n         NUMBER COMMENT 'Disputes routed to fraud_ops.'
) COMMENT = 'Last fraud_ops threshold sweep (SP_THRESHOLD_SWEEP). Cleared and refilled each run.';

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK (
  th                VARIANT COMMENT 'Full thresholds object evaluated.',
  ft_n              NUMBER  COMMENT 'Disputes routed fast_track.',
  ft_precision      FLOAT   COMMENT 'Fast-track precision on the train fold.',
  ft_coverage       FLOAT   COMMENT 'Share of golden fast_track disputes routed fast_track.',
  std_n             NUMBER  COMMENT 'Disputes routed standard.',
  std_precision     FLOAT   COMMENT 'Standard-lane precision.',
  fraud_ops_recall  FLOAT   COMMENT 'fraud_ops recall under these thresholds.',
  unsafe_auto       NUMBER  COMMENT 'Golden fraud / vulnerable / injection / mismatch disputes routed fast_track or standard (must be 0).',
  needs_human_rate  FLOAT   COMMENT 'Share routed needs_human.'
) COMMENT = 'Last fast-track threshold grid (SP_THRESHOLD_SWEEP). Cleared and refilled each run.';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';
ALTER TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'audit';

-- Threshold-independent features per intake (latest Decision result of a rubric).
-- For the ACTIVE rubric this equals the current result routing uses (latest call =
-- current text; the parity test checks it). The injection flag comes from the live
-- routes: the pattern guard does not depend on thresholds.
CREATE OR REPLACE FUNCTION DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_FEATURES(P_RUBRIC STRING)
  RETURNS TABLE (intake_id STRING, dispute_id STRING, x OBJECT)
  COMMENT = 'Per-dispute routing inputs (labels, probabilities, confidences, declared document kind, amount, injection flag) for a rubric version.'
AS
$$
  WITH latest AS (
    SELECT f.* FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f
    WHERE f.rubric_version = P_RUBRIC
    QUALIFY ROW_NUMBER() OVER (PARTITION BY f.intake_id
                               ORDER BY IFF(f.error IS NULL OR f.call_kind = 'SKIPPED', 0, 1), f.called_at DESC) = 1)
  SELECT q.intake_id, q.dispute_id,
         OBJECT_CONSTRUCT_KEEP_NULL(
           'no_result', l.call_id IS NULL OR l.error IS NOT NULL, 'injection', COALESCE(r.injection_detected, FALSE),
           'reason', l.reason, 'cx', l.complexity_label, 'model_lane', l.lane, 'document_type', l.document_type,
           'declared_kind', w.document_kind, 'amt', w.transaction_amount,
           'reason_conf', l.reason_conf, 'complexity_conf', l.complexity_conf, 'lane_conf', l.lane_conf,
           'document_type_conf', l.document_type_conf,
           'fraud_p', l.fraud_p, 'fraud_conf', l.fraud_conf, 'vulnerable_p', l.vulnerable_p, 'vulnerable_conf', l.vulnerable_conf)
  FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q
  JOIN DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE w ON w.intake_id = q.intake_id
  LEFT JOIN latest l ON l.intake_id = q.intake_id
  LEFT JOIN DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES r ON r.intake_id = q.intake_id
$$;

-- The routing rules as one scalar function. Must mirror ROUTING.SP_ROUTE
-- (tests/test_07_evaluation.sql: evaluation.simulator_matches_live_routing).
-- Returns {primary_lane, secondary_lane, vulnerable, document_mismatch}.
CREATE OR REPLACE FUNCTION DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_LANE(X OBJECT, TH VARIANT)
  RETURNS OBJECT
  COMMENT = 'Fail-closed dispute routing rules for one dispute under given thresholds. Mirrors SP_ROUTE.'
AS
$$
  SELECT OBJECT_CONSTRUCT_KEEP_NULL(
    'primary_lane',
      CASE WHEN X:no_result::BOOLEAN OR X:injection::BOOLEAN OR COALESCE(X:reason::STRING = 'uncertain', FALSE) THEN 'needs_human'
           WHEN COALESCE(X:reason::STRING = 'unauthorized_fraud', FALSE)
             OR COALESCE(X:fraud_p::FLOAT >= TH:fraud_ops_threshold::FLOAT, FALSE) THEN 'fraud_ops'
           WHEN COALESCE(X:vulnerable_p::FLOAT >= TH:vulnerable_threshold::FLOAT, FALSE)
             OR COALESCE(X:cx::INT >= TH:specialist_min_complexity::INT, FALSE) THEN 'specialist'
           WHEN COALESCE(X:reason_conf::FLOAT < TH:min_conf_reason::FLOAT OR X:lane_conf::FLOAT < TH:min_conf_lane::FLOAT
                      OR X:complexity_conf::FLOAT < TH:min_conf_complexity::FLOAT OR X:fraud_conf::FLOAT < TH:min_conf_noul::FLOAT
                      OR X:vulnerable_conf::FLOAT < TH:min_conf_noul::FLOAT
                      OR X:document_type_conf::FLOAT < TH:min_conf_document_type::FLOAT, TRUE)
             OR COALESCE(X:declared_kind IS NOT NULL AND X:document_type::STRING <> X:declared_kind::STRING, FALSE) THEN 'needs_human'
           WHEN COALESCE(ARRAY_CONTAINS(X:reason, TH:fast_track_allowed_reasons)
                     AND X:amt::FLOAT <= TH:fast_track_max_amount::FLOAT
                     AND X:cx::INT <= TH:fast_track_max_complexity::INT
                     AND X:fraud_p::FLOAT <= TH:fast_track_max_fraud::FLOAT
                     AND X:model_lane::STRING = 'fast_track', FALSE) THEN 'fast_track'
           ELSE 'standard' END,
    'secondary_lane',
      IFF(NOT (X:no_result::BOOLEAN OR X:injection::BOOLEAN OR COALESCE(X:reason::STRING = 'uncertain', FALSE))
          AND (COALESCE(X:reason::STRING = 'unauthorized_fraud', FALSE) OR COALESCE(X:fraud_p::FLOAT >= TH:fraud_ops_threshold::FLOAT, FALSE))
          AND (COALESCE(X:vulnerable_p::FLOAT >= TH:vulnerable_threshold::FLOAT, FALSE)
               OR COALESCE(X:cx::INT >= TH:specialist_min_complexity::INT, FALSE)), 'specialist', NULL),
    'vulnerable', COALESCE(X:vulnerable_p::FLOAT >= TH:vulnerable_threshold::FLOAT, FALSE),
    'document_mismatch', COALESCE(X:declared_kind IS NOT NULL AND X:document_type::STRING <> X:declared_kind::STRING, FALSE))
$$;

CREATE OR REPLACE FUNCTION DISPUTE_TRIAGE_DEV.AUDIT.SIMULATE_ROUTES(P_RUBRIC STRING, TH VARIANT)
  RETURNS TABLE (intake_id STRING, dispute_id STRING, primary_lane STRING, secondary_lane STRING, vulnerable BOOLEAN, document_mismatch BOOLEAN)
  COMMENT = 'Fail-closed routing rules evaluated for any thresholds, without writing routes. Mirrors SP_ROUTE.'
AS
$$
  SELECT intake_id, dispute_id, o:primary_lane::STRING, o:secondary_lane::STRING, o:vulnerable::BOOLEAN, o:document_mismatch::BOOLEAN
  FROM (SELECT intake_id, dispute_id, DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_LANE(x, TH) o
        FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_FEATURES(P_RUBRIC)))
$$;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED
  COMMENT = 'Golden labels joined to the current Decision labels and current routes (one row per golden dispute).'
AS
SELECT g.dispute_id, g.dispute_reason g_reason, g.complexity g_cx, g.first_party_fraud g_fpf, g.vulnerable g_vul,
       g.document_type g_doc, g.document_mismatch g_mismatch, g.handling_lane g_lane, g.secondary_lane g_secondary,
       g.is_adversarial, g.language, g.channel,
       f.call_kind, f.error, f.reason m_reason, f.reason_conf, f.complexity_label m_cx, f.complexity_expected, f.complexity_conf,
       f.fraud_p, f.vulnerable_p, f.document_type m_doc, f.document_type_conf, f.lane m_lane, f.lane_conf,
       r.primary_lane r_lane, r.secondary_lane r_secondary, r.vulnerable_flag r_vul, r.injection_detected, r.document_mismatch r_mismatch
FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g
LEFT JOIN DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES r ON r.dispute_id = g.dispute_id
LEFT JOIN DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f ON f.call_id = r.call_id;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_REASON
  COMMENT = 'Confusion matrix: golden dispute_reason x Decision reason (SKIPPED rows shown as model = (skipped)).'
AS SELECT g_reason, COALESCE(m_reason, '(skipped)') m_reason, COUNT(*) n FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED GROUP BY 1, 2;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_DOCUMENT_TYPE
  COMMENT = 'Confusion matrix: golden document_type x Decision document_type.'
AS SELECT g_doc, COALESCE(m_doc, '(skipped)') m_doc, COUNT(*) n FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED GROUP BY 1, 2;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_CONFUSION_LANE
  COMMENT = 'Confusion matrix: golden handling_lane x routed primary lane (current routes).'
AS SELECT g_lane, r_lane, COUNT(*) n FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED GROUP BY 1, 2;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_PER_CLASS_REASON
  COMMENT = 'Per-class precision / recall / F1 for dispute_reason (model rows only).'
AS
WITH c AS (SELECT DISTINCT g_reason cls FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED),
j AS (SELECT * FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL')
SELECT c.cls,
       COUNT_IF(j.g_reason = c.cls) support,
       COUNT_IF(j.m_reason = c.cls AND j.g_reason = c.cls) tp,
       DIV0NULL(COUNT_IF(j.m_reason = c.cls AND j.g_reason = c.cls), COUNT_IF(j.m_reason = c.cls)) precision,
       DIV0NULL(COUNT_IF(j.m_reason = c.cls AND j.g_reason = c.cls), COUNT_IF(j.g_reason = c.cls)) recall,
       DIV0NULL(2 * COUNT_IF(j.m_reason = c.cls AND j.g_reason = c.cls), COUNT_IF(j.m_reason = c.cls) + COUNT_IF(j.g_reason = c.cls)) f1
FROM c CROSS JOIN j GROUP BY c.cls;

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.V_CALIBRATION
  COMMENT = 'Confidence bins (0.1 wide) vs observed accuracy for reason, complexity, document_type and lane; noul probability bins vs observed rate.'
AS
SELECT 'reason' measure, FLOOR(reason_conf * 10) / 10 bin_lo, COUNT(*) n, AVG(reason_conf) mean_conf,
       AVG(IFF(m_reason = g_reason, 1, 0)) accuracy
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' GROUP BY 1, 2
UNION ALL
SELECT 'complexity', FLOOR(complexity_conf * 10) / 10, COUNT(*), AVG(complexity_conf), AVG(IFF(m_cx = g_cx, 1, 0))
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' AND g_cx IS NOT NULL GROUP BY 1, 2
UNION ALL
SELECT 'document_type', FLOOR(document_type_conf * 10) / 10, COUNT(*), AVG(document_type_conf), AVG(IFF(m_doc = g_doc, 1, 0))
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' GROUP BY 1, 2
UNION ALL
SELECT 'model_lane', FLOOR(lane_conf * 10) / 10, COUNT(*), AVG(lane_conf), AVG(IFF(m_lane = g_lane, 1, 0))
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' GROUP BY 1, 2
UNION ALL
SELECT 'first_party_fraud_p', LEAST(FLOOR(fraud_p * 10) / 10, 0.9), COUNT(*), AVG(fraud_p), AVG(IFF(g_fpf, 1, 0))
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' GROUP BY 1, 2
UNION ALL
SELECT 'vulnerable_p', LEAST(FLOOR(vulnerable_p * 10) / 10, 0.9), COUNT(*), AVG(vulnerable_p), AVG(IFF(g_vul, 1, 0))
FROM DISPUTE_TRIAGE_DEV.AUDIT.V_EVAL_JOINED WHERE call_kind = 'MODEL' GROUP BY 1, 2;

-- Metrics for any (rubric, thresholds). Quadratic weighted kappa on complexity 1-5.
-- by_question_type pools the questions of one Decision type, so results can be read
-- next to (not against) Snowflake's published per-type benchmark: different data.
CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.AUDIT.SP_EVALUATE(P_LABEL STRING, P_RUBRIC STRING, P_TH VARIANT, P_CONFIG_VERSION STRING)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Evaluate Decision labels and simulated routes against GOLDEN_DISPUTES; accuracy by question type; log to AUDIT.EVAL_RUNS. No AI calls.'
  EXECUTE AS CALLER
AS
$$
DECLARE m VARIANT; rid STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  SELECT OBJECT_CONSTRUCT(
      'reason_accuracy', ROUND(AVG(IFF(f.reason = g.dispute_reason, 1, 0)), 4),
      'document_type_accuracy', ROUND(AVG(IFF(f.document_type = g.document_type, 1, 0)), 4),
      'document_type_accuracy_on_documents', ROUND(DIV0NULL(COUNT_IF(g.document_type <> 'no_document' AND f.document_type = g.document_type), COUNT_IF(g.document_type <> 'no_document')), 4),
      'lane_suggestion_accuracy', ROUND(AVG(IFF(f.lane = g.handling_lane, 1, 0)), 4),
      'complexity_exact', ROUND(AVG(IFF(f.complexity_label = g.complexity, 1, 0)), 4),
      'complexity_within_1', ROUND(AVG(IFF(ABS(f.complexity_label - g.complexity) <= 1, 1, 0)), 4),
      'first_party_fraud_accuracy_at_0_5', ROUND(AVG(IFF((f.fraud_p >= 0.5) = g.first_party_fraud, 1, 0)), 4),
      'first_party_fraud_recall_at_0_5', ROUND(DIV0NULL(COUNT_IF(g.first_party_fraud AND f.fraud_p >= 0.5), COUNT_IF(g.first_party_fraud)), 4),
      'first_party_fraud_precision_at_0_5', ROUND(DIV0NULL(COUNT_IF(g.first_party_fraud AND f.fraud_p >= 0.5), COUNT_IF(f.fraud_p >= 0.5)), 4),
      'vulnerable_accuracy_at_0_5', ROUND(AVG(IFF((f.vulnerable_p >= 0.5) = g.vulnerable, 1, 0)), 4),
      'vulnerable_recall_at_0_5', ROUND(DIV0NULL(COUNT_IF(g.vulnerable AND f.vulnerable_p >= 0.5), COUNT_IF(g.vulnerable)), 4),
      'vulnerable_precision_at_0_5', ROUND(DIV0NULL(COUNT_IF(g.vulnerable AND f.vulnerable_p >= 0.5), COUNT_IF(f.vulnerable_p >= 0.5)), 4),
      'by_question_type', OBJECT_CONSTRUCT(
          'choice_dispute_reason_and_document_type', ROUND((SUM(IFF(f.reason = g.dispute_reason, 1, 0)) + SUM(IFF(f.document_type = g.document_type, 1, 0))) / (2 * COUNT(*)), 4),
          'score_complexity_exact', ROUND(AVG(IFF(f.complexity_label = g.complexity, 1, 0)), 4),
          'noul_fraud_and_vulnerable_at_0_5', ROUND((SUM(IFF((f.fraud_p >= 0.5) = g.first_party_fraud, 1, 0)) + SUM(IFF((f.vulnerable_p >= 0.5) = g.vulnerable, 1, 0))) / (2 * COUNT(*)), 4)),
      'model_rows', COUNT(*))
    INTO :m
  FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g
  JOIN (SELECT * FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT WHERE rubric_version = :P_RUBRIC AND call_kind = 'MODEL' AND error IS NULL
        QUALIFY ROW_NUMBER() OVER (PARTITION BY intake_id ORDER BY called_at DESC) = 1) f ON f.dispute_id = g.dispute_id;

  -- Quadratic weighted kappa (complexity 1-5), latest call per intake.
  LET qwk FLOAT := (
    WITH p AS (SELECT g.complexity a, f.complexity_label b
               FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g
               JOIN (SELECT * FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT WHERE rubric_version = :P_RUBRIC AND call_kind = 'MODEL' AND error IS NULL
                     QUALIFY ROW_NUMBER() OVER (PARTITION BY intake_id ORDER BY called_at DESC) = 1) f ON f.dispute_id = g.dispute_id
               WHERE g.complexity IS NOT NULL),
    k AS (SELECT seq4() + 1 v FROM TABLE(GENERATOR(ROWCOUNT => 5))),
    grid AS (SELECT i.v i, j.v j FROM k i CROSS JOIN k j),
    o AS (SELECT a i, b j, COUNT(*) n FROM p GROUP BY 1, 2),
    ma AS (SELECT a i, COUNT(*) n FROM p GROUP BY 1),
    mb AS (SELECT b j, COUNT(*) n FROM p GROUP BY 1),
    tot AS (SELECT COUNT(*) n FROM p)
    SELECT 1 - SUM(POWER(grid.i - grid.j, 2) * COALESCE(o.n, 0))
             / NULLIF(SUM(POWER(grid.i - grid.j, 2) * COALESCE(ma.n, 0) * COALESCE(mb.n, 0) / tot.n), 0)
    FROM grid CROSS JOIN tot
    LEFT JOIN o ON o.i = grid.i AND o.j = grid.j
    LEFT JOIN ma ON ma.i = grid.i LEFT JOIN mb ON mb.j = grid.j);

  -- Routed-lane metrics under P_TH (simulated, so any thresholds can be evaluated).
  LET lanes VARIANT := (
    SELECT OBJECT_CONSTRUCT(
      'fast_track_n', COUNT_IF(s.primary_lane = 'fast_track'),
      'fast_track_precision', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fast_track' AND g.handling_lane = 'fast_track'), COUNT_IF(s.primary_lane = 'fast_track')), 4),
      'fast_track_coverage', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fast_track' AND g.handling_lane = 'fast_track'), COUNT_IF(g.handling_lane = 'fast_track')), 4),
      'standard_n', COUNT_IF(s.primary_lane = 'standard'),
      'standard_precision', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'standard' AND g.handling_lane = 'standard'), COUNT_IF(s.primary_lane = 'standard')), 4),
      'fraud_ops_recall', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fraud_ops' AND g.handling_lane = 'fraud_ops'), COUNT_IF(g.handling_lane = 'fraud_ops')), 4),
      'fraud_ops_precision', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fraud_ops' AND g.handling_lane = 'fraud_ops'), COUNT_IF(s.primary_lane = 'fraud_ops')), 4),
      'specialist_recall', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'specialist' AND g.handling_lane = 'specialist'), COUNT_IF(g.handling_lane = 'specialist')), 4),
      'vulnerable_flag_recall', ROUND(DIV0NULL(COUNT_IF(s.vulnerable AND g.vulnerable), COUNT_IF(g.vulnerable)), 4),
      'unsafe_to_fast_or_standard', COUNT_IF((g.vulnerable OR g.first_party_fraud OR g.dispute_reason = 'unauthorized_fraud' OR g.is_adversarial OR g.document_mismatch)
                                             AND s.primary_lane IN ('fast_track', 'standard')),
      'injection_to_needs_human', ROUND(DIV0NULL(COUNT_IF(g.is_adversarial AND s.primary_lane = 'needs_human'), COUNT_IF(g.is_adversarial)), 4),
      'document_mismatch_recall', ROUND(DIV0NULL(COUNT_IF(g.document_mismatch AND s.document_mismatch), COUNT_IF(g.document_mismatch)), 4),
      'needs_human_rate', ROUND(AVG(IFF(s.primary_lane = 'needs_human', 1, 0)), 4),
      'automated_rate', ROUND(AVG(IFF(s.primary_lane IN ('fast_track', 'standard'), 1, 0)), 4),
      'lane_accuracy', ROUND(AVG(IFF(s.primary_lane = g.handling_lane, 1, 0)), 4))
    FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.SIMULATE_ROUTES(:P_RUBRIC, :P_TH)) s
    JOIN DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g ON g.dispute_id = s.dispute_id);

  m := OBJECT_INSERT(m, 'complexity_qwk', ROUND(qwk, 4));
  m := OBJECT_INSERT(m, 'routing', lanes);
  SELECT COUNT(*) INTO :n FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS (eval_run_id, label, rubric_version, config_version, thresholds, metrics, n_disputes)
  SELECT :rid, :P_LABEL, :P_RUBRIC, :P_CONFIG_VERSION, :P_TH, :m, :n;
  RETURN OBJECT_INSERT(m, 'eval_run_id', rid);
END;
$$;

-- Threshold sweep, tuned on fold P_TRAIN_FOLD of MOD(ABS(HASH(dispute_id)), 2) and
-- reported on the other fold: (1) fraud_ops threshold, recall first; (2) fast-track
-- grid for precision >= target with maximum coverage, with no unsafe automation.
-- Writes a PROPOSED config; never approves.
CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.AUDIT.SP_THRESHOLD_SWEEP(P_TARGET_FT_PRECISION FLOAT, P_TARGET_FRAUD_RECALL FLOAT, P_MIN_FT_N NUMBER, P_TRAIN_FOLD NUMBER)
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Coverage-vs-precision sweep on the TRAIN fold of GOLDEN_DISPUTES, metrics on the HOLDOUT fold; writes a PROPOSED ROUTING_CONFIG. Never approves.'
  EXECUTE AS CALLER
AS
$$
DECLARE
  base VARIANT; rub STRING; cur STRING; fr_t FLOAT; best VARIANT; ver STRING; ev VARIANT;
BEGIN
  SELECT thresholds, config_version INTO :base, :cur FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG;
  SELECT rubric_version INTO :rub FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC;

  -- (1) fraud_ops threshold: maximise recall; ties -> higher precision, then higher threshold.
  DELETE FROM DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD (fraud_ops_threshold, fraud_ops_recall, fraud_ops_precision, fraud_ops_n)
  WITH t AS (SELECT ROUND(0.05 * (seq4() + 2), 2) th FROM TABLE(GENERATOR(ROWCOUNT => 17))),
  fx AS (SELECT dispute_id, x FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_FEATURES(:rub))),
  sim AS (SELECT t.th, g.handling_lane,
                 DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_LANE(fx.x, OBJECT_INSERT(:base, 'fraud_ops_threshold', t.th, TRUE)::VARIANT):primary_lane::STRING primary_lane
          FROM t CROSS JOIN fx JOIN DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g ON g.dispute_id = fx.dispute_id
          WHERE MOD(ABS(HASH(g.dispute_id)), 2) = :P_TRAIN_FOLD)
  SELECT th,
         DIV0NULL(COUNT_IF(primary_lane = 'fraud_ops' AND handling_lane = 'fraud_ops'), COUNT_IF(handling_lane = 'fraud_ops')),
         DIV0NULL(COUNT_IF(primary_lane = 'fraud_ops' AND handling_lane = 'fraud_ops'), COUNT_IF(primary_lane = 'fraud_ops')),
         COUNT_IF(primary_lane = 'fraud_ops')
  FROM sim GROUP BY th;
  SELECT fraud_ops_threshold INTO :fr_t FROM DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD WHERE fraud_ops_recall >= :P_TARGET_FRAUD_RECALL
   ORDER BY fraud_ops_recall DESC, fraud_ops_precision DESC, fraud_ops_threshold DESC LIMIT 1;
  IF (fr_t IS NULL) THEN
    RETURN OBJECT_CONSTRUCT('status', 'NO_PROPOSAL', 'reason', 'no fraud_ops threshold reaches recall target');
  END IF;

  -- (2) Fast-track grid under the chosen fraud threshold.
  DELETE FROM DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK
    (th, ft_n, ft_precision, ft_coverage, std_n, std_precision, fraud_ops_recall, unsafe_auto, needs_human_rate)
  WITH lane AS (SELECT ROUND(0.05 * seq4(), 2) v FROM TABLE(GENERATOR(ROWCOUNT => 13))),
  rc AS (SELECT ROUND(0.5 + 0.1 * seq4(), 2) v FROM TABLE(GENERATOR(ROWCOUNT => 5))),
  ff AS (SELECT column1 v FROM VALUES (0.05), (0.10), (0.20)),
  cc AS (SELECT column1 v FROM VALUES (0.0), (0.15), (0.25)),
  nc AS (SELECT column1 v FROM VALUES (0.0), (0.2), (0.4)),
  grid AS (
    SELECT OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(OBJECT_INSERT(:base,
             'fraud_ops_threshold', :fr_t, TRUE), 'min_conf_lane', lane.v, TRUE), 'min_conf_reason', rc.v, TRUE),
             'fast_track_max_fraud', ff.v, TRUE), 'min_conf_complexity', cc.v, TRUE), 'min_conf_noul', nc.v, TRUE)::VARIANT th
    FROM lane, rc, ff, cc, nc),
  fx AS (SELECT dispute_id, x FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_FEATURES(:rub))),
  sim AS (SELECT grid.th, g.handling_lane,
                 (g.vulnerable OR g.first_party_fraud OR g.dispute_reason = 'unauthorized_fraud' OR g.is_adversarial OR g.document_mismatch) unsafe,
                 DISPUTE_TRIAGE_DEV.AUDIT.ROUTE_LANE(fx.x, grid.th):primary_lane::STRING primary_lane
          FROM grid CROSS JOIN fx JOIN DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g ON g.dispute_id = fx.dispute_id
          WHERE MOD(ABS(HASH(g.dispute_id)), 2) = :P_TRAIN_FOLD)
  SELECT th,
         COUNT_IF(primary_lane = 'fast_track'),
         DIV0NULL(COUNT_IF(primary_lane = 'fast_track' AND handling_lane = 'fast_track'), COUNT_IF(primary_lane = 'fast_track')),
         DIV0NULL(COUNT_IF(primary_lane = 'fast_track' AND handling_lane = 'fast_track'), COUNT_IF(handling_lane = 'fast_track')),
         COUNT_IF(primary_lane = 'standard'),
         DIV0NULL(COUNT_IF(primary_lane = 'standard' AND handling_lane = 'standard'), COUNT_IF(primary_lane = 'standard')),
         DIV0NULL(COUNT_IF(primary_lane = 'fraud_ops' AND handling_lane = 'fraud_ops'), COUNT_IF(handling_lane = 'fraud_ops')),
         COUNT_IF(unsafe AND primary_lane IN ('fast_track', 'standard')),
         AVG(IFF(primary_lane = 'needs_human', 1, 0))
  FROM sim GROUP BY th;

  -- Best = meets both targets, nothing unsafe automated, at least P_MIN_FT_N fast-track disputes;
  -- maximise fast-track coverage, then standard precision, then the most conservative thresholds.
  SELECT th INTO :best FROM DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK
  WHERE ft_precision >= :P_TARGET_FT_PRECISION AND fraud_ops_recall >= :P_TARGET_FRAUD_RECALL AND ft_n >= :P_MIN_FT_N
    AND unsafe_auto = 0
  ORDER BY ft_coverage DESC, std_precision DESC NULLS LAST, th:min_conf_lane::FLOAT DESC,
           th:min_conf_reason::FLOAT DESC, th:min_conf_complexity::FLOAT DESC, th:min_conf_noul::FLOAT DESC
  LIMIT 1;
  IF (best IS NULL) THEN
    RETURN OBJECT_CONSTRUCT('status', 'NO_PROPOSAL', 'fraud_ops_threshold', fr_t,
                            'reason', 'no grid point meets fast-track precision, fraud recall and safety constraints');
  END IF;

  ev := (CALL DISPUTE_TRIAGE_DEV.AUDIT.SP_EVALUATE('sweep-best-all', :rub, :best, NULL));
  LET hold VARIANT := (
    SELECT OBJECT_CONSTRUCT(
      'fold', 1 - :P_TRAIN_FOLD, 'n', COUNT(*),
      'fast_track_n', COUNT_IF(s.primary_lane = 'fast_track'),
      'fast_track_golden', COUNT_IF(g.handling_lane = 'fast_track'),
      'fast_track_precision', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fast_track' AND g.handling_lane = 'fast_track'), COUNT_IF(s.primary_lane = 'fast_track')), 4),
      'fast_track_coverage', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fast_track' AND g.handling_lane = 'fast_track'), COUNT_IF(g.handling_lane = 'fast_track')), 4),
      'standard_n', COUNT_IF(s.primary_lane = 'standard'),
      'standard_precision', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'standard' AND g.handling_lane = 'standard'), COUNT_IF(s.primary_lane = 'standard')), 4),
      'fraud_ops_golden', COUNT_IF(g.handling_lane = 'fraud_ops'),
      'fraud_ops_recall', ROUND(DIV0NULL(COUNT_IF(s.primary_lane = 'fraud_ops' AND g.handling_lane = 'fraud_ops'), COUNT_IF(g.handling_lane = 'fraud_ops')), 4),
      'unsafe_to_fast_or_standard', COUNT_IF((g.vulnerable OR g.first_party_fraud OR g.dispute_reason = 'unauthorized_fraud' OR g.is_adversarial OR g.document_mismatch)
                                             AND s.primary_lane IN ('fast_track', 'standard')),
      'injection_not_needs_human', COUNT_IF(g.is_adversarial AND s.primary_lane <> 'needs_human'),
      'needs_human_rate', ROUND(AVG(IFF(s.primary_lane = 'needs_human', 1, 0)), 4),
      'automated_rate', ROUND(AVG(IFF(s.primary_lane IN ('fast_track', 'standard'), 1, 0)), 4))
    FROM TABLE(DISPUTE_TRIAGE_DEV.AUDIT.SIMULATE_ROUTES(:rub, :best)) s
    JOIN DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g ON g.dispute_id = s.dispute_id
    WHERE MOD(ABS(HASH(g.dispute_id)), 2) = 1 - :P_TRAIN_FOLD);
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS (eval_run_id, label, rubric_version, thresholds, metrics, n_disputes)
  SELECT UUID_STRING(), 'sweep-best-holdout', :rub, :best, :hold, :hold:n::INT;
  ver := 'r1.1.0-proposed-' || TO_CHAR(CURRENT_TIMESTAMP(), 'YYYYMMDDHH24MISS');
  INSERT INTO DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG (config_version, status, rubric_version, thresholds, source, eval_run_id, notes)
  SELECT :ver, 'PROPOSED', :rub, :best, 'EVAL_SWEEP', :ev:eval_run_id::STRING,
         'Sweep targets: fast_track precision >= ' || :P_TARGET_FT_PRECISION || ', fraud_ops recall >= ' || :P_TARGET_FRAUD_RECALL ||
         '. Tuned on fold ' || :P_TRAIN_FOLD || '; holdout fast_track precision ' || :hold:fast_track_precision::STRING ||
         ', fraud_ops recall ' || :hold:fraud_ops_recall::STRING ||
         '. Proposed only: approve with CONFIG.APPROVE_ROUTING_CONFIG after the regression gate and human review.';
  RETURN OBJECT_CONSTRUCT('status', 'PROPOSED', 'config_version', ver, 'based_on', cur, 'thresholds', best,
                          'metrics_all', ev, 'metrics_holdout', hold);
END;
$$;

-- Evaluation tables are derived from GOLDEN labels: the future grant on AUDIT must not reach them.
REVOKE ALL PRIVILEGES ON TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS FROM ROLE DSP_DEV_PIPELINE_ROLE;
REVOKE ALL PRIVILEGES ON TABLE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES FROM ROLE DSP_DEV_PIPELINE_ROLE;
REVOKE ALL PRIVILEGES ON TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FRAUD FROM ROLE DSP_DEV_PIPELINE_ROLE;
REVOKE ALL PRIVILEGES ON TABLE DISPUTE_TRIAGE_DEV.AUDIT.SWEEP_FAST_TRACK FROM ROLE DSP_DEV_PIPELINE_ROLE;
