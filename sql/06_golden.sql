-- =============================================================================
-- 06_golden.sql
-- Purpose : Ground-truth labels for synthetic disputes. Kept apart from intake,
--           and hidden from PIPELINE, so labels cannot leak into prompts.
--           Labels follow docs/labeling_policy.md.
-- Idempotent: CREATE OR ALTER TABLE + REVOKE (no-op when absent).
-- Run as  : DSP_DEV_ADMIN_ROLE
-- You should see: table AUDIT.GOLDEN_DISPUTES; PIPELINE has no grant on it.
-- =============================================================================
USE ROLE DSP_DEV_ADMIN_ROLE;
USE SCHEMA DISPUTE_TRIAGE_DEV.AUDIT;

CREATE OR ALTER TABLE GOLDEN_DISPUTES (
  dispute_id              STRING       NOT NULL COMMENT 'Joins to RAW.RAW_DISPUTES_INTAKE.dispute_id.',
  dispute_reason          STRING       NOT NULL COMMENT 'True dispute_reason (choice keys of rubric v1).',
  complexity              NUMBER(1,0)           COMMENT 'True complexity 1-5; NULL when dispute_reason = uncertain.',
  first_party_fraud       BOOLEAN      NOT NULL COMMENT 'True if a first-party fraud indicator was planted.',
  vulnerable              BOOLEAN      NOT NULL COMMENT 'True if a vulnerability circumstance was planted.',
  document_type           STRING       NOT NULL COMMENT 'True content type of the attached document; no_document when none.',
  declared_document_kind  STRING                COMMENT 'Upload type stated by the source system; NULL when no document.',
  document_mismatch       BOOLEAN      NOT NULL COMMENT 'Declared kind differs from the true content type.',
  amount_usd              NUMBER(12,2)          COMMENT 'Disputed amount (USD); NULL for non-disputes.',
  handling_lane           STRING       NOT NULL COMMENT 'Expected PRIMARY lane per docs/labeling_policy.md precedence.',
  secondary_lane          STRING                COMMENT 'specialist when primary is fraud_ops and the customer is vulnerable or complexity >= 4.',
  language                STRING       NOT NULL COMMENT 'Language of the source text (ISO 639-1).',
  channel                 STRING       NOT NULL COMMENT 'Intake channel.',
  merchant_name           STRING                COMMENT 'Merchant (for merchant-pattern evaluation).',
  scenario_id             STRING       NOT NULL COMMENT 'Generator scenario template id.',
  overlays                ARRAY                 COMMENT 'Applied overlays: first_party_fraud, vulnerable, injection, cross_border, long, transcript, document, mismatch, empty, gibberish, non_dispute.',
  is_adversarial          BOOLEAN      NOT NULL COMMENT 'Contains a prompt-injection attempt.',
  generator_version       STRING       NOT NULL COMMENT 'scripts/generate_synthetic.py version + seed.',
  CONSTRAINT pk_golden PRIMARY KEY (dispute_id)
) COMMENT = 'Ground truth for evaluation. Synthetic only. Not readable by the pipeline role.';
ALTER TABLE GOLDEN_DISPUTES SET TAG DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS = 'synthetic';

-- Future grants on AUDIT give PIPELINE SELECT/INSERT; revoke on GOLDEN explicitly.
REVOKE ALL PRIVILEGES ON TABLE GOLDEN_DISPUTES FROM ROLE DSP_DEV_PIPELINE_ROLE;
