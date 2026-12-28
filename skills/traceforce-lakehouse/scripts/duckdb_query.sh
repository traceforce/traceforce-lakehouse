#!/usr/bin/env bash
# Run one read-only SQL statement against the local (trial) lakehouse, the DuckDB database Scout
# builds on this device from its lakehouse folder, through Scout's own duckdb CLI, and print the
# result as CSV. No sign-in.
#
#   duckdb_query.sh "SELECT count(*) FROM agent_events"
#   duckdb_query.sh -f query.sql
#
# Scout's database and CLI:
#   macOS   /Library/Application Support/Traceforce/lakehouse/db/lakehouse.duckdb
#           /Applications/Traceforce.app/Contents/MacOS/duckdb
#   Windows C:\ProgramData\Traceforce\lakehouse\db\lakehouse.duckdb
#           C:\Program Files\Traceforce\duckdb.exe
#   Linux   /var/lib/traceforce/lakehouse/db/lakehouse.duckdb
#           /opt/traceforce/bin/duckdb
# TRACEFORCE_LAKEHOUSE_DB and TRACEFORCE_DUCKDB override them (tests).
#
# Optional: TRACEFORCE_LAKEHOUSE_MAX_ROWS rows to print (default 200; 0 = all).
# Output: CSV on stdout, a NULL as an empty cell as the other scripts print it; "-- 0 rows" and any
# truncation note on stderr.
# Exit 1 with DuckDB's error when the query fails, when Scout is still updating the database, or when
# this account may not read it; 2 refused; 3 no local lakehouse on this device (local storage is off,
# or Scout hasn't built it).
#
# Read-only: the database opens read-only, with no access to other files, the network or
# extensions (DuckDB won't turn that back on); in UTC, as ts is. The keyword check only fails faster.
set -euo pipefail
export DUCKDB_AGENT_MODE=0 # duckdb 2.x formats output for coding agents; this script reads text

MAX_ROWS="${TRACEFORCE_LAKEHOUSE_MAX_ROWS:-200}"
if [[ "${1:-}" == "-f" ]]; then
  SQL="$(cat "$2")"
else
  SQL="${1:-}"
fi
if [[ -z "$SQL" ]]; then
  echo "usage: $0 \"SQL\" | -f file.sql" >&2
  exit 2
fi
FIRST="$(printf '%s\n' "$SQL" | grep -vE '^[[:space:]]*(--|$)' | awk '{print toupper($1); exit}')"
case "$FIRST" in
  SELECT|WITH|FROM|SHOW|DESCRIBE|DESC|SUMMARIZE|EXPLAIN) ;;
  *) echo "refusing to run a non-read statement (first keyword: $FIRST)" >&2; exit 2 ;;
esac

case "$(uname -s)" in
  Darwin) DB="/Library/Application Support/Traceforce/lakehouse/db/lakehouse.duckdb"
          DUCKDB="/Applications/Traceforce.app/Contents/MacOS/duckdb" INIT=/dev/null ;;
  MINGW*|MSYS*|CYGWIN*) DB="C:/ProgramData/Traceforce/lakehouse/db/lakehouse.duckdb"
          DUCKDB="C:/Program Files/Traceforce/duckdb.exe" INIT=NUL ;;
  *) DB="/var/lib/traceforce/lakehouse/db/lakehouse.duckdb" DUCKDB="/opt/traceforce/bin/duckdb" INIT=/dev/null ;;
esac
DB="${TRACEFORCE_LAKEHOUSE_DB:-$DB}"
DUCKDB="${TRACEFORCE_DUCKDB:-$DUCKDB}"
DOCS="https://github.com/traceforce/traceforce-lakehouse#local-lakehouse-trial"
# Scout closes the folder to everyone but root and the one account it lets in.
if [[ -d "$(dirname "$DB")" && ! -x "$(dirname "$DB")" ]]; then
  echo "you can't read this device's local lakehouse: only its one user account can, and once a second account has existed, only an administrator. See $DOCS" >&2
  exit 1
fi
for f in "$DB" "$DUCKDB"; do
  if [[ ! -f "$f" ]]; then
    echo "no local lakehouse on this device: $f is missing (local storage is off for this org, this Scout build has no local lakehouse, or Scout hasn't built it yet). See $DOCS" >&2
    exit 3
  fi
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Scout holds the database alone while it loads new files: wait for it briefly.
for i in $(seq 10); do
  if "$DUCKDB" -readonly -init "$INIT" -csv -nullvalue '' "$DB" \
      -cmd "SET TimeZone = 'UTC'; SET enable_external_access = false" -c "$SQL" >"$TMP/out" 2>"$TMP/err"; then
    break
  fi
  if ! grep -q "Could not set lock" "$TMP/err"; then cat "$TMP/err" >&2; exit 1; fi
  if (( i == 10 )); then echo "Scout is updating the local lakehouse database; try again in a minute" >&2; exit 1; fi
  sleep 1
done

# Count and cut by CSV record, not line: a line ends a record only when its quotes so far are balanced.
awk -v max="$MAX_ROWS" -v rows="$TMP/rows" 'max == 0 || rec <= max { print } { q += gsub(/"/, "&"); if (q % 2 == 0) rec++ }
  END { print rec - 1 > rows }' "$TMP/out"
TOTAL="$(cat "$TMP/rows")"
if (( TOTAL <= 0 )); then
  echo "-- 0 rows" >&2
elif [[ "$MAX_ROWS" != "0" ]] && (( TOTAL > MAX_ROWS )); then
  echo "-- showing $MAX_ROWS of $TOTAL rows; set TRACEFORCE_LAKEHOUSE_MAX_ROWS=0 for all" >&2
fi
