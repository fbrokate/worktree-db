#!/usr/bin/env bash
# Run every test file. DB_URL=postgresql://… also runs the integration test.
set -u
cd "$(dirname "$0")" || exit 1
rc=0
for t in ./*.test.sh; do
  echo "── $t"
  bash "$t" || rc=1
done
if [ "$rc" -eq 0 ]; then echo "✓ all passed"; else echo "✗ failures above"; fi
exit "$rc"
