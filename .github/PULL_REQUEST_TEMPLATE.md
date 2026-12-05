## Summary

## Checklist
- [ ] `python3 scripts/lint.py` passes (headers, comments, idempotency, no identifiers)
- [ ] `python3 scripts/render_seed.py --check` passes
- [ ] SQL is idempotent (ran it twice; second run changed nothing)
- [ ] New tables / columns / tasks have `COMMENT`s
- [ ] `scripts/run_tests.sh` passes; new `results/tests_<ts>.csv` committed if output changed
- [ ] No real data, account locators, user names, query IDs or secrets
- [ ] Evidence log updated if observed behaviour changed
- [ ] AI spend of this change: ____ calls (or none)

## Rubric / routing changes only
- [ ] New version created (approved versions are immutable)
- [ ] Regression gate result attached (Phase 5)
