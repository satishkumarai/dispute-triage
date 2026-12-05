-- =============================================================================
-- 05_raw_intake.sql
-- Purpose : Landing table for dispute intake (app/chat/email narratives, call
--           transcripts, branch forms, document references). Append-only.
--           A stream on it drives Phase 3.
-- PII     : contact columns PII=contact, account/card columns PII=financial,
--           free text PII=narrative -> masked via CONFIG.MASK_PII_STRING.
-- Card data: only the LAST 4 digits are stored (card_last4). Full card numbers
--           (PAN) must never land here; tests/test_03 rejects 13-19 digit runs.
-- Idempotent: CREATE OR ALTER TABLE.
-- Run as  : DSP_DEV_ADMIN_ROLE
-- You should see: table RAW.RAW_DISPUTES_INTAKE with 8 PII-tagged columns.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SCHEMA DISPUTE_TRIAGE_DEV.RAW;

CREATE OR ALTER TABLE RAW_DISPUTES_INTAKE (
  intake_id            STRING        NOT NULL DEFAULT UUID_STRING() COMMENT 'Unique intake event id.',
  dispute_id           STRING        NOT NULL COMMENT 'Business dispute id. Multiple intake events per dispute allowed.',
  received_at          TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP() COMMENT 'Arrival time. Basis for deterministic deadlines.',
  channel              STRING        NOT NULL COMMENT 'app | chat | email | call_transcript | branch_form | document',
  language_hint        STRING                 COMMENT 'ISO 639-1 hint from source system; NULL = unknown (auto-detect).',
  customer_name        STRING                 COMMENT 'Customer full name.',
  customer_email       STRING                 COMMENT 'Customer email.',
  customer_phone       STRING                 COMMENT 'Customer phone.',
  customer_address     STRING                 COMMENT 'Customer postal address.',
  account_number       STRING                 COMMENT 'Bank account / card account number.',
  card_last4           STRING                 COMMENT 'Last 4 digits of the card. Never the full card number.',
  merchant_name        STRING                 COMMENT 'Merchant as shown on the statement (not PII).',
  transaction_amount   NUMBER(12,2)           COMMENT 'Disputed amount in transaction currency.',
  transaction_currency STRING                 COMMENT 'ISO 4217 currency code.',
  transaction_date     DATE                   COMMENT 'Date of the disputed transaction.',
  narrative            STRING                 COMMENT 'Free-text dispute description or call transcript.',
  document_path        STRING                 COMMENT 'Stage path of attached PDF (receipt, merchant letter, statement). NULL if none.',
  document_kind        STRING                 COMMENT 'receipt | merchant_letter | statement | police_report | NULL',
  source_system        STRING        NOT NULL DEFAULT 'synthetic' COMMENT 'Producer system.',
  ingest_batch_id      STRING                 COMMENT 'Loader batch id.'
) COMMENT = 'Dispute intake landing table. Append-only; never updated by the pipeline.'
  CHANGE_TRACKING = TRUE;

-- Tags applied separately (CREATE OR ALTER cannot set tags, error 001506).
ALTER TABLE RAW_DISPUTES_INTAKE SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'raw';
ALTER TABLE RAW_DISPUTES_INTAKE MODIFY
  COLUMN customer_name    SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'contact',
  COLUMN customer_email   SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'contact',
  COLUMN customer_phone   SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'contact',
  COLUMN customer_address SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'contact',
  COLUMN account_number   SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'financial',
  COLUMN card_last4       SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'financial',
  COLUMN narrative        SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'narrative',
  COLUMN document_path    SET TAG DISPUTE_TRIAGE_DEV.CONFIG.PII = 'narrative';
