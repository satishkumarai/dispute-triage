# Dispute Triage with Snowflake Decision

A reference pipeline that triages **card dispute and chargeback intake** inside Snowflake.
One `snowflake-decision` call per dispute (through `AI_COMPLETE`) answers six typed questions:
dispute reason, complexity on an ordered 1-5 rubric, first-party fraud indicators, vulnerable-customer
signals, the attached document's type, and a suggested handling lane. SQL then routes the dispute, failing closed to human review,
and computes response deadlines deterministically.

> **Decision only routes.** It never decides liability, grants or denies provisional credit, files a
> chargeback or closes a case. Fraud signals go to human fraud operations only.

**Status: Phase 6 of 7 (observability).** Audit trail, dashboards, cost, drift check and AI_AGG merchant
summaries are live; total spend 0.356 credits, 1,498 AI calls; 141 tests. Routing proposal held PROPOSED
(docs/review/proposal_r1.1.0_review.md). Phase 5: A holdout-validated threshold PROPOSAL (not applied) lifts automation
from 1.2% to 26.4% at fast-track precision 1.00; 122 tests. Phase 4: Fail-closed routing with deterministic deadlines is live: under the
starting thresholds only 7 of 600 disputes are automated (calibration is Phase 5); injection guard 25/25.
112 tests. Phase 3: All 600 synthetic disputes (72 PDFs) processed in DEV under
rubric v1.1.0 (v1.0.0 kept as history): 0 errors; 0.289 credits and 1,486 AI calls in total, including a
rubric fix and its re-run; a re-run makes 0 calls (88 tests). See docs/evidence_log.md D12-D28. Design: [docs/domain_design.md](docs/domain_design.md).
Snowflake Decision is in **public preview**; behaviour can change.

## ⭐ Support This Project

If you find this Snowflake Decision implementation useful, please consider supporting the project:

- ⭐ **[Star this GitHub repository](https://github.com/satishkumarai/dispute-triage)** — it helps others discover the project.
- Follow me on [GitHub](https://github.com/satishkumarai) for more open-source Snowflake projects.
- Connect on [LinkedIn](https://www.linkedin.com/in/satishkumar-snowflake/) for technical updates and implementation walkthroughs.
- **[Subscribe to Snowflake Chronicles on Medium](https://medium.com/@snowflakechronicles)** for hands-on Snowflake engineering articles.

Learn. Build. Document. Share.

## Project Status

**Current: Phase 6 of 7 — Observability**

Audit trail, dashboards, cost monitoring, drift checks and AI_AGG merchant summaries are live.

| Metric | Result |
|---|---:|
| Total spend | 0.356 credits |
| AI calls | 1,498 |
| Tests | 141 |

**Routing proposal:** `PROPOSED` — not applied. See [`proposal_r1.1.0_review.md`](docs/review/proposal_r1.1.0_review.md).

### Development milestones

**Phase 5 — Threshold calibration**
- Holdout-validated threshold proposal (not applied).
- Potential automation increase: **1.2% → 26.4%**.
- Fast-track precision: **1.00**.
- 122 tests.

**Phase 4 — Fail-closed routing**
- Deterministic response deadlines implemented.
- Only **7 of 600 disputes** automated under initial thresholds; calibration deferred to Phase 5.
- Injection guard: **25/25**.
- 112 tests.

**Phase 3 — Synthetic data processing**
- All **600 synthetic disputes across 72 PDFs** processed in DEV.
- Rubric v1.1.0 (v1.0.0 retained as historical version).
- Zero processing errors.
- Total processing cost: **0.289 credits**, 1,486 AI calls, including rubric correction and re-run.
- Re-running completed work makes **zero additional AI calls**.
- 88 tests.

**Evidence:** [`docs/evidence_log.md`](docs/evidence_log.md), entries D12–D28.

**Architecture:** [`docs/domain_design.md`](docs/domain_design.md).

> **Preview notice:** Snowflake Decision is currently in public preview. Features and behaviour may change.


## Lanes and rule order

| # | Condition (first match wins) | Lane |
|---|---|---|
| 1 | No result / error / empty / injection / `uncertain` | `needs_human` |
| 2 | Unauthorized-use claim or first-party fraud >= threshold | `fraud_ops` (humans only) |
| 3 | Vulnerable customer or complexity >= 4 | `specialist` (+ contact deadline if vulnerable) |
| 4 | Any confidence below its floor, or declared document type differs from the content | `needs_human` |
| 5 | Duplicate / incorrect amount, small amount, low complexity, low fraud, model agrees | `fast_track` |
| 6 | Otherwise | `standard` |

Fraud + vulnerable: primary `fraud_ops`, `secondary_lane = specialist`, contact deadline kept.

## Repository layout

| Path | What |
|---|---|
| `sql/00-07` | Bootstrap, roles, governance (masking v2), config, seed, raw intake, golden labels, synthetic load |
| `sql/11_cost_controls.sql` | `DSP_DEV_WH` + `DSP_DEV_RM`, audited feature-flag changes |
| `config/` | Rubric v1 and routing config r1 (source of truth; `scripts/render_seed.py` renders SQL) |
| `data/documents/` | 72 synthetic PDFs (receipts, merchant letters, statements, police reports) |
| `sql/grants_account.sql` | Account-level grants for the pipeline role (run only after approval) |
| `tests/` | SQL tests; each row returns `TEST_NAME, PASSED, ROWS_CHECKED, DETAIL` |
| `scripts/` | `deploy.sh`, `run_tests.sh`, `lint.py`, `render_seed.py`, `generate_synthetic.py` (seed 42) |
| `docs/` | Domain design, labeling policy, assumptions, evidence log |

## Quick start (DEV)

```bash
pip install reportlab==4.*                    # PDF generation
python3 scripts/generate_synthetic.py         # deterministic; no AI calls
scripts/deploy.sh dev --connection <conn>     # creates DSP_DEV_WH (XS) + monitor; no AI calls
scripts/upload_documents.sh <conn>            # 72 PDFs to RAW.DISPUTE_DOCS
scripts/run_smoke.sh <conn>                   # 20 disputes, ~29 AI calls; 2nd pass 0 calls
scripts/run_batch.py 1                        # 150 disputes per batch with spend guard
scripts/run_tests.sh <conn>                   # 141 checks
python3 scripts/render_figures.py             # 9 article figures from live queries; no AI calls
```

## Articles and publishing

- `docs/article/series_part1.md`: architecture, evaluation, what broke
- `docs/article/series_part2.md`: calibration, thresholds, regression gate, operational safety
- `PUBLISHING_GUIDE.md`: deployment, reproducibility, figure placement, limitations, compliance caveats

All results come from **synthetic** data (seed 42) and are not production performance. Each number traces to `docs/evidence_log.md`.

## License

Apache-2.0. See [LICENSE](LICENSE).
