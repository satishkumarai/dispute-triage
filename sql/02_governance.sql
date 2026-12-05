-- =============================================================================
-- 02_governance.sql
-- Purpose : Tags + tag-based masking for PII columns.
--   CONFIG.PII tag values:
--     contact   : name, email, phone, address               -> ANALYST only
--     financial : account number, card last 4 digits        -> ANALYST only
--     narrative : free-text dispute content -> ANALYST + PIPELINE (needed to
--                 send text to Cortex). Everyone else: masked.
--   AUDITOR sees a stable 16-char hash (joinable, not reversible).
--   CONFIG.DATA_CLASS tag: classification for every table (for catalog/search).
-- Masking v2 from day one: unmask branches test CURRENT_ROLE() (the PRIMARY
--   role), because IS_ROLE_IN_SESSION also counts secondary roles and leaked
--   clear PII in the predecessor project. The hash branch keeps
--   IS_ROLE_IN_SESSION so ADMIN/ACCOUNTADMIN (which inherit AUDITOR) get hashes.
-- Idempotent: CREATE OR REPLACE is not used on policies (would detach them);
--           CREATE ... IF NOT EXISTS + ALTER ... SET BODY.
-- Run as  : DSP_DEV_ADMIN_ROLE, binding step as ACCOUNTADMIN.
-- You should see: no errors; 2 tags, 1 masking policy bound to CONFIG.PII.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SCHEMA DISPUTE_TRIAGE_DEV.CONFIG;

CREATE TAG IF NOT EXISTS PII ALLOWED_VALUES 'contact', 'financial', 'narrative'
  COMMENT = 'PII class of a column. Drives tag-based masking (MASK_PII_STRING).';
CREATE TAG IF NOT EXISTS DATA_CLASS ALLOWED_VALUES 'raw', 'derived', 'model_output', 'config', 'audit', 'synthetic'
  COMMENT = 'Data classification of a table.';

CREATE MASKING POLICY IF NOT EXISTS MASK_PII_STRING AS (val STRING) RETURNS STRING -> val;
ALTER MASKING POLICY MASK_PII_STRING SET BODY ->
  CASE
    WHEN val IS NULL THEN NULL
    -- Primary role only: secondary roles must not unlock clear PII.
    WHEN CURRENT_ROLE() = 'DSP_DEV_ANALYST_ROLE' THEN val
    -- PIPELINE needs clear narratives to call Decision / parse documents.
    WHEN SYSTEM$GET_TAG_ON_CURRENT_COLUMN('DISPUTE_TRIAGE_DEV.CONFIG.PII') = 'narrative'
         AND CURRENT_ROLE() = 'DSP_DEV_PIPELINE_ROLE' THEN val
    -- Hash branch keeps inheritance: ADMIN/ACCOUNTADMIN and secondary AUDITOR get hashes.
    WHEN IS_ROLE_IN_SESSION('DSP_DEV_AUDITOR_ROLE') THEN 'HASH:' || LEFT(SHA2(val, 256), 16)
    ELSE '***MASKED***'
  END;
ALTER MASKING POLICY MASK_PII_STRING SET COMMENT =
  'Tag-based PII mask. Clear text only for PRIMARY role ANALYST (all PII) or PIPELINE (narrative). AUDITOR (incl. inherited/secondary): hash. Default: masked.';

-- Bind policy to tag (requires APPLY MASKING POLICY on account -> ACCOUNTADMIN).
USE ROLE ACCOUNTADMIN;
EXECUTE IMMEDIATE $$
BEGIN
  ALTER TAG DISPUTE_TRIAGE_DEV.CONFIG.PII SET MASKING POLICY DISPUTE_TRIAGE_DEV.CONFIG.MASK_PII_STRING;
EXCEPTION
  WHEN OTHER THEN
    IF (CONTAINS(SQLERRM, 'already')) THEN RETURN 'already bound'; ELSE RAISE; END IF;
END;
$$;
