# Assumptions and open decisions

| # | Assumption / decision | Status | Owner |
|---|---|---|---|
| A1 | Decision only routes; it never decides liability, provisional credit, chargebacks or case closure | Fixed design rule | Product |
| A2 | Fraud signals (unauthorized-use claims, first-party fraud) go to human `fraud_ops` only | Fixed design rule | Fraud ops |
| A3 | Vulnerable customers route to `specialist` before the confidence check, with a contact deadline in every lane | Approved 2026-12-05 (replaces the insurance injury rule) | Customer care |
| A4 | Fraud + vulnerable: primary `fraud_ops`, `secondary_lane = specialist` | **Compliance must confirm before prod** | Compliance |
| A5 | PIPELINE sees clear narratives (needed to call Cortex); contact and financial fields stay masked for it | Design | Security |
| A6 | Only card last 4 digits are stored; no full card numbers anywhere | Fixed design rule | Security |
| A7 | `response_due_days = 10` and `vulnerable_contact_hours = 24` are DEV placeholders, not regulatory values | **Compliance must supply real timelines** | Compliance |
| A8 | Dedicated `DSP_DEV_WH` (XS) + `DSP_DEV_RM`; dispute roles no longer use `COMPUTE_WH` | Approved and applied 2026-12-05 | Owner |
| A9 | Account-level grants to the PIPELINE role (`sql/grants_account.sql`) | Approved and applied 2026-12-05 | Owner |
| A10 | `CORTEX_USER` / `USE AI FUNCTIONS` stay on PUBLIC (not revoked by this project) | Carried over from predecessor decision | Owner |
| A11 | All data is synthetic (generator seed 42) | Fixed | Maintainers |
| A12 | Blog-inspired additions: `document_type` question, merchant `AI_AGG` summaries, accuracy by question type | Approved 2026-12-05 | Owner |
| A13 | Not added: `AI_TRANSCRIBE` (needs real audio), `AI_SENTIMENT` (covered by vulnerability question), blog cost/latency comparison | Decided 2026-12-05 | Owner |
| A15 | AI-call budget raised 880 -> 1,450 -> 1,500 (hard cap 1,510) for the v1.1.0 rubric fix and re-run | Approved 2026-12-05 | Owner |
| A16 | Proposal r1.1.0-proposed-20261205033014 held in PROPOSED until compliance review; baseline v1.1.0 + r1.0.1 approved | Decided 2026-12-05 | Owner / Compliance |
| A17 | Rubric indicator (c) may need narrowing to the customer's own statements (incorrect_amount false fraud signals) | Open | Product / Fraud ops |
| A14 | Amounts are USD only so `fast_track_max_amount` is unambiguous; multi-currency needs FX handling before prod | Design | Product |

Design inputs carried over from the insurance predecessor (re-verified in this project before any
article claims them): masking v2 based on `CURRENT_ROLE()`, idempotency key, `return_error_details`,
model argument must be a literal, input cap before translation, task bodies wrapped in
`EXECUTE IMMEDIATE`, usage-view latency.
