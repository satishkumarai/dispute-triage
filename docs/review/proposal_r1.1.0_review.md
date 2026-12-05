# Review: routing proposal r1.1.0-proposed-20261205033014

Status: **PROPOSED - not active.** Production stays on rubric v1.1.0 + routing r1.0.1.
Prepared 2026-12-05 for operational and compliance review. All figures from DEV, synthetic data,
no AI calls (evidence log D34-D47).

## Checkpoint record

| Step | Result | Evidence |
|---|---|---|
| Baseline approved | Rubric v1.1.0 + r1.0.1, eval run `ee5670af-3d53-4c2f-9e18-e80a8166dc8f`, baseline `fe9b0698-8fdc-40c2-b3da-1ef5e3f933f5`, approved 2026-12-05 03:36:30 -08:00, approver recorded in `AUDIT.EVAL_BASELINES.approved_by` | D43 |
| Regression gate | **PASS**, 0 failures (9 gated metrics, 4 hard invariants) | `results/regression_gate_20261205.txt`, D44 |
| Activation | **On hold** (owner decision 2026-12-05). No threshold change, no re-routing; last route written 03:20:27 under r1.0.1 | D44 |

## What the proposal changes

| Threshold | r1.0.1 (active) | Proposed |
|---|---|---|
| fraud_ops_threshold | 0.50 | 0.20 |
| min_conf_lane | 0.60 | 0.15 |
| min_conf_reason | 0.70 | 0.90 |
| min_conf_complexity | 0.25 | 0.15 |
| fast_track_max_fraud | 0.10 | 0.20 |

Holdout (303 disputes, not used for tuning): fast_track 16 at precision 1.00, standard 64 at 0.969,
fraud_ops recall 0.984, unsafe automated 0, automation 1.2% -> 26.4%.

## Pre-activation checks requested

### 1. `other` reason recall 0.425 (17 of 40)

| Template | Text (summary) | Model answer | Assessment |
|---|---|---|---|
| O01 | Refund promised, never credited | `other` 14/14 | Correct |
| O02 | Deposit paid, booking cancelled by merchant, deposit kept | `not_received` 10/13 | Labelling ambiguity: "paid, service not provided" fits `not_received` |
| O03 | Hotel added an unexplained charge after checkout | `unauthorized_fraud` 12/13 | Labelling ambiguity: an unexplained charge the customer did not agree to fits `unauthorized_fraud` |

Finding: the low recall is mostly **golden-label / rubric ambiguity**, not model error. Safety impact:
O03 errs toward `fraud_ops` (human); O02 lands in `standard` (routine analyst handling).
Action before prod: clarify `other` vs `not_received` / `unauthorized_fraud` in the labeling policy and
rubric criteria (would be rubric v1.2.0 + re-run; needs budget).

### 2. fraud_ops precision 0.91 -> 0.82

Under the proposal 31 disputes newly reach `fraud_ops`:
- 11 have a golden `fraud_ops` lane (recall gain: real first-party fraud that 0.50 missed).
- **12 are `incorrect_amount` disputes** (9 golden `fast_track`, 3 golden `specialist`).
- 8 others (scattered).

Root cause (rubric): first-party-fraud indicator (c) reads "dates or amounts that contradict each other".
An incorrect-amount dispute is, by definition, a charge that contradicts the receipt. Median fraud_p by
true reason (non-fraud disputes): incorrect_amount 0.095 (14/52 >= 0.20), every other reason <= 0.042
(<= 3 >= 0.20). At the active 0.50 threshold this costs 2 disputes; at the proposed 0.20 it costs 14.

Finding: the precision loss is concentrated in one reason and has a rubric cause. Routing to human fraud
review is safe but costly and may harm customer experience (a legitimate overcharge treated as
suspicious). Recommendation: **do not activate 0.20 as-is.** Options for review:
1. Rubric v1.2.0: restrict indicator (c) to contradictions *within the customer's own account*
   ("the customer's own statements contradict each other"), then re-run and re-sweep.
2. Keep fraud_ops_threshold at 0.50 and accept lower fraud recall (0.907 on all 600).

### 3. Fast-track sample size

| Fold | fast_track routed | Correct | Golden fast_track |
|---|---|---|---|
| 0 (train) | 24 | 24 | 38 |
| 1 (holdout) | 16 | 16 | 27 |

40/40 correct across both folds. With 16 holdout cases the one-sided 95% lower bound on precision is
about 0.83 (rule of three: 1 - 3/16), so "1.00" must not be read as proven. Action: an independent
synthetic set (new seed) or a sample of real, labelled disputes before activation.

### 4. Production unchanged / auditability

- Active: rubric v1.1.0, routing r1.0.1. Proposal status PROPOSED (`source = EVAL_SWEEP`).
- Audit trail: `CONFIG.ROUTING_CONFIG` (versions + approvers), `AUDIT.EVAL_RUNS` (every evaluation),
  `AUDIT.EVAL_BASELINES` (approved baseline + approver), `results/regression_gate_20261205.txt`.

## Decision needed (not taken)

Approve, amend (e.g. keep fraud_ops_threshold 0.50) or reject the proposal after the rubric question in
check 2 is resolved. Activation command, for the record only:
`CALL DISPUTE_TRIAGE_DEV.CONFIG.APPROVE_ROUTING_CONFIG('r1.1.0-proposed-20261205033014');`
