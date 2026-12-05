-- =============================================================================
-- tests/test_02_masking.sql
-- Purpose : Same SELECT as every role, with secondary roles NONE and ALL.
--           Masking v2: clear text only for PRIMARY ANALYST (all PII) and
--           PRIMARY PIPELINE (narrative). Everyone else hashed or masked.
--           Covers contact, financial (account, card last 4) and narrative.
--           Also checks ANALYST/AUDITOR have no privilege on RAW intake.
--           Sentinel dispute TEST-MASK-0001; temporary RAW grants revoked at end.
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE WAREHOUSE DSP_DEV_WH;

-- RBAC first: before any temporary test grant, ANALYST/AUDITOR hold nothing on RAW.
SELECT 'rbac.analyst_auditor_no_raw_privileges' test_name, COUNT(*) = 0 passed, 1 rows_checked,
       COUNT(*) || ' RAW grants to ANALYST/AUDITOR' detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE table_schema = 'RAW' AND grantee IN ('DSP_DEV_ANALYST_ROLE', 'DSP_DEV_AUDITOR_ROLE');

DELETE FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
INSERT INTO DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE
  (dispute_id, channel, customer_name, customer_email, account_number, card_last4, narrative, source_system)
VALUES ('TEST-MASK-0001', 'app', 'Jane Testcase', 'jane@example.invalid', 'ACCT-00000000', '4242',
        'I was charged twice for one coffee.', 'test');
GRANT USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW TO ROLE DSP_DEV_ANALYST_ROLE;
GRANT USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW TO ROLE DSP_DEV_AUDITOR_ROLE;
GRANT SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE TO ROLE DSP_DEV_ANALYST_ROLE;
GRANT SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE TO ROLE DSP_DEV_AUDITOR_ROLE;

-- ---------- secondary roles NONE ----------
USE SECONDARY ROLES NONE;
USE ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'masking.analyst_clear_all' test_name,
       customer_name = 'Jane Testcase' AND card_last4 = '4242' AND account_number = 'ACCT-00000000'
       AND narrative = 'I was charged twice for one coffee.' passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_PIPELINE_ROLE;
SELECT 'masking.pipeline_narrative_clear_contact_financial_masked' test_name,
       customer_name = '***MASKED***' AND card_last4 = '***MASKED***' AND account_number = '***MASKED***'
       AND narrative = 'I was charged twice for one coffee.' passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_AUDITOR_ROLE;
SELECT 'masking.auditor_hashes_only' test_name,
       STARTSWITH(customer_name, 'HASH:') AND STARTSWITH(card_last4, 'HASH:') AND STARTSWITH(narrative, 'HASH:') passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_ADMIN_ROLE;
SELECT 'masking.admin_hashes_only' test_name,
       STARTSWITH(customer_name, 'HASH:') AND STARTSWITH(card_last4, 'HASH:') AND STARTSWITH(narrative, 'HASH:') passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE ACCOUNTADMIN;
SELECT 'masking.accountadmin_hashes_only' test_name,
       STARTSWITH(customer_name, 'HASH:') AND STARTSWITH(card_last4, 'HASH:') AND STARTSWITH(narrative, 'HASH:') passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';

-- ---------- secondary roles ALL (user holds all four DSP roles) ----------
USE SECONDARY ROLES ALL;
USE ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'masking.secondary_all.analyst_clear_no_lockout' test_name, customer_name = 'Jane Testcase' AND card_last4 = '4242' passed,
       COUNT(*) OVER () rows_checked, customer_name || ' | ' || card_last4 detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_PIPELINE_ROLE;
SELECT 'masking.secondary_all.pipeline_contact_financial_not_clear' test_name,
       NOT CONTAINS(customer_email, '@') AND card_last4 <> '4242' AND account_number <> 'ACCT-00000000'
       AND narrative = 'I was charged twice for one coffee.' passed,
       COUNT(*) OVER () rows_checked, customer_email || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_AUDITOR_ROLE;
SELECT 'masking.secondary_all.auditor_no_leak' test_name,
       STARTSWITH(customer_email, 'HASH:') AND STARTSWITH(card_last4, 'HASH:') AND STARTSWITH(narrative, 'HASH:') passed,
       COUNT(*) OVER () rows_checked, customer_email || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
USE ROLE DSP_DEV_ADMIN_ROLE;
SELECT 'masking.secondary_all.admin_no_leak' test_name,
       STARTSWITH(customer_email, 'HASH:') AND STARTSWITH(card_last4, 'HASH:') AND STARTSWITH(narrative, 'HASH:') passed,
       COUNT(*) OVER () rows_checked, customer_email || ' | ' || card_last4 || ' | ' || narrative detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';

-- Cleanup: sentinel + temporary RAW grants; restore the default session.
USE ROLE DSP_DEV_ADMIN_ROLE;
DELETE FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
REVOKE SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE FROM ROLE DSP_DEV_ANALYST_ROLE;
REVOKE SELECT ON TABLE DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE FROM ROLE DSP_DEV_AUDITOR_ROLE;
REVOKE USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW FROM ROLE DSP_DEV_ANALYST_ROLE;
REVOKE USAGE ON SCHEMA DISPUTE_TRIAGE_DEV.RAW FROM ROLE DSP_DEV_AUDITOR_ROLE;

-- After cleanup: ANALYST/AUDITOR again hold nothing on RAW.
SELECT 'rbac.test_grants_cleaned_up' test_name, COUNT(*) = 0 passed, 1 rows_checked, COUNT(*) || ' leftover RAW grants' detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE table_schema = 'RAW' AND grantee IN ('DSP_DEV_ANALYST_ROLE', 'DSP_DEV_AUDITOR_ROLE');
SELECT 'rbac.sentinel_removed' test_name, COUNT(*) = 0 passed, 1 rows_checked, COUNT(*) || ' sentinel rows left' detail
FROM DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE WHERE dispute_id = 'TEST-MASK-0001';
