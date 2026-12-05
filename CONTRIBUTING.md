# Contributing

Thanks for helping improve this reference pipeline.

## Ground rules

- **Synthetic data only.** Never commit real disputes, card data, personal data, account locators, user names,
  query IDs or credentials. `scripts/lint.py` blocks known identifiers; CI runs it on every PR.
- **Idempotent SQL.** Every file in `sql/` must be safe to run twice: `CREATE OR ALTER`,
  `CREATE ... IF NOT EXISTS`, or `MERGE`. Never use `CREATE OR REPLACE TABLE` on data tables.
- **Comments everywhere.** Every table, column, task and procedure has a `COMMENT`.
- **File headers.** Each SQL file starts with Purpose, how to run it, and a "You should see" line.
- **No hard-coded prompts.** Decision prompt text comes only from `CONFIG.DECISION_RUBRIC`.
  Change `config/rubric.v1.json` (or add a new version) and run `python3 scripts/render_seed.py`.
- **Evidence over claims.** If a change alters observed behaviour, add a row to `docs/evidence_log.md`.

## Workflow

1. Open an issue describing the problem or proposal.
2. Branch from `main`, make the change, and run locally:
   ```bash
   python3 scripts/lint.py
   python3 scripts/render_seed.py --check
   scripts/run_tests.sh            # needs a DEV Snowflake environment
   ```
3. Commit the new `results/tests_<ts>.csv` if your change affects test output.
4. Open a PR using the template. Rubric or threshold changes must include regression-gate results
   once Phase 5 lands.

## AI cost

Tests that call AI functions are limited to `tests/smoke/`. Mention any expected AI spend in your PR.
