#!/bin/bash
# The nightly pull of sent trip logs onto the owner's Mac (Docs/REPORTS.md 4.8, 4.9). launchd runs it; install it once with
# Scripts/install-nightly-logs.sh. It copies what the server holds, opens it with the log key in this Mac's Keychain, deletes
# it from the server (`npm run pull-logs`), then deletes pulled folders older than the 12 months Docs/PRIVACY.md promises,
# then measures the time estimates against the trips (`peoplemaps-learn`, Docs/LEARNING.md) and writes learn/report.txt.
#   Scripts/nightly-logs.sh [--dry-run]     --dry-run lists what is on the server and what would expire, and changes nothing
# Real logs never go in the repository: everything lands in ~/atrium/peoplemaps/logs (or $PEOPLEMAPS_LOGS).
set -u
repo="$(cd "$(dirname "$0")/.." && pwd)"
logs="${PEOPLEMAPS_LOGS:-$HOME/atrium/peoplemaps/logs}"
keep_days="${PEOPLEMAPS_LOG_KEEP_DAYS:-365}"
dry=""; [ "${1:-}" = "--dry-run" ] && dry=1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$logs"

run() {
  echo "== $(date -u +%Y-%m-%dT%H:%M:%SZ) nightly-logs${dry:+ (dry run)}"
  cd "$repo/Backend" || { echo "no Backend folder in $repo"; return 1; }
  [ -d node_modules ] || npm ci --silent || { echo "npm ci failed"; return 1; }
  local status=0
  if [ -n "$dry" ]; then npm run --silent pull-logs -- --list || status=$?
  else npm run --silent pull-logs -- --to "$logs" || status=$?; fi
  # A pulled folder is <received hour>-<batch>: 2026120103-0b6f7a52-3c1d-4e8f-9a2b-1c3d5e7f9a0b. Nothing else is touched.
  local cutoff; cutoff="$(date -u -v-"${keep_days}"d +%Y%m%d%H 2>/dev/null || date -u -d "-${keep_days} days" +%Y%m%d%H)"
  for folder in "$logs"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-*-*-*-*-*; do
    [ -d "$folder" ] || continue
    local name; name="$(basename "$folder")"
    [ "${name:0:10}" \< "$cutoff" ] || continue
    if [ -n "$dry" ]; then echo "would expire $name"; else rm -rf -- "$folder" && echo "expired $name"; fi
  done
  [ -n "$dry" ] || measure || status=$?
  echo "exit $status"
  return "$status"
}

# Extractor rows and the report live beside the logs, in learn/. Graphs of downloaded regions go in learn/graphs/*.bin.
measure() {
  local learn; learn="$(dirname "$logs")/learn"
  mkdir -p "$learn"
  cd "$repo" || return 1
  swift build -c release --product peoplemaps-learn > "$learn/build.log" 2>&1 || { echo "peoplemaps-learn did not build; see $learn/build.log"; return 1; }
  local graphs=()
  for g in "$learn"/graphs/*.bin; do [ -f "$g" ] && graphs+=(--graph "$g"); done
  .build/release/peoplemaps-learn ingest "$logs" --prune --store "$learn/observations.sqlite" --criteria "$repo/Learn/criteria.json" ${graphs[@]+"${graphs[@]}"} || return 1
  .build/release/peoplemaps-learn report --store "$learn/observations.sqlite" --criteria "$repo/Learn/criteria.json" > "$learn/report.txt" || return 1
  echo "report written to $learn/report.txt"
}

if [ -n "$dry" ]; then run; else run >> "$logs/nightly.log" 2>&1; fi
