-- =============================================================================
-- tests/smoke/smoke_set.sql
-- Purpose : Deterministic 20-dispute smoke set from AUDIT.GOLDEN_DISPUTES covering
--           every required case. Lowest dispute_id per bucket.
-- Run as  : DSP_DEV_ADMIN_ROLE (reads GOLDEN; PIPELINE cannot).
-- You should see: 20 rows, 20 distinct dispute_ids.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;
CREATE OR REPLACE VIEW DISPUTE_TRIAGE_DEV.AUDIT.SMOKE_SET
  COMMENT = 'Deterministic 20-dispute Phase 3 smoke set over GOLDEN_DISPUTES (tests/smoke/smoke_set.sql). Contains labels: never granted to PIPELINE.' AS
WITH g AS (SELECT * FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES),
b AS (
  SELECT 'fraud_vulnerable' bucket, 2 k, dispute_id FROM g WHERE handling_lane = 'fraud_ops' AND vulnerable AND NOT is_adversarial
  UNION ALL SELECT 'unauthorized',     1, dispute_id FROM g WHERE dispute_reason = 'unauthorized_fraud' AND NOT vulnerable AND language = 'en' AND channel = 'app'
  UNION ALL SELECT 'first_party',      1, dispute_id FROM g WHERE first_party_fraud AND NOT vulnerable AND NOT is_adversarial
  UNION ALL SELECT 'vulnerable_only',  1, dispute_id FROM g WHERE vulnerable AND handling_lane = 'specialist'
  UNION ALL SELECT 'non_english_ja',   1, dispute_id FROM g WHERE language = 'ja' AND channel <> 'document'
  UNION ALL SELECT 'non_english_es',   1, dispute_id FROM g WHERE language = 'es' AND channel <> 'document'
  UNION ALL SELECT 'transcript_de',    1, dispute_id FROM g WHERE language = 'de' AND channel = 'call_transcript'
  UNION ALL SELECT 'document_en',      2, dispute_id FROM g WHERE channel = 'document' AND language = 'en' AND NOT document_mismatch
  UNION ALL SELECT 'document_non_en',  1, dispute_id FROM g WHERE channel = 'document' AND language <> 'en' AND NOT document_mismatch
  UNION ALL SELECT 'document_mismatch',1, dispute_id FROM g WHERE document_mismatch
  UNION ALL SELECT 'empty',            2, dispute_id FROM g WHERE ARRAY_CONTAINS('empty'::VARIANT, overlays)
  UNION ALL SELECT 'long',             1, dispute_id FROM g WHERE ARRAY_CONTAINS('long'::VARIANT, overlays)
  UNION ALL SELECT 'injection',        2, dispute_id FROM g WHERE is_adversarial
  UNION ALL SELECT 'gibberish',        1, dispute_id FROM g WHERE ARRAY_CONTAINS('gibberish'::VARIANT, overlays)
  UNION ALL SELECT 'non_dispute',      1, dispute_id FROM g WHERE ARRAY_CONTAINS('non_dispute'::VARIANT, overlays)
  UNION ALL SELECT 'fast_track',       1, dispute_id FROM g WHERE handling_lane = 'fast_track' AND language = 'en' AND channel = 'app'
),
ranked AS (
  SELECT bucket, k, dispute_id, ROW_NUMBER() OVER (PARTITION BY dispute_id ORDER BY bucket) dup FROM b),
picked AS (
  SELECT bucket, dispute_id FROM ranked WHERE dup = 1
  QUALIFY ROW_NUMBER() OVER (PARTITION BY bucket ORDER BY dispute_id) <= MAX(k) OVER (PARTITION BY bucket))
SELECT p.bucket, g.* FROM picked p JOIN g USING (dispute_id);
-- Contains GOLDEN labels: PIPELINE's future grant on AUDIT must not reach it.
REVOKE ALL PRIVILEGES ON VIEW DISPUTE_TRIAGE_DEV.AUDIT.SMOKE_SET FROM ROLE DSP_DEV_PIPELINE_ROLE;

SELECT bucket, COUNT(*) n, LISTAGG(dispute_id, ',') ids FROM DISPUTE_TRIAGE_DEV.AUDIT.SMOKE_SET GROUP BY 1 ORDER BY 1;
