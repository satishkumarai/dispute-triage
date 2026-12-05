#!/usr/bin/env bash
# Deploy the dispute-triage repo to one environment with the Snowflake CLI.
#
#   scripts/deploy.sh <dev|test|prod> [--connection NAME] [--dry-run] [--with-account-grants]
#
# The SQL is written for DEV (DISPUTE_TRIAGE_DEV, DSP_DEV_*). For test/prod the
# files are rendered into build/<env>/ with _DEV -> _TEST / _PROD, then run in
# order. Synthetic data (06, 07) is loaded in dev and test only. Files not yet
# present (later phases) are skipped.
#
# sql/grants_account.sql changes account-level privileges and only runs with
# --with-account-grants (after explicit approval).
#
# Requires a role that can run each file (see file headers; 00, 01, 02,
# grants_account and 11 need ACCOUNTADMIN). No credentials are read here; the
# Snowflake CLI connection supplies authentication.
set -euo pipefail

ENV="${1:-}"; shift || true
CONN="default"; DRY=0; ACCT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --connection) CONN="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --with-account-grants) ACCT=1; shift ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
done
case "$ENV" in dev|test|prod) ;; *) echo "usage: $0 <dev|test|prod> [--connection NAME] [--dry-run] [--with-account-grants]"; exit 2 ;; esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UP="$(echo "$ENV" | tr a-z A-Z)"
OUT="$ROOT/build/$ENV"
rm -rf "$OUT"; mkdir -p "$OUT"

python3 "$ROOT/scripts/lint.py"
[ -f "$ROOT/scripts/render_seed.py" ] && python3 "$ROOT/scripts/render_seed.py" --check

# 11_cost_controls runs early: it creates DSP_DEV_WH, which 04 onward use.
ORDER=(00_bootstrap 01_roles grants_account 02_governance 03_config_tables 11_cost_controls 04_seed_config
       05_raw_intake 06_golden 07_synthetic_disputes 08_pipeline_tables 09_pipeline_procs 10_tasks
       12_routing 13_evaluation 14_observability 15_enrichment)
for f in "${ORDER[@]}"; do
  [ -f "$ROOT/sql/$f.sql" ] || continue
  if [ "$f" = "grants_account" ] && [ "$ACCT" = 0 ]; then continue; fi
  if [ "$ENV" = "prod" ] && { [ "$f" = "06_golden" ] || [ "$f" = "07_synthetic_disputes" ] || [ "$f" = "13_evaluation" ]; }; then
    continue
  fi
  sed -e "s/DISPUTE_TRIAGE_DEV/DISPUTE_TRIAGE_${UP}/g" -e "s/DSP_DEV/DSP_${UP}/g" -e "s/DEV environment/${UP} environment/g" \
      "$ROOT/sql/$f.sql" > "$OUT/$f.sql"
done
echo "rendered $(ls "$OUT" | wc -l) files -> $OUT"

if [ "$DRY" = 1 ]; then
  echo "dry run: not executing"; exit 0
fi
if [ "$ENV" = "prod" ]; then
  read -r -p "Deploy to PROD with connection '$CONN'? Type PROD to continue: " ok
  [ "$ok" = "PROD" ] || { echo "aborted"; exit 1; }
fi
for f in "${ORDER[@]}"; do
  [ -f "$OUT/$f.sql" ] || continue
  echo "== $f"
  snow sql -c "$CONN" -f "$OUT/$f.sql" > "$OUT/$f.log" 2>&1 || { echo "FAILED: $f (see $OUT/$f.log)"; tail -20 "$OUT/$f.log"; exit 1; }
done
echo "deployed $ENV. Tasks (if any) are suspended; resume them only after tests pass (docs/runbook.md)."
