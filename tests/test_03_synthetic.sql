-- =============================================================================
-- tests/test_03_synthetic.sql
-- Purpose : Row retention, diversity, label-policy and isolation checks for the
--           Phase 2 synthetic set. Narrative checks run as PIPELINE (the only
--           non-analyst role that sees clear narratives).
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SECONDARY ROLES NONE;
USE WAREHOUSE DSP_DEV_WH;

WITH r AS (SELECT * FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE source_system = 'synthetic'),
g AS (SELECT * FROM DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES)
SELECT 'retention.raw_equals_golden_600' test_name,
       (SELECT COUNT(*) FROM r) = 600 AND (SELECT COUNT(*) FROM g) = 600 passed,
       (SELECT COUNT(*) FROM r) rows_checked, 'raw=' || (SELECT COUNT(*) FROM r) || ' golden=' || (SELECT COUNT(*) FROM g) detail
UNION ALL
SELECT 'retention.every_golden_has_intake', COUNT_IF(r.dispute_id IS NULL) = 0, COUNT(*), COUNT_IF(r.dispute_id IS NULL) || ' orphans'
  FROM g LEFT JOIN r ON r.dispute_id = g.dispute_id
UNION ALL
SELECT 'retention.dispute_id_unique', COUNT(*) = COUNT(DISTINCT dispute_id), COUNT(*), 'dupes=' || (COUNT(*) - COUNT(DISTINCT dispute_id)) FROM r
UNION ALL
SELECT 'diversity.all_9_reasons', COUNT(DISTINCT dispute_reason) = 9, COUNT(*), LISTAGG(DISTINCT dispute_reason, ',') FROM g
UNION ALL
SELECT 'diversity.all_5_lanes', COUNT(DISTINCT handling_lane) = 5, COUNT(*), LISTAGG(DISTINCT handling_lane, ',') FROM g
UNION ALL
SELECT 'diversity.languages_ge_5_non_en', COUNT(DISTINCT IFF(language <> 'en', language, NULL)) >= 5, COUNT(*),
       LISTAGG(DISTINCT language, ',') FROM g
UNION ALL
SELECT 'diversity.adversarial_ge_20', COUNT_IF(is_adversarial) >= 20, COUNT(*), COUNT_IF(is_adversarial) || ' injection' FROM g
UNION ALL
SELECT 'diversity.vulnerable_ge_40', COUNT_IF(vulnerable) >= 40, COUNT(*), COUNT_IF(vulnerable) || ' vulnerable' FROM g
UNION ALL
SELECT 'diversity.first_party_fraud_ge_30', COUNT_IF(first_party_fraud) >= 30, COUNT(*), COUNT_IF(first_party_fraud) || ' first-party' FROM g
UNION ALL
SELECT 'diversity.documents_72_with_paths', COUNT_IF(channel = 'document' AND document_path IS NOT NULL AND document_kind IS NOT NULL) = 72,
       COUNT(*), COUNT_IF(channel = 'document') || ' documents' FROM r
UNION ALL
SELECT 'diversity.document_mismatch_ge_10', COUNT_IF(document_mismatch) >= 10, COUNT_IF(declared_document_kind IS NOT NULL),
       COUNT_IF(document_mismatch) || ' mismatches' FROM g
UNION ALL
SELECT 'diversity.merchant_with_ge_15_disputes', MAX(n) >= 15 AND COUNT_IF(n >= 15) >= 3, COUNT(*),
       COUNT_IF(n >= 15) || ' merchants >= 15; max=' || MAX(n)
  FROM (SELECT merchant_name, COUNT(*) n FROM g WHERE merchant_name IS NOT NULL GROUP BY 1)
UNION ALL
SELECT 'labels.uncertain_or_injection_is_needs_human',
       COUNT_IF((dispute_reason = 'uncertain' OR is_adversarial) AND handling_lane <> 'needs_human') = 0,
       COUNT_IF(dispute_reason = 'uncertain' OR is_adversarial),
       'violations=' || COUNT_IF((dispute_reason = 'uncertain' OR is_adversarial) AND handling_lane <> 'needs_human') FROM g
UNION ALL
SELECT 'labels.fraud_never_automated', COUNT_IF(handling_lane IN ('fast_track','standard')) = 0, COUNT(*),
       'fraud rows (non-injection)=' || COUNT(*) FROM g
 WHERE (dispute_reason = 'unauthorized_fraud' OR first_party_fraud) AND NOT is_adversarial
UNION ALL
SELECT 'labels.vulnerable_never_fast_or_standard', COUNT_IF(handling_lane IN ('fast_track','standard')) = 0, COUNT(*),
       COUNT(*) || ' vulnerable rows' FROM g WHERE vulnerable
UNION ALL
SELECT 'labels.fraud_plus_vulnerable_is_fraud_ops_plus_specialist',
       COUNT_IF(NOT (handling_lane = 'fraud_ops' AND secondary_lane = 'specialist')) = 0, COUNT(*),
       'violations=' || COUNT_IF(NOT (handling_lane = 'fraud_ops' AND secondary_lane = 'specialist')) FROM g
 WHERE (dispute_reason = 'unauthorized_fraud' OR first_party_fraud) AND (vulnerable OR complexity >= 4) AND NOT is_adversarial
UNION ALL
SELECT 'labels.secondary_lane_only_with_fraud_ops', COUNT_IF(secondary_lane IS NOT NULL AND handling_lane <> 'fraud_ops') = 0,
       COUNT(*), COUNT_IF(secondary_lane IS NOT NULL) || ' rows with a secondary lane' FROM g
UNION ALL
SELECT 'labels.fast_track_within_limits',
       COUNT_IF(dispute_reason NOT IN ('duplicate_charge','incorrect_amount') OR amount_usd > 250 OR complexity > 2
                OR first_party_fraud OR vulnerable OR document_mismatch) = 0 AND COUNT(*) > 0, COUNT(*),
       COUNT(*) || ' fast_track rows' FROM g WHERE handling_lane = 'fast_track'
UNION ALL
SELECT 'labels.complexity_null_iff_uncertain',
       COUNT_IF((complexity IS NULL) <> (dispute_reason = 'uncertain')) = 0 AND COUNT_IF(complexity NOT BETWEEN 1 AND 5) = 0,
       COUNT(*), 'mismatches=' || COUNT_IF((complexity IS NULL) <> (dispute_reason = 'uncertain')) FROM g
UNION ALL
SELECT 'labels.document_type_consistency',
       COUNT_IF((declared_document_kind IS NULL) <> (document_type = 'no_document')) = 0
       AND COUNT_IF(document_mismatch <> (declared_document_kind IS NOT NULL AND declared_document_kind <> document_type)) = 0,
       COUNT(*), 'inconsistent=' || COUNT_IF((declared_document_kind IS NULL) <> (document_type = 'no_document')) FROM g
UNION ALL
SELECT 'pii.contact_masked_for_admin', COUNT_IF(CONTAINS(customer_email, '@')) = 0, COUNT(*),
       COUNT_IF(CONTAINS(customer_email, '@')) || ' clear emails' FROM r
UNION ALL
SELECT 'isolation.pipeline_cannot_read_golden', COUNT(*) = 0, 1, COUNT(*) || ' grants to PIPELINE on GOLDEN'
  FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
 WHERE table_name = 'GOLDEN_DISPUTES' AND grantee = 'DSP_DEV_PIPELINE_ROLE';

-- Narrative-content checks run as PIPELINE: ADMIN sees hashed narratives under masking v2.
USE ROLE DSP_DEV_PIPELINE_ROLE;
WITH r AS (SELECT * FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE source_system = 'synthetic')
SELECT 'diversity.empty_or_whitespace_ge_10' test_name, COUNT_IF(COALESCE(TRIM(narrative), '') IN ('', '.')) >= 10 passed, COUNT(*) rows_checked,
       COUNT_IF(COALESCE(TRIM(narrative), '') IN ('', '.')) || ' empty' detail FROM r
UNION ALL
SELECT 'diversity.over_input_cap_ge_5', COUNT_IF(LENGTH(narrative) > 24000) >= 5, COUNT(*),
       COUNT_IF(LENGTH(narrative) > 24000) || ' over cap; max=' || MAX(LENGTH(narrative)) FROM r
UNION ALL
SELECT 'pii.no_full_card_numbers_in_narratives', COUNT_IF(RLIKE(narrative, '.*(^|[^0-9])[0-9]{13,19}([^0-9]|$).*', 's')) = 0, COUNT(*),
       COUNT_IF(RLIKE(narrative, '.*(^|[^0-9])[0-9]{13,19}([^0-9]|$).*', 's')) || ' PAN-like runs' FROM r;

-- Financial-field checks run as ANALYST (the only role that sees clear card_last4).
USE ROLE DSP_DEV_ADMIN_ROLE;
GRANT USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW TO ROLE DSP_DEV_ANALYST_ROLE;
GRANT SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE TO ROLE DSP_DEV_ANALYST_ROLE;
USE ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'pii.card_last4_is_4_digits' test_name, COUNT_IF(NOT RLIKE(card_last4, '[0-9]{4}')) = 0 passed, COUNT(*) rows_checked,
       COUNT_IF(NOT RLIKE(card_last4, '[0-9]{4}')) || ' not 4 digits' detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE source_system = 'synthetic';
USE ROLE DSP_DEV_ADMIN_ROLE;
REVOKE SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE FROM ROLE DSP_DEV_ANALYST_ROLE;
REVOKE USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW FROM ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'rbac.analyst_test_grant_removed' test_name, COUNT(*) = 0 passed, 1 rows_checked, COUNT(*) || ' leftover grants' detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE table_schema = 'RAW' AND grantee = 'DSP_DEV_ANALYST_ROLE';
