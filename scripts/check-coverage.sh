#!/usr/bin/env bash

# Compares the totals of an `llvm-cov export -summary-only` report with a minimum percentage for lines, functions and regions.
# It reads the JSON with plutil and compares with awk because both ship with every macOS, so the gate needs nothing beyond the OS.
set -euo pipefail

usage() {
  echo "usage: check-coverage.sh LABEL REPORT LINES FUNCTIONS REGIONS" >&2
  exit 2
}

if [ "$#" -ne 5 ]; then
  usage
fi

# awk reads a floor that does not start with a number as zero, which every coverage passes, as it does a negative floor, so each floor is a non-negative decimal number or the gate stops.
for floor in "$3" "$4" "$5"; do
  if ! [[ "$floor" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    usage
  fi
done

label="$1"
report="$2"
measurements=""
failures=""

check_metric() {
  local metric="$1" floor="$2" percent covered count shown
  percent="$(/usr/bin/plutil -extract "data.0.totals.$metric.percent" raw -o - "$report")"
  covered="$(/usr/bin/plutil -extract "data.0.totals.$metric.covered" raw -o - "$report")"
  count="$(/usr/bin/plutil -extract "data.0.totals.$metric.count" raw -o - "$report")"
  # Truncated to two places, not rounded, so a value just below a floor never prints as the floor it failed.
  shown="$(/usr/bin/awk -v percent="$percent" 'BEGIN { shown = sprintf("%.2f", percent); if (shown + 0 > percent + 0) shown = sprintf("%.2f", shown - 0.01); printf "%s", shown }')"
  measurements="${measurements:+$measurements; }$metric $shown% ($covered/$count, minimum $floor%)"
  if /usr/bin/awk -v percent="$percent" -v floor="$floor" 'BEGIN { exit !(percent + 0 < floor + 0) }'; then
    failures="${failures}error: $label $metric coverage $shown% is below $floor%"$'\n'
  fi
}

check_metric lines "$3"
check_metric functions "$4"
check_metric regions "$5"

echo "$label: $measurements"
if [ -n "$failures" ]; then
  printf '%s' "$failures" >&2
  exit 1
fi
