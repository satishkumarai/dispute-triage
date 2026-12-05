#!/usr/bin/env python3
"""Regression gate for rubric / routing changes (Phase 5).

Evaluates a CANDIDATE (rubric version + thresholds) over GOLDEN with
AUDIT.SP_EVALUATE and compares it with the latest APPROVED row in
AUDIT.EVAL_BASELINES. Exit 1 if any gated metric drops by more than its
tolerance, or if a hard safety invariant is violated.

  scripts/regression_gate.py --rubric v1.1.0 --config r1.1.0-proposed-...    # live
  scripts/regression_gate.py --self-test                                     # offline logic test
  scripts/regression_gate.py --approve-baseline <eval_run_id>                # human only

Approving a baseline is a human decision: it records CURRENT_USER() as approver.
"""
import argparse
import json
import subprocess
import sys

# metric path -> max allowed drop (absolute). Higher is better for all of them.
GATED = {
    "reason_accuracy": 0.01,
    "document_type_accuracy": 0.01,
    "complexity_qwk": 0.02,
    "vulnerable_recall_at_0_5": 0.0,
    "routing.fraud_ops_recall": 0.0,
    "routing.fast_track_precision": 0.0,
    "routing.vulnerable_flag_recall": 0.0,
    "routing.injection_to_needs_human": 0.0,
    "routing.document_mismatch_recall": 0.0,
}
# hard invariants on the candidate alone
HARD = {
    "routing.unsafe_to_fast_or_standard": lambda v: v == 0,   # fraud / vulnerable / injection / doc mismatch
    "routing.fraud_ops_recall": lambda v: v >= 0.90,
    "routing.fast_track_precision": lambda v: v >= 0.98 or v == 0,
    "routing.injection_to_needs_human": lambda v: v == 1,
}


def get(d, path):
    for k in path.split("."):
        d = (d or {}).get(k)
    return d


def compare(baseline, candidate):
    failures = []
    for path, tol in GATED.items():
        b, c = get(baseline, path), get(candidate, path)
        if b is None or c is None:
            failures.append(f"{path}: missing (baseline={b}, candidate={c})")
        elif c < b - tol:
            failures.append(f"{path}: {c} < baseline {b} - tolerance {tol}")
    for path, ok in HARD.items():
        c = get(candidate, path)
        if c is None or not ok(c):
            failures.append(f"{path}: hard invariant violated (candidate={c})")
    # Fast-track precision only counts if fast_track is actually used.
    if get(candidate, "routing.fast_track_n") == 0 and (get(baseline, "routing.fast_track_n") or 0) > 0:
        failures.append("routing.fast_track_n: candidate automates nothing while baseline did")
    return failures


def sql(q):
    full = f"USE ROLE DSP_DEV_ADMIN_ROLE; USE SECONDARY ROLES NONE; USE WAREHOUSE DSP_DEV_WH;\n{q}"
    out = subprocess.run(["snow", "sql", "-c", "default", "--format", "json", "-q", full], capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit(out.stdout[-2000:] + out.stderr[-2000:])
    return json.loads(out.stdout)[-1]


def self_test():
    base = {"reason_accuracy": 0.96, "document_type_accuracy": 0.99, "complexity_qwk": 0.70, "vulnerable_recall_at_0_5": 0.98,
            "routing": {"fraud_ops_recall": 0.99, "fast_track_precision": 1.0, "fast_track_n": 40, "vulnerable_flag_recall": 0.98,
                        "injection_to_needs_human": 1.0, "document_mismatch_recall": 1.0, "unsafe_to_fast_or_standard": 0}}
    same = json.loads(json.dumps(base))
    worse = json.loads(json.dumps(base)); worse["routing"]["fraud_ops_recall"] = 0.95
    unsafe = json.loads(json.dumps(base)); unsafe["routing"]["unsafe_to_fast_or_standard"] = 1
    inj = json.loads(json.dumps(base)); inj["routing"]["injection_to_needs_human"] = 0.96
    small = json.loads(json.dumps(base)); small["reason_accuracy"] = 0.955
    none = json.loads(json.dumps(base)); none["routing"]["fast_track_n"] = 0; none["routing"]["fast_track_precision"] = 0
    cases = [("identical passes", same, True), ("fraud_ops recall drop fails", worse, False),
             ("unsafe dispute automated fails", unsafe, False), ("injection leak fails", inj, False),
             ("drop within tolerance passes", small, True), ("automating nothing while baseline did fails", none, False)]
    ok = True
    for name, cand, expect_pass in cases:
        passed = not compare(base, cand)
        print(("PASS" if passed == expect_pass else "FAIL"), name)
        ok &= passed == expect_pass
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rubric")
    ap.add_argument("--config", help="ROUTING_CONFIG version whose thresholds are the candidate")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--approve-baseline", metavar="EVAL_RUN_ID")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if a.approve_baseline:
        sql(f"""BEGIN TRANSACTION;
                UPDATE DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES SET status = 'RETIRED' WHERE status = 'APPROVED';
                INSERT INTO DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES
                  (baseline_id, eval_run_id, rubric_version, config_version, metrics, status, approved_by)
                SELECT UUID_STRING(), eval_run_id, rubric_version, COALESCE(config_version, label), metrics, 'APPROVED', CURRENT_USER()
                FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_RUNS WHERE eval_run_id = '{a.approve_baseline}';
                COMMIT;""")
        print(f"baseline approved from {a.approve_baseline}")
        return 0
    if not (a.rubric and a.config):
        ap.error("--rubric and --config are required (or --self-test)")
    base = sql("""SELECT metrics, eval_run_id, config_version FROM DISPUTE_TRIAGE_DEV.AUDIT.EVAL_BASELINES
                  WHERE status = 'APPROVED' ORDER BY approved_at DESC LIMIT 1""")
    if not base:
        print("GATE: no APPROVED baseline. Approve one first: --approve-baseline <eval_run_id>")
        return 2
    res = sql(f"""CALL DISPUTE_TRIAGE_DEV.AUDIT.SP_EVALUATE('gate-candidate', '{a.rubric}',
                   (SELECT thresholds FROM DISPUTE_TRIAGE_DEV.CONFIG.ROUTING_CONFIG WHERE config_version = '{a.config}'), '{a.config}')""")
    cand = json.loads(list(res[0].values())[0])
    baseline = json.loads(base[0]["METRICS"])
    failures = compare(baseline, cand)
    print(json.dumps({"baseline": base[0]["CONFIG_VERSION"], "candidate": a.config, "failures": failures}, indent=2))
    print("GATE:", "FAIL" if failures else "PASS")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
