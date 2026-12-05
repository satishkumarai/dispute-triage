#!/usr/bin/env bash
# Upload the synthetic dispute PDFs (data/documents/*.pdf) to RAW.DISPUTE_DOCS.
# Idempotent: OVERWRITE = FALSE skips files already on the stage. No AI calls.
# AUTO_COMPRESS = FALSE: AI_PARSE_DOCUMENT needs the original PDF bytes.
# Usage: scripts/upload_documents.sh [connection]
set -euo pipefail
CONN="${1:-default}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
N=$(ls "$ROOT"/data/documents/*.pdf | wc -l)
snow sql -c "$CONN" -q "USE ROLE DSP_DEV_ADMIN_ROLE; USE WAREHOUSE DSP_DEV_WH;
PUT 'file://$ROOT/data/documents/*.pdf' @DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS/documents/ AUTO_COMPRESS = FALSE OVERWRITE = FALSE;
ALTER STAGE DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS REFRESH;" > /dev/null
ON_STAGE=$(snow sql -c "$CONN" --format json -q "USE ROLE DSP_DEV_ADMIN_ROLE; USE WAREHOUSE DSP_DEV_WH;
SELECT COUNT(*) n FROM DIRECTORY(@DISPUTE_TRIAGE_DEV.RAW.DISPUTE_DOCS) WHERE relative_path LIKE 'documents/%.pdf'" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)[-1][0]['N'])")
echo "local PDFs: $N, on stage: $ON_STAGE"
[ "$N" = "$ON_STAGE" ]
