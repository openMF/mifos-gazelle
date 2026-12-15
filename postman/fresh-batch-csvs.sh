#!/usr/bin/env bash
# Writes one batch CSV per scenario of the Postman collection's folder 4 to postman/data/, copied from the
# sample files (src/utils/batch/bulk-gazelle-*-4.csv) with fresh request_ids, as submit-batch.py does for
# every submission. Run it before every collection run: bulk-processor keys transfers by request_id, so a
# batch that reuses request_ids is counted under an earlier batch or never completes.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../src/utils/batch"
mkdir -p "$HERE/data"
rm -f "$HERE"/data/*.csv

# scenario file : sample it is copied from
SCENARIOS=(
    "4a-mojaloop.csv:bulk-gazelle-mojaloop-4.csv"
    "4b-closedloop.csv:bulk-gazelle-closedloop-4.csv"
    "4c-govstack-mojaloop.csv:bulk-gazelle-mojaloop-4.csv"
    "4d-govstack-closedloop.csv:bulk-gazelle-closedloop-4.csv"
    "4e-programme-closedloop.csv:bulk-gazelle-closedloop-4.csv"
)

for entry in "${SCENARIOS[@]}"; do
    out="${entry%%:*}"
    sample="${entry#*:}"
    python3 - "$SRC/$sample" "$HERE/data/$out" <<'EOF'
import csv, sys, uuid
src, dst = sys.argv[1], sys.argv[2]
with open(src, newline="") as f:
    reader = csv.DictReader(f)
    fields, rows = reader.fieldnames, list(reader)
with open(dst, "w", newline="") as f:
    writer = csv.DictWriter(f, fieldnames=fields)
    writer.writeheader()
    for row in rows:
        row["request_id"] = str(uuid.uuid4())
        writer.writerow(row)
EOF
    echo "wrote $HERE/data/$out (from $sample)"
done
