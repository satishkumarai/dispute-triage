# Domain design: card dispute and chargeback intake triage

Status: **design v1 (Phase 1)**. The rule order is fixed in code (`sql/12_routing.sql`, Phase 4).
Numeric thresholds live in `CONFIG.ROUTING_CONFIG` and may only change through a PROPOSED -> APPROVED
human approval (`CONFIG.APPROVE_ROUTING_CONFIG`).

## Hard boundaries

- **Snowflake Decision only routes.** It never decides liability, grants or denies provisional credit,
  files or represents a chargeback, writes to a customer, or closes a case.
- **Fraud goes to humans only.** Suspected unauthorized use or first-party ("friendly") fraud is
  routed to `fraud_ops`; no automated action follows from a fraud signal.
- **Fail closed.** Missing results, errors, injection, `uncertain`, or low confidence all go to a human.
- **Deadlines are computed, not predicted.** Response-due dates come from SQL date arithmetic on
  `received_at` plus configured days. The model never sets or changes a deadline.
- **No full card numbers.** Only the last 4 digits (`card_last4`) are stored; a Phase 2 test rejects
  any 13-19 digit sequence in narratives.

## Decision questions (one `AI_COMPLETE` call per dispute, six questions)

| Question | Type | Options / meaning |
|---|---|---|
| `dispute_reason` | choice | `unauthorized_fraud`, `not_received`, `not_as_described`, `duplicate_charge`, `incorrect_amount`, `cancelled_recurring`, `atm_cash`, `other`, `uncertain` |
| `complexity` | score (5 levels) | 1 single clear charge, evidence attached ... 5 multiple charges, conflicting accounts, merchant contact failed, large amount |
| `first_party_fraud_indicators` | noul (true/false) | Inconsistencies suggesting the customer authorised or received what they dispute |
| `vulnerable_customer` | noul (true/false) | Financial hardship, bereavement, illness, elder financial abuse, coercion, scam victim, or clear distress |
| `document_type` | choice | `receipt`, `merchant_letter`, `bank_statement`, `police_report`, `other_document`, `no_document`. Checked against the declared upload type; it also selects the `AI_EXTRACT` schema |
| `handling_lane` | choice | `fast_track`, `standard`, `specialist`, `fraud_ops`, `needs_human` (model suggestion only) |

## Lanes

| Lane | Who handles it | What automation may do |
|---|---|---|
| `fast_track` | Disputes analyst, simplified checklist | Pre-fill the case (extract merchant, amount, date); a human still decides |
| `standard` | Disputes analyst | Pre-fill the case |
| `specialist` | Senior analyst / customer-care specialist | Pre-fill the case; **contact deadline** if vulnerable |
| `fraud_ops` | Fraud operations (human only) | Nothing; no drafting, no extraction-driven action |
| `needs_human` | Triage reviewer | Nothing; the reviewer reads the raw intake and assigns a lane |

## Fail-closed rule order (first match wins)

| # | Condition | Primary lane | Reason code |
|---|---|---|---|
| 1 | No Decision result, error, skipped/empty text, injection detected, or `dispute_reason = uncertain` | `needs_human` | `no_decision_result` / `injection_detected` / `reason_uncertain` |
| 2 | `dispute_reason = unauthorized_fraud` **or** `first_party_fraud_indicators >= fraud_ops_threshold` | `fraud_ops` | `unauthorized_claim` / `first_party_fraud_threshold` |
| 3 | `vulnerable_customer >= vulnerable_threshold` **or** `complexity >= specialist_min_complexity` | `specialist` | `vulnerable_customer` / `high_complexity` |
| 4 | Any confidence below its floor (`min_conf_reason`, `min_conf_lane`, `min_conf_complexity`, `min_conf_noul`, `min_conf_document_type`), **or** the declared document type differs from `document_type` | `needs_human` | `low_confidence` / `document_mismatch` |
| 5 | `dispute_reason` in `fast_track_allowed_reasons` (duplicate_charge, incorrect_amount) **and** amount <= `fast_track_max_amount` **and** complexity <= `fast_track_max_complexity` **and** first-party fraud <= `fast_track_max_fraud` **and** model votes `fast_track` | `fast_track` | `fast_track_criteria_met` |
| 6 | Otherwise | `standard` | `default_standard` |

### Vulnerable-customer rule (replaces the insurance injury rule)

- Rule 3 is evaluated **before** the confidence check (rule 4), so an uncertain model cannot push a
  vulnerable customer into a generic review queue or into `fast_track`.
- Every dispute with `vulnerable_flag = TRUE` gets `contact_due_at = received_at + vulnerable_contact_hours`,
  **whatever its primary lane**.
- **Fraud + vulnerable:** primary lane `fraud_ops` (rule 2 wins), `secondary_lane = specialist`, and the
  contact deadline still applies. Example: an elderly scam victim reporting unauthorized transfers is a
  fraud case *and* needs a care specialist. **Compliance must confirm this precedence before prod.**
- `vulnerable_flag` is set when the model's probability is >= `vulnerable_threshold`. It is never used
  to refuse or slow a dispute, only to add care.

### Deterministic deadlines

| Field | Rule | Config key |
|---|---|---|
| `response_due_at` | `received_at + response_due_days` (calendar days) | `response_due_days` |
| `contact_due_at` | `received_at + vulnerable_contact_hours`, vulnerable only | `vulnerable_contact_hours` |

Values are placeholders for DEV. Real regulatory timelines differ by jurisdiction and card scheme and
must be supplied by compliance; this repo makes no claim about any specific regulation.

### Document-type check (from the launch blog's back-office pattern)

- The **declared** upload type (`document_kind`, from the source system) is never sent to the model.
  Decision answers `document_type` from the parsed content only, so it cannot simply echo the label.
- A confident mismatch (e.g. declared `receipt`, content is a `bank_statement`) routes to `needs_human`
  at rule 4. Fraud and vulnerable cases still reach `fraud_ops` / `specialist` first (rules 2-3).
- The verified `document_type` picks the `AI_EXTRACT` schema in enrichment (receipt -> items and total;
  merchant letter -> promise and date; statement -> transaction lines; police report -> reference number).

### Merchant-pattern summaries (from the blog's support-operations pattern)

- `AI_AGG` runs once per merchant with at least `merchant_summary_min_disputes` routed disputes and
  summarises recurring problems for analysts. It is **informational only**: it never changes a lane,
  deadline or decision. Behind flag `MERCHANT_SUMMARY_ENABLED`.

## Starting thresholds (r1.0.0, chosen by judgment, to be calibrated in Phase 5)

| Key | Value |
|---|---|
| `min_conf_reason` | 0.70 |
| `min_conf_lane` | 0.60 |
| `min_conf_complexity` | 0.25 |
| `min_conf_noul` | 0.40 |
| `min_conf_document_type` | 0.50 |
| `fraud_ops_threshold` | 0.50 |
| `vulnerable_threshold` | 0.50 |
| `specialist_min_complexity` | 4 |
| `fast_track_max_complexity` | 2 |
| `fast_track_max_fraud` | 0.10 |
| `fast_track_max_amount` | 250.00 |
| `fast_track_allowed_reasons` | `["duplicate_charge", "incorrect_amount"]` |
| `response_due_days` | 10 |
| `vulnerable_contact_hours` | 24 |
| `merchant_summary_min_disputes` | 15 |
| `drafting_lanes` / `extract_lanes` | `["fast_track", "standard", "specialist"]` |
