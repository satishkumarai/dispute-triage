# Security Policy

## Reporting a vulnerability

Please **do not** open a public issue. Email **<MAINTAINER_EMAIL>** with a description, steps to
reproduce and impact. You will get an acknowledgement within 5 business days.

## Scope

This is a reference implementation using synthetic data. Security-relevant areas:

| Area | Control in this repo | Where |
|---|---|---|
| PII exposure | Tag-based masking; clear text only for the **primary** ANALYST role (all PII, including account number and card last 4) or PIPELINE (narratives). Secondary roles cannot unlock PII. | `sql/02_governance.sql`, `tests/test_02_masking.sql` |
| Label leakage | Ground truth (`AUDIT.GOLDEN_DISPUTES`, `AUDIT.SMOKE_SET`) is not readable by the pipeline role | `sql/06_golden.sql`, `tests/test_05_pipeline.sql` |
| Prompt injection | Customer text is passed only as Decision `state`; every question says to ignore embedded instructions; Phase 4 adds a multilingual pattern guard that routes to human review | `config/rubric.v1.json` |
| Tampering with model output | Pipeline role has INSERT only on `DECISION_CALLS`, `DECISION_FLAT`, `PIPELINE_RUNS` | `sql/01_roles.sql`, `sql/08_pipeline_tables.sql` |
| Bypass via other roles | Pipeline procedures refuse to run unless `CURRENT_ROLE()` is the pipeline role | `sql/09_pipeline_procs.sql` |
| Secrets | None in code. Authentication comes from your Snowflake CLI connection. | `.gitignore` |
| Card data | Only the last 4 digits are stored; no full card numbers. Tests reject 13-19 digit runs in text (Phase 2) | `sql/05_raw_intake.sql` |

## Known limitations

- Snowflake grants `SNOWFLAKE.CORTEX_USER` and `USE AI FUNCTIONS` to `PUBLIC` by default. Until you
  revoke them, any role can call AI functions; masking and RBAC are then the effective controls.
  This project does not revoke them (other projects may rely on PUBLIC); see `docs/assumptions.md` A10.
- Roles with `OWNERSHIP` (ADMIN, ACCOUNTADMIN) can alter the masking policy or grant themselves
  privileges. Monitor policy changes through `ACCOUNT_USAGE` (Phase 6).
- Snowflake Decision is a preview feature; review its terms before using it with real data.
