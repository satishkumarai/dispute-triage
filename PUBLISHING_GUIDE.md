# Publishing Guide: Dispute Triage on Snowflake Decision

This guide covers publishing the two-part Medium series and the `dispute-triage` repository. It includes the architecture, deployment and reproduction steps, where each figure goes, limitations, and compliance caveats.

> **Status at packaging time (2026-12-05).** Rubric v1.1.0 and routing config r1.0.1 are APPROVED and active in DEV. Proposal `r1.1.0-proposed-20261205033014` is **PROPOSED (not active)** pending compliance review. Tasks and the drift alert are **suspended**. Rubric v1.2.0 is not started; it needs a separate budget of about 600 AI calls. Phase 7 made **no AI calls** (D55).

---

## 1. Package contents

| Path | What |
|---|---|
| `docs/article/series_part1.md` | Part 1: architecture, evaluation, what broke |
| `docs/article/series_part2.md` | Part 2: calibration, thresholds, regression gate, operational safety |
| `docs/images/*.png` | 9 figures rendered from live queries (the query is in each footer) |
| `docs/evidence_log.md` | D1–D55: every number in the articles, with its source |
| `docs/review/proposal_r1.1.0_review.md` | Human review of the threshold proposal |
| `docs/domain_design.md`, `labeling_policy.md`, `assumptions.md` | Design, label policy, assumptions A1–A17 |
| `results/` | Batch reports, evaluation JSON, calibration and per-class CSVs, sweep, gate output, test runs |
| `sql/`, `scripts/`, `config/`, `tests/` | Complete, idempotent source |

## 2. Architecture (one paragraph and a diagram)

Disputes land in `RAW.RAW_DISPUTES_INTAKE`, which has PII tags and tag-based masking. A stream feeds `INTAKE_QUEUE`. `AI_PARSE_DOCUMENT` and `AI_TRANSLATE` produce `PARSED.DISPUTE_TEXT`. One `AI_COMPLETE(model => 'snowflake-decision')` call per dispute answers six typed questions from the approved rubric. Each call is idempotent on `(intake_id, SHA2(text), rubric_version, model)` and is logged append-only in `DECISION.DECISION_CALLS`. `ROUTING.SP_ROUTE` applies fail-closed rules under the approved routing config and writes `ROUTING.DISPUTE_ROUTES` with deterministic deadlines. Serving views, the audit log, cost tables and merchant `AI_AGG` summaries sit on top. The AI **routes only**: it never decides liability, provisional credit, chargebacks or case closure, and fraud always goes to people.

The diagram in Part 1 ("Architecture") is the canonical version. Medium renders code blocks in monospace, so it can be pasted as-is.

## 3. Deploy (DEV)

Prerequisites: Snowflake CLI with a connection whose role can run each file (00, 01, 02, 11 and the account grants need ACCOUNTADMIN), Python 3.11+ with `reportlab==4.*` and `matplotlib`.

```bash
python3 scripts/generate_synthetic.py                  # deterministic (seed 42); no AI calls
scripts/deploy.sh dev --connection <conn>              # DB, roles, masking, config, DSP_DEV_WH (XS) + DSP_DEV_RM
scripts/deploy.sh dev --connection <conn> --with-account-grants   # ONLY after approval: EXECUTE TASK, AI grants
scripts/upload_documents.sh <conn>                     # 72 PDFs to RAW.DISPUTE_DOCS
scripts/run_smoke.sh <conn>                            # 20 disputes, ~29 AI calls; 2nd pass 0 calls
scripts/run_batch.py 1 ... 4                           # 150 disputes per batch, spend guard + call cap
scripts/run_tests.sh <conn>                            # 141 checks; non-zero exit on any failure
```

Run the pipeline as `DSP_DEV_PIPELINE_ROLE` with `USE SECONDARY ROLES NONE`. Tasks are created **suspended**, and resuming them is a separate operational decision.

## 4. Reproduce the evaluation (no AI calls once the run exists)

```sql
CALL DISPUTE_TRIAGE_DEV.ROUTING.SP_ROUTE();                                -- idempotent: 0 new rows if unchanged
CALL DISPUTE_TRIAGE_DEV.AUDIT.SP_THRESHOLD_SWEEP(0.98, 0.90, 10, 0);       -- tune fold 0, report fold 1
SELECT * FROM DISPUTE_TRIAGE_DEV.AUDIT.V_CALIBRATION ORDER BY measure, bin_lo;
```

```bash
python3 scripts/regression_gate.py --self-test
python3 scripts/regression_gate.py --rubric v1.1.0 --config r1.1.0-proposed-20261205033014
python3 scripts/render_figures.py --connection <conn> --out docs/images   # read-only, no AI calls
```

**Reproducibility notes:**

- **Data:** the generator is byte-identical across runs (SQL and all 72 PDFs; D8).
- **Pipeline:** re-running it on unchanged text makes 0 AI calls (D18).
- **Model output:** Decision answers are *not* guaranteed identical across model updates. A fresh run in another account should match the patterns (calibration shape, 0 unsafe automations, the document-type fix), but the exact decimals will differ. Treat every number as "measured on 2026-12-05".
- **Cost:** costs come from `SNOWFLAKE.ACCOUNT_USAGE`, which lags by minutes to hours. The batch runner polls until its query tags appear (latency observed: 1.2–2.4 min, D16).

## 5. Figure placement

> The articles were restructured for Snowflake's Medium guidelines. `docs/article/publishing_notes.md` has the current placement (including Mermaid diagrams), titles, SEO, tags and verification notes, and supersedes the table below where section names differ.

| Figure | File | Place in | Directly after |
|---|---|---|---|
| 1 | `p1_idempotency.png` | Part 1 | "Idempotency is the cost control" paragraph |
| 2 | `p1_masking.png` | Part 1 | "Governance in the data" paragraph |
| 3 | `p1_rubric_versions.png` | Part 1 | Gate table in "What broke" §2 |
| 4 | `p1_cost.png` | Part 1 | "What it cost" heading |
| 5 | `p1_lane_mix_active.png` | Part 1 | "Where Part 1 leaves us" |
| 6 | `p2_calibration.png` | Part 2 | Step 1 heading |
| 7 | `p2_threshold_grid.png` | Part 2 | "Result" heading under Step 2 |
| 8 | `p2_active_vs_proposed.png` | Part 2 | Holdout paragraph |
| 9 | `p2_regression_gate.png` | Part 2 | Gate PASS paragraph |

Cover image suggestion: crop `p2_active_vs_proposed.png` (Part 2) or `p1_rubric_versions.png` (Part 1). Keep the footers visible in the article body, because they are the provenance.

## 6. Medium mechanics

1. Import the markdown, or paste section by section. Medium does not import tables: either paste each table as a code block or upload it as an image (render it from the markdown in a viewer).
2. Upload images in the positions above. Medium strips relative image links, so re-insert each image manually.
3. Use Medium's code block (```) for SQL. Keep each snippet under about 25 lines.
4. Publish Part 1 with the repository public, and link the repo at the top and bottom. Publish Part 2 a few days later, link it from Part 1 ("Part 2 is live: …"), and link back.
5. Suggested tags: Snowflake, Generative AI, Banking, Data Engineering, MLOps.

## 7. Pre-publication checklist

- [ ] Both articles carry the **synthetic-data caveat** at the top and the disclaimer at the bottom.
- [ ] Every number traces to an evidence ID. Spot-check: Part 1 cost total = D53; Part 2 holdout = D39; specialist detail = D54.
- [ ] The proposal is described as **PROPOSED, not active**, everywhere.
- [ ] `python3 scripts/lint.py` passes (no account identifiers, user names or tokens in the repo).
- [ ] The repo contains no real customer data, only synthetic `DSP-DEV-*` disputes.
- [ ] Replace `<ACCOUNT>` / `<conn>` placeholders only in your local copy, never in the published repo.
- [ ] LICENSE (Apache-2.0), SECURITY.md and CONTRIBUTING.md are present.

## 8. Limitations (state these in the articles and the README)

- **Synthetic data only.** The disputes, documents and golden labels were written by the author's generator. Accuracy on real customers is unknown, and real text is messier, longer, more varied and more adversarial.
- **Author-written labels.** Where the label policy is ambiguous (template O02 / O03 for `other`, D45), "accuracy" measures agreement with one person's reading.
- **Small samples.** Fast-track precision rests on 16 holdout disputes (95% lower bound about 0.83, D47). The 25 injections cover four pattern families, not open-ended attacks.
- **One model, one day.** All results come from `snowflake-decision` on 2026-12-05, and model updates can change them.
- **Complexity is weak.** 0.335 exact and QWK 0.701. It is used only at coarse cut-offs, and it is the reason two complexity-4 disputes lose specialist handling under the proposal (D54).
- **Rubric indicator (c)** inflates fraud scores on `incorrect_amount` disputes (D46). The fix (v1.2.0) is not done.
- **Cost figures** are for this small run on one account and say nothing about price at volume.

## 9. Compliance caveats

- This is an engineering prototype, not a compliant dispute system. It does **not** implement any card-network rule set or any statutory or regulatory dispute timeline. `response_due_days = 10` and `vulnerable_contact_hours = 24` are **DEV placeholders** (A7) and must be set by compliance.
- The AI **routes only**. Liability, provisional credit, chargebacks and closure stay with people and are out of scope.
- Vulnerable-customer handling (A3) and fraud-plus-vulnerable routing (A4: primary `fraud_ops`, secondary `specialist`) need compliance sign-off before any real use.
- The model reads customer narratives, so the pipeline role sees narrative text in clear (A5). Where that data may be processed is a data-protection decision.
- Fairness: the injection guard and rubric tell the model to ignore protected characteristics, but **no fairness evaluation was done** on real populations. The synthetic set covers six languages, which is not a fairness test.
- Activating any threshold change requires: compliance review of the trade-offs (`docs/review/proposal_r1.1.0_review.md`), an independent validation set, a passing regression gate, and an explicit, logged `CONFIG.APPROVE_ROUTING_CONFIG` call.
- The articles are not legal or compliance advice.

## 10. Open decisions (unchanged by Phase 7)

| Decision | Owner | Blocker |
|---|---|---|
| Activate `r1.1.0-proposed-20261205033014` | Compliance + product owner | Review of D41/D46/D47/D54 trade-offs |
| Rubric v1.2.0 (narrow indicator (c), clarify `other`) | Owner | Budget approval of about 600 AI calls |
| Independent fast-track validation set | Owner | Data generation + budget |
| Resume tasks / drift alert | Operations | Activation decision |
