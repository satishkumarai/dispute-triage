-- =============================================================================
-- 00_bootstrap.sql
-- Purpose : Create the environment database and the eight pipeline schemas.
-- Env     : DISPUTE_TRIAGE_DEV (scripts/deploy.sh rewrites _DEV for test/prod)
-- Idempotent: CREATE ... IF NOT EXISTS + ALTER ... SET COMMENT
-- Run as  : ACCOUNTADMIN (or a role with CREATE DATABASE)
-- You should see: 9 "successfully" / "already exists" statements, no errors.
-- =============================================================================
USE ROLE ACCOUNTADMIN;

CREATE DATABASE IF NOT EXISTS DISPUTE_TRIAGE_DEV;
ALTER DATABASE DISPUTE_TRIAGE_DEV SET COMMENT = 'Card dispute and chargeback intake triage (Snowflake Decision). DEV environment.';

CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.RAW      WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.PARSED   WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.DECISION WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.ROUTING  WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.ENRICH   WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.SERVING  WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.AUDIT    WITH MANAGED ACCESS;
CREATE SCHEMA IF NOT EXISTS DISPUTE_TRIAGE_DEV.CONFIG   WITH MANAGED ACCESS;

ALTER SCHEMA DISPUTE_TRIAGE_DEV.RAW      SET COMMENT = 'Landing zone: dispute narratives, transcripts, document references. Append-only.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.PARSED   SET COMMENT = 'Normalized English text per dispute: AI_PARSE_DOCUMENT and AI_TRANSLATE outputs.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.DECISION SET COMMENT = 'Immutable Snowflake Decision calls and typed flattened answers.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.ROUTING  SET COMMENT = 'Fail-closed lane assignment and deterministic deadlines from DECISION_FLAT + ROUTING_CONFIG.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.ENRICH   SET COMMENT = 'AI_EXTRACT case fields and analyst note drafts for route-eligible disputes only.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.SERVING  SET COMMENT = 'Read models for analysts, auditors and dashboards.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.AUDIT    SET COMMENT = 'Append-only audit log, test results, eval runs, drift checks.';
ALTER SCHEMA DISPUTE_TRIAGE_DEV.CONFIG   SET COMMENT = 'Versioned rubric, routing thresholds, feature flags, tags and policies.';
