#!/usr/bin/env bash
# Phase 3 smoke run: 20 GOLDEN disputes through ENQUEUE -> PARSE -> DECIDE -> FLATTEN,
# run twice. The second pass must make zero AI calls.
# Usage: scripts/run_smoke.sh [connection]
set -euo pipefail
CONN="${1:-default}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/results/smoke_$(date -u +%Y%m%dT%H%M%SZ).json"

snow sql -c "$CONN" -f "$ROOT/tests/smoke/smoke_set.sql" > /dev/null
# ADMIN reads the ids (PIPELINE cannot read GOLDEN/SMOKE_SET); only ids cross over.
IDS=$(snow sql -c "$CONN" --format json -q "USE ROLE DSP_DEV_ADMIN_ROLE;
  SELECT ARRAY_AGG(dispute_id) WITHIN GROUP (ORDER BY dispute_id)::STRING ids FROM DISPUTE_TRIAGE_DEV.AUDIT.SMOKE_SET" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[-1][0]['IDS'])")

run_pass () {
  snow sql -c "$CONN" --format json -q "
USE ROLE DSP_DEV_PIPELINE_ROLE; USE SECONDARY ROLES NONE; USE WAREHOUSE DSP_DEV_WH;
CALL DISPUTE_TRIAGE_DEV.PARSED.SP_BACKFILL(PARSE_JSON('$IDS'));
CALL DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE(20);
CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE(20, 5);
CALL DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN();" \
  | python3 -c "
import sys, json
d = json.load(sys.stdin)
steps = {}
for rs in d:
    for r in rs:
        for k, v in r.items():
            if k.startswith('SP_'):
                steps[k] = json.loads(v)
print(json.dumps(steps))"
}

P1=$(run_pass); echo "pass1 $P1"
P2=$(run_pass); echo "pass2 $P2"
python3 - "$P1" "$P2" "$OUT" <<'PY'
import json, sys
p1, p2, out = json.loads(sys.argv[1]), json.loads(sys.argv[2]), sys.argv[3]
def ai(p):
    return (p.get("SP_PARSE", {}).get("documents_parsed", 0) + p.get("SP_PARSE", {}).get("translations", 0)
            + p.get("SP_DECIDE", {}).get("model_calls", 0))
res = {"pass1": p1, "pass2": p2, "ai_calls_pass1": ai(p1), "ai_calls_pass2": ai(p2)}
json.dump(res, open(out, "w"), indent=2)
print(f"AI calls pass1={res['ai_calls_pass1']} pass2={res['ai_calls_pass2']} -> {out}")
# Pass 1 may be 0 on a re-run of an already-processed set; pass 2 must always be 0.
print("fresh run" if res["ai_calls_pass1"] > 0 else "already processed: pass1 made no calls")
sys.exit(0 if res["ai_calls_pass2"] == 0 else 1)
PY
