#!/usr/bin/env bash
# Run every tests/test_*.sql via Snowflake CLI, collect rows that carry
# TEST_NAME/PASSED/ROWS_CHECKED/DETAIL, write results/<run>.csv, and exit
# non-zero if any test failed or checked zero rows.
# Usage: scripts/run_tests.sh [connection] [pattern]
set -euo pipefail
CONN="${1:-default}"
PATTERN="${2:-test_*.sql}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/results/tests_$(date -u +%Y%m%dT%H%M%SZ).csv"
mkdir -p "$ROOT/results"
TMP="$(mktemp -d)"
for f in "$ROOT"/tests/$PATTERN; do
  snow sql -c "$CONN" -f "$f" --format json > "$TMP/$(basename "$f").json" 2> "$TMP/$(basename "$f").err" || {
    echo "ERROR running $f"; cat "$TMP/$(basename "$f").err"; exit 2; }
done
python3 - "$TMP" "$OUT" <<'PY'
import csv, glob, json, os, sys
tmp, out = sys.argv[1], sys.argv[2]
rows = []
for p in sorted(glob.glob(os.path.join(tmp, "*.json"))):
    data = json.load(open(p))
    sets = data if data and isinstance(data[0], list) else [data]
    for rs in sets:
        for r in rs:
            if "TEST_NAME" in r:
                ok = str(r["PASSED"]).lower() == "true" and int(r["ROWS_CHECKED"] or 0) > 0
                rows.append([os.path.basename(p)[:-5], r["TEST_NAME"], ok, r["ROWS_CHECKED"], r["DETAIL"]])
# Never publish identities: blank any DETAIL that names the current user or role lists.
import getpass, os, re
for r in rows:
    if re.search(r'"roles"|CURRENT_USER|@', str(r[4])) and "HASH:" not in str(r[4]):
        r[4] = "[redacted]"
with open(out, "w", newline="") as fh:
    w = csv.writer(fh); w.writerow(["file", "test", "passed", "rows_checked", "detail"]); w.writerows(rows)
fails = [r for r in rows if not r[2]]
for r in rows:
    print(("PASS" if r[2] else "FAIL"), r[1], f"(rows={r[3]})", "" if r[2] else r[4])
print(f"\n{len(rows)-len(fails)} passed, {len(fails)} failed -> {out}")
if not rows: print("FAIL: zero tests collected"); sys.exit(1)
sys.exit(1 if fails else 0)
PY
