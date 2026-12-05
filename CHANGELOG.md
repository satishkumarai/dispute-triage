# Changelog

All notable changes to this project are documented here. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added (Phase 7, publication package, no AI calls)
- `scripts/render_figures.py`: 9 figures from live read-only queries (query + role + UTC time in each footer).
- `docs/article/series_part1.md`, `series_part2.md`: two-part series from evidence D1-D55 only, with synthetic-data caveats.
- `PUBLISHING_GUIDE.md`: architecture, deploy, reproducibility, figure placement, limitations, compliance caveats.
- Evidence D54 (proposal moves 10 golden-specialist disputes off specialist primary; 2 lose specialist handling) and D55.
- Unchanged: proposal PROPOSED, tasks/alert suspended, rubric v1.2.0 not started, no re-routing.

### Added (Phase 1, foundations)
- `DISPUTE_TRIAGE_DEV` with 8 managed-access schemas; roles `DSP_DEV_{ADMIN,PIPELINE,ANALYST,AUDITOR}_ROLE`.
- Tag-based masking v2 (`CURRENT_ROLE()` for unmask branches) with `contact`, `financial`, `narrative` PII classes.
- Versioned config tables (`DECISION_RUBRIC`, `ROUTING_CONFIG`, `FEATURE_FLAGS`) and approval procedures.
- `RAW.RAW_DISPUTES_INTAKE` (card last 4 digits only).
- Domain design: lanes, fail-closed rule order, vulnerable-customer routing, deterministic deadlines.
- 28 tests (foundations + masking with secondary roles NONE and ALL).

### Added (Phase 2, rubric + synthetic data)
- Rubric v1 with six questions, including `document_type` (blog back-office pattern); routing config r1.
- 600 synthetic disputes in 6 languages, 72 PDFs, golden labels (`AUDIT.GOLDEN_DISPUTES`), deterministic.
- `MERCHANT_SUMMARY_ENABLED` flag and `merchant_summary_min_disputes` threshold (merchant `AI_AGG`, Phase 6).
- 70 tests (config, synthetic diversity, label policy, PAN check, isolation).

### Added (Phase 3, pipeline + full run)
- Pipeline tables, procedures (`SP_ENQUEUE/BACKFILL/PARSE/DECIDE/FLATTEN`), 5 suspended tasks; 72 PDFs on `RAW.DISPUTE_DOCS`.
- `scripts/upload_documents.sh`, `scripts/run_smoke.sh`, `scripts/run_batch.py` (spend guard, call budget 880, clean-twin injection check).
- `sql/ops/reprocess_documents.sql` (`PARSED.SP_REPROCESS_DOCUMENTS`): audited re-parse after a document correction.
- First full run (rubric v1.0.0): 600 disputes, 0 errors, 0.215268 credits, 834 AI calls. 88 tests.

### Added (Phase 6, observability)
- `AUDIT.AUDIT_LOG` + `SP_AUDIT_ROUTES`, `SERVING.SP_RECORD_OVERRIDE` (refuses fraud/vulnerable into automation),
  `AUDIT.AI_COST_DAILY` + `scripts/load_ai_cost.sql`, dashboards (`V_DASH_DAILY/LANE_MIX/REASONS/DEADLINES/AI_COST/PIPELINE_RUNS`),
  `SP_DRIFT_CHECK` + suspended `DSP_DRIFT_ALERT`.
- `ENRICH.SP_MERCHANT_SUMMARY` + `SERVING.V_MERCHANT_PATTERNS`: AI_AGG per merchant (12), informational only, masked, idempotent.
- Totals: 0.355974 credits, 1,498 AI calls (cap 1,510). 141 tests.

### Review checkpoint (2026-12-05)
- Baseline approved (v1.1.0 + r1.0.1); regression gate PASS on the proposal; proposal kept PROPOSED.
- `docs/review/proposal_r1.1.0_review.md`: `other` ambiguity, fraud precision loss traced to rubric indicator (c)
  on incorrect_amount disputes, fast-track sample-size bound. Recommendation: do not activate 0.20 fraud threshold as-is.

### Added (Phase 5, evaluation)
- `AUDIT.ROUTE_FEATURES`, `ROUTE_LANE`, `SIMULATE_ROUTES` (600/600 parity), `SP_EVALUATE` (accuracy by question type, QWK),
  `SP_THRESHOLD_SWEEP` (hash-fold holdout, recall-first fraud threshold, zero-unsafe constraint), calibration / confusion views.
- PROPOSED `r1.1.0-proposed-20261205033014` (not applied): holdout fast_track precision 1.00, fraud_ops recall 0.98,
  automation 1.2% -> 26.4%. `scripts/regression_gate.py` (self-test 6/6). 122 tests.

### Added (Phase 4, routing)
- `ROUTING.SP_ROUTE` + `DISPUTE_ROUTES` (insert-only), `V_CURRENT_ROUTES`, `SERVING.V_DISPUTE_QUEUE` (no text, no PII).
- Rule order: needs_human (no result / injection / uncertain) -> fraud_ops (+ specialist) -> specialist (vulnerable / complex)
  -> needs_human (low confidence / document mismatch) -> fast_track -> standard.
- Deterministic `response_due_at` and `contact_due_at` from `received_at`; `CONFIG.INJECTION_PATTERNS` (4, multilingual).
- Under starting thresholds: 7 fast_track, 369 needs_human (570 low-confidence hits). Injection guard 25/25, 0 FP. 112 tests.

### Fixed
- Generator `DOC_REVISION 2`: bank statements now use the customer's date (rev 1 planted contradictory dates).

- Rubric v1.1.0 (`document_type` wording) and routing r1.0.1, approved via DRAFT -> `tests/smoke/rubric_gate.sql` (6/6) -> APPROVE.
- Generator `DOC_REVISION 3` (merchant-written letters) and `4` (structured police reports); raw/golden SQL unchanged.
- `CONFIG.APPROVE_*` procedures now fully qualify table names (failed without a current schema).
- v1.1.0 re-run of all 600: 0 errors; totals 0.288773 credits, 1,486 AI calls (cap 1,510); re-run 0 calls.

### Changed
- Approved and applied: `DSP_DEV_WH` (XS) + `DSP_DEV_RM`, account grants for the pipeline role.
- Dispute roles no longer use `COMPUTE_WH`; `11_cost_controls` deploys before the seed.
