-- =============================================================================
-- sql/rollback/grants_account_revoke.sql
-- Purpose : Undo sql/grants_account.sql for DSP_DEV_PIPELINE_ROLE.
-- Idempotent: REVOKE is a no-op when the grant is absent.
-- Run as  : ACCOUNTADMIN
-- You should see: 3 successful statements; the three grants no longer listed.
-- =============================================================================
USE ROLE ACCOUNTADMIN;

REVOKE USE AI FUNCTIONS ON ACCOUNT FROM ROLE DSP_DEV_PIPELINE_ROLE;
REVOKE DATABASE ROLE SNOWFLAKE.CORTEX_USER FROM ROLE DSP_DEV_PIPELINE_ROLE;
REVOKE EXECUTE TASK ON ACCOUNT FROM ROLE DSP_DEV_PIPELINE_ROLE;
