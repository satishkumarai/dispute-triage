-- =============================================================================
-- sql/grants_account.sql
-- Purpose : Account-level grants for the dispute-triage DEV pipeline role.
--           Kept apart from 01_roles.sql because these affect the whole account.
--           Approved 2026-12-05. Matching revoke:
--           sql/rollback/grants_account_revoke.sql.
-- Idempotent: GRANT is a no-op when already present.
-- Run as  : ACCOUNTADMIN
-- You should see: 3 successful statements; SHOW GRANTS TO ROLE DSP_DEV_PIPELINE_ROLE
--           lists EXECUTE TASK, USE AI FUNCTIONS and SNOWFLAKE.CORTEX_USER.
-- Not included: EXECUTE MANAGED TASK (serverless tasks are not used), and any
--           REVOKE from PUBLIC (other projects may rely on PUBLIC).
-- =============================================================================
USE ROLE ACCOUNTADMIN;

GRANT EXECUTE TASK ON ACCOUNT TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE DSP_DEV_PIPELINE_ROLE;
GRANT USE AI FUNCTIONS ON ACCOUNT TO ROLE DSP_DEV_PIPELINE_ROLE;
