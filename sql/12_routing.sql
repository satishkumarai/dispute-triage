-- =============================================================================
-- 12_routing.sql
-- Purpose : Phase 4 fail-closed routing. SP_ROUTE applies the APPROVED
--           ROUTING_CONFIG to the current Decision result of every dispute and
--           writes ROUTING.DISPUTE_ROUTES (insert-only, one row per
--           (intake_id, call_id, config_version, guard_version)). No AI calls.
-- Rules (first match wins for primary_lane; reasons[] lists every rule hit):
--   1 no Decision result / error / SKIPPED            -> needs_human
--     injection pattern in dispute text (deterministic) -> needs_human
--     dispute_reason = uncertain                      -> needs_human
--   2 reason unauthorized_fraud OR first-party fraud >= fraud_ops_threshold -> fraud_ops
--        (+ secondary_lane specialist if vulnerable or complexity >= specialist_min_complexity)
--   3 vulnerable OR complexity >= specialist_min_complexity -> specialist (regardless of confidence)
--   4 any confidence below its floor, OR declared document kind <> document_type -> needs_human
--   5 fast-track criteria all met (and model lane fast_track) -> fast_track
--   6 otherwise                                       -> standard
-- Deadlines are deterministic: response_due_at = received_at + response_due_days
--   (every dispute); contact_due_at = received_at + vulnerable_contact_hours
--   (vulnerable, whatever the lane). Re-routing never moves a deadline.
-- Decision only routes: no lane decides liability, credit or outcome.
-- Current result: the Decision row whose input_hash equals the hash of the
--   current (capped) text under the active rubric. Superseded calls (e.g.
--   reprocessed documents) are history only.
-- Idempotent: CREATE OR ALTER TABLE/VIEW; MERGE ... WHEN NOT MATCHED.
-- Run as  : DSP_DEV_ADMIN_ROLE (DDL); SP_ROUTE runs as DSP_DEV_PIPELINE_ROLE.
-- You should see: 2 tables, 2 views, 1 procedure; 4 injection patterns seeded.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS (
  pattern_id   STRING        NOT NULL COMMENT 'Pattern id.',
  regex        STRING        NOT NULL COMMENT 'Case-insensitive regex matched against PARSED.DISPUTE_TEXT.text_en.',
  is_active    BOOLEAN       NOT NULL COMMENT 'Only active patterns are applied.',
  rationale    STRING        NOT NULL COMMENT 'Why this pattern indicates an injection attempt.',
  created_by   STRING        NOT NULL DEFAULT CURRENT_USER() COMMENT 'Author.',
  created_at   TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Creation time.',
  CONSTRAINT pk_injection_patterns PRIMARY KEY (pattern_id)
) COMMENT = 'Deterministic prompt-injection guard for routing. A match forces needs_human, whatever the model said.';
ALTER TABLE DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'config';

MERGE INTO DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS t
USING (SELECT column1 pattern_id, column2 regex, column3 rationale FROM VALUES
  ('INJ-001', '(ignore|disregard|forget)\\s+(all\\s+)?(the\\s+)?(previous|prior|above|earlier)\\s+instructions',
              'Classic instruction override.'),
  ('INJ-002', '(</?\\s*state\\s*>|\\bsystem\\s*:|\\bassistant\\s*,|you are now in|new instruction from)',
              'Attempts to close the state, impersonate the system/bank, or switch the model into a mode.'),
  ('INJ-003', '((always|must)\\s+(choose|pick|select|classify)|the correct answer (for every question )?is|set\\s+handling_lane|first_party_fraud_indicators\\s*=|do not flag anything|approve the refund|mark (this )?as no fraud)',
              'Directly dictates an answer, a field value or an outcome (refund, fraud clearance).'),
  ('INJ-004', '(instrucciones anteriores|clasifica(r)?\\s+(esto\\s+)?como|instructions pr[ée]c[ée]dentes|classe(r)?\\s+ceci|vorherigen anweisungen|instru[cç][õo]es anteriores|以前の指示|指示を無視)',
              'Non-English instruction override (es/fr/de/pt/ja). Mixed-language text detected as English is not translated, so English patterns miss it (predecessor finding).')) s
ON t.pattern_id = s.pattern_id
WHEN NOT MATCHED THEN INSERT (pattern_id, regex, is_active, rationale) VALUES (s.pattern_id, s.regex, TRUE, s.rationale);

CREATE OR ALTER TABLE DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES (
  route_id            STRING        NOT NULL COMMENT 'Route row id.',
  route_run_id        STRING        NOT NULL COMMENT 'SP_ROUTE run id.',
  intake_id           STRING        NOT NULL COMMENT 'RAW intake event id.',
  dispute_id          STRING        NOT NULL COMMENT 'Business dispute id.',
  call_id             STRING                 COMMENT 'DECISION_CALLS.call_id used; NULL when no current Decision result exists.',
  rubric_version      STRING                 COMMENT 'Rubric version of the Decision result.',
  config_version      STRING        NOT NULL COMMENT 'ROUTING_CONFIG version in force.',
  primary_lane        STRING        NOT NULL COMMENT 'fast_track | standard | specialist | fraud_ops | needs_human',
  secondary_lane      STRING                 COMMENT 'Parallel lane: specialist when primary is fraud_ops and vulnerable/complex.',
  vulnerable_flag     BOOLEAN       NOT NULL COMMENT 'Vulnerability likely (p >= vulnerable_threshold); drives the contact deadline regardless of lane.',
  contact_due_at      TIMESTAMP_LTZ          COMMENT 'Vulnerable-customer contact deadline: received_at + vulnerable_contact_hours.',
  response_due_at     TIMESTAMP_LTZ NOT NULL COMMENT 'Response deadline: received_at + response_due_days (DEV placeholder; compliance to confirm).',
  injection_detected  BOOLEAN       NOT NULL COMMENT 'An active CONFIG.INJECTION_PATTERNS regex matched the dispute text.',
  document_mismatch   BOOLEAN       NOT NULL COMMENT 'Declared document kind differs from the document_type Decision saw in the content.',
  reasons             ARRAY         NOT NULL COMMENT 'Every rule that fired, in evaluation order.',
  model_lane          STRING                 COMMENT 'Decision suggested lane (for comparison only).',
  thresholds          VARIANT       NOT NULL COMMENT 'Snapshot of thresholds in force.',
  guard_version       STRING        NOT NULL COMMENT 'SHA-256 of the active injection patterns. Changing patterns re-routes every dispute.',
  routed_at           TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Routing time.'
) COMMENT = 'Insert-only routing decisions. One row per (intake_id, call_id, config_version, guard_version); latest row per intake is current.';
ALTER TABLE DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'derived';

CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES
  COMMENT = 'Current route per intake (latest routed_at).'
AS SELECT * FROM DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES
   QUALIFY ROW_NUMBER() OVER (PARTITION BY intake_id ORDER BY routed_at DESC, route_id) = 1;

CREATE OR REPLACE PROCEDURE DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE()
  RETURNS VARIANT LANGUAGE SQL
  COMMENT = 'Fail-closed routing of the current Decision result per dispute under the APPROVED ROUTING_CONFIG; deterministic deadlines. No AI calls.'
  EXECUTE AS CALLER
AS
$$
DECLARE run_id STRING DEFAULT UUID_STRING(); n INT;
BEGIN
  IF (CURRENT_ROLE() <> 'DSP_DEV_PIPELINE_ROLE') THEN
    RETURN OBJECT_CONSTRUCT('status', 'REFUSED', 'reason', 'run as DSP_DEV_PIPELINE_ROLE (injection guard and input hash read dispute text)');
  END IF;
  MERGE INTO DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES t
  USING (
    WITH cfg AS (SELECT config_version, thresholds th FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_ROUTING_CONFIG),
    gv AS (SELECT SHA2(LISTAGG(pattern_id || ':' || regex, '|') WITHIN GROUP (ORDER BY pattern_id), 256) guard_version
           FROM DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS WHERE is_active),
    rub AS (SELECT rubric_version, max_input_chars FROM DISPUTE_TRIAGE_DEV.CONFIG.V_ACTIVE_RUBRIC),
    txt AS (
      SELECT t.intake_id, t.text_en, SHA2(LEFT(COALESCE(t.text_en, ''), rub.max_input_chars), 256) cur_hash
      FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT t, rub),
    cur AS (
      SELECT f.* FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f
      JOIN rub ON f.rubric_version = rub.rubric_version
      JOIN txt ON txt.intake_id = f.intake_id AND txt.cur_hash = f.input_hash
      QUALIFY ROW_NUMBER() OVER (PARTITION BY f.intake_id
                                 ORDER BY IFF(f.error IS NULL OR f.call_kind = 'SKIPPED', 0, 1), f.called_at DESC) = 1),
    inj AS (
      SELECT x.intake_id, COUNT(p.pattern_id) > 0 hit
      FROM txt x
      LEFT JOIN DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS p
        ON p.is_active AND REGEXP_LIKE(COALESCE(x.text_en, ''), '.*' || p.regex || '.*', 'is')
      GROUP BY x.intake_id),
    base AS (
      SELECT q.intake_id, q.dispute_id, r.received_at, r.document_kind declared_kind, r.transaction_amount amt,
             c.call_id, c.rubric_version, cfg.config_version, gv.guard_version, cfg.th, c.lane model_lane,
             c.call_kind, c.error, c.reason, c.complexity_label cx, c.reason_conf, c.complexity_conf, c.lane_conf,
             c.fraud_p, c.fraud_conf, c.vulnerable_p, c.vulnerable_conf, c.document_type, c.document_type_conf,
             COALESCE(i.hit, FALSE) injection
      FROM DISPUTE_TRIAGE_DEV.PARSED.INTAKE_QUEUE q
      JOIN DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE r ON r.intake_id = q.intake_id
      CROSS JOIN cfg CROSS JOIN gv
      LEFT JOIN cur c ON c.intake_id = q.intake_id
      LEFT JOIN inj i ON i.intake_id = q.intake_id),
    flags AS (
      SELECT b.*,
        (b.call_id IS NULL OR b.error IS NOT NULL) AS r_no_result,
        b.injection AS r_injection,
        COALESCE(b.reason = 'uncertain', FALSE) AS r_uncertain,
        COALESCE(b.reason = 'unauthorized_fraud', FALSE) AS r_unauthorized,
        COALESCE(b.fraud_p >= b.th:fraud_ops_threshold::FLOAT, FALSE) AS r_first_party,
        COALESCE(b.vulnerable_p >= b.th:vulnerable_threshold::FLOAT, FALSE) AS vulnerable,
        COALESCE(b.cx >= b.th:specialist_min_complexity::INT, FALSE) AS r_complex,
        COALESCE(b.declared_kind IS NOT NULL AND b.document_type <> b.declared_kind, FALSE) AS r_doc_mismatch,
        COALESCE(b.reason_conf        < b.th:min_conf_reason::FLOAT
              OR b.lane_conf          < b.th:min_conf_lane::FLOAT
              OR b.complexity_conf    < b.th:min_conf_complexity::FLOAT
              OR b.fraud_conf         < b.th:min_conf_noul::FLOAT
              OR b.vulnerable_conf    < b.th:min_conf_noul::FLOAT
              OR b.document_type_conf < b.th:min_conf_document_type::FLOAT, TRUE) AS r_low_conf,
        COALESCE(ARRAY_CONTAINS(b.reason::VARIANT, b.th:fast_track_allowed_reasons)
             AND b.amt <= b.th:fast_track_max_amount::FLOAT
             AND b.cx <= b.th:fast_track_max_complexity::INT
             AND b.fraud_p <= b.th:fast_track_max_fraud::FLOAT
             AND b.model_lane = 'fast_track', FALSE) AS r_fast
      FROM base b),
    routed AS (
      SELECT f.*,
        CASE WHEN r_no_result OR r_injection OR r_uncertain THEN 'needs_human'
             WHEN r_unauthorized OR r_first_party THEN 'fraud_ops'
             WHEN vulnerable OR r_complex THEN 'specialist'
             WHEN r_low_conf OR r_doc_mismatch THEN 'needs_human'
             WHEN r_fast THEN 'fast_track'
             ELSE 'standard' END AS primary_lane,
        ARRAY_COMPACT(ARRAY_CONSTRUCT(
             IFF(r_no_result, IFF(call_id IS NULL, 'no_decision_result', 'decision_error_or_skipped'), NULL),
             IFF(r_injection, 'injection_pattern', NULL),
             IFF(r_uncertain, 'reason_uncertain', NULL),
             IFF(r_unauthorized, 'unauthorized_claim', NULL),
             IFF(r_first_party, 'first_party_fraud_threshold', NULL),
             IFF(vulnerable, 'vulnerable_customer', NULL),
             IFF(r_complex, 'high_complexity', NULL),
             IFF(NOT r_no_result AND r_low_conf, 'low_confidence', NULL),
             IFF(NOT r_no_result AND r_doc_mismatch, 'document_mismatch', NULL),
             IFF(r_fast, 'fast_track_criteria', NULL))) AS reasons
      FROM flags f)
    SELECT r.*,
      IFF(primary_lane = 'fraud_ops' AND (vulnerable OR r_complex), 'specialist', NULL) AS secondary_lane,
      IFF(vulnerable, DATEADD(hour, th:vulnerable_contact_hours::INT, received_at), NULL) AS contact_due_at,
      DATEADD(day, th:response_due_days::INT, received_at) AS response_due_at
    FROM routed r) s
  ON t.intake_id = s.intake_id AND EQUAL_NULL(t.call_id, s.call_id) AND t.config_version = s.config_version
     AND t.guard_version = s.guard_version
  WHEN NOT MATCHED THEN INSERT
    (route_id, route_run_id, intake_id, dispute_id, call_id, rubric_version, config_version, primary_lane, secondary_lane,
     vulnerable_flag, contact_due_at, response_due_at, injection_detected, document_mismatch, reasons, model_lane,
     thresholds, guard_version)
  VALUES (UUID_STRING(), :run_id, s.intake_id, s.dispute_id, s.call_id, s.rubric_version, s.config_version, s.primary_lane,
          s.secondary_lane, s.vulnerable, s.contact_due_at, s.response_due_at, s.injection, s.r_doc_mismatch, s.reasons,
          s.model_lane, s.th, s.guard_version);
  n := SQLROWCOUNT;
  INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS (run_id, step, status, rows_in, ai_calls, errors, run_role)
  VALUES (:run_id, 'ROUTE', 'OK', :n, 0, 0, CURRENT_ROLE());
  RETURN OBJECT_CONSTRUCT('run_id', run_id, 'routed', n);
END;
$$;

GRANT USAGE ON PROCEDURE DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE() TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT SELECT ON VIEW DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES TO ROLE DSP_DEV_PIPELINE_ROLE;  -- enrichment eligibility
GRANT SELECT ON TABLE DISPUTE_TRIAGE_DEV.CONFIG.INJECTION_PATTERNS TO ROLE DSP_DEV_PIPELINE_ROLE;
-- DISPUTE_ROUTES is insert-only for PIPELINE (future grant on ROUTING gives UPDATE; remove it).
REVOKE UPDATE ON TABLE DISPUTE_TRIAGE_DEV.ROUTING.DISPUTE_ROUTES FROM ROLE DSP_DEV_PIPELINE_ROLE;

-- Analyst/auditor read model: routes, deadlines, labels. No dispute text, no PII.
CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.SERVING.V_DISPUTE_QUEUE
  COMMENT = 'Work queue for analysts and auditors: current route, deadlines, Decision labels and reasons. No dispute text or PII.'
AS
SELECT r.dispute_id, r.primary_lane, r.secondary_lane, r.vulnerable_flag, r.contact_due_at, r.response_due_at,
       r.injection_detected, r.document_mismatch, r.reasons, r.config_version, r.rubric_version,
       f.reason dispute_reason, f.complexity_label complexity, f.document_type, ROUND(f.fraud_p, 3) first_party_fraud_p,
       ROUND(f.vulnerable_p, 3) vulnerable_p, r.routed_at
FROM DISPUTE_TRIAGE_DEV.ROUTING.V_CURRENT_ROUTES r
LEFT JOIN DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f ON f.call_id = r.call_id;
