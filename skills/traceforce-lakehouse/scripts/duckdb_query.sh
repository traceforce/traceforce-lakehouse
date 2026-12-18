#!/usr/bin/env bash
# Run one read-only SQL statement against the local (trial) lakehouse, a DuckDB database built on
# this device from Scout's lakehouse folder, and print the result as CSV. Each run first loads what
# is new in that folder (duckdb_sync.sh). Needs the duckdb CLI, 1.3 or newer; no sign-in.
#
#   duckdb_query.sh "SELECT count(*) FROM agent_events"
#   duckdb_query.sh -f query.sql
#
# Optional: TRACEFORCE_LAKEHOUSE_MAX_ROWS rows to print (default 200; 0 = all).
# Output: CSV on stdout, a NULL as an empty cell as the other scripts print it; what the update
# loaded, "-- 0 rows" and any truncation note on stderr.
# Exit 1 with DuckDB's error when the query fails; 2 refused; 3 no Scout folder on this device;
# 4 no duckdb 1.3 or newer.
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

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# Load what is new. If another session has the database open, query what is already loaded.
RC=0
DB="$("$(dirname "${BASH_SOURCE[0]}")/duckdb_sync.sh" 2>"$TMP/sync")" || RC=$?
if [[ $RC == 3 || $RC == 4 || -z "$DB" ]]; then cat "$TMP/sync" >&2; exit $(( RC == 0 ? 1 : RC )); fi
if [[ $RC == 0 ]]; then cat "$TMP/sync" >&2
else echo "-- local lakehouse not updated, querying what is loaded: $(head -n 1 "$TMP/sync")" >&2; fi

# While another session loads, the database is locked: wait for it, up to a minute.
for i in $(seq 60); do
  if duckdb -readonly -csv -nullvalue '' "$DB" -cmd "SET TimeZone = 'UTC'; SET enable_external_access = false" \
      -c "$SQL" >"$TMP/out" 2>"$TMP/err"; then
    break
  fi
  if (( i == 60 )) || ! grep -q "Could not set lock" "$TMP/err"; then cat "$TMP/err" >&2; exit 1; fi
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
