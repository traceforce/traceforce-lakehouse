#!/usr/bin/env bash
# duckdb_query.sh on a fake Scout lakehouse folder, offline (bash, gzip and the duckdb CLI): each
# query loads only new files; it stays read-only, with no other files or network; it answers while
# another session reads or loads the database.
#
#   tests/skill/test_duckdb_query.sh
set -u
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/skills/traceforce-lakehouse/scripts/duckdb_query.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
export TRACEFORCE_LAKEHOUSE_DIR="$W/lakehouse" TRACEFORCE_LAKEHOUSE_CACHE="$W/cache" DUCKDB_AGENT_MODE=0
fails=0

# check description expected-exit expected-stdout-substring expected-stderr-substring -- query args
check() {
  local what="$1" code="$2" out_has="$3" err_has="$4" rc
  shift 5
  "$SCRIPT" "$@" >"$W/out" 2>"$W/err"; rc=$?
  if [[ $rc == "$code" && "$(cat "$W/out")" == *"$out_has"* && "$(cat "$W/err")" == *"$err_has"* ]]; then
    echo "ok    $what"
  else
    echo "FAIL  $what -> exit $rc: $(head -c 300 "$W/out") $(head -c 300 "$W/err")"
    fails=$((fails + 1))
  fi
}
# telemetry N: one Scout telemetry file holding one log record
telemetry() {
  local day d
  day="$(date -u +%Y%m%d)"
  d="$TRACEFORCE_LAKEHOUSE_DIR/telemetry/agent=AGENT_IDENTITY_CLAUDE_CODE/dt=$day/SERIAL/dev@example.com/s$1"
  mkdir -p "$d"
  printf '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"timeUnixNano":"1765000000000000000","attributes":[{"key":"event.name","value":{"stringValue":"e%s"}}]}]}]}]}\n' "$1" |
    gzip > "$d/${day}_120000.000_00000000-0000-4000-8000-00000000000$1_logs.json.gz"
}
COUNT="SELECT count(*) AS n FROM agent_events"

mkdir -p "$W/no-duckdb" && printf '#!/bin/sh\nexit 1\n' > "$W/no-duckdb/duckdb" && chmod +x "$W/no-duckdb/duckdb"
check "no Scout folder: exit 3" 3 "" "no local lakehouse folder" -- "$COUNT"
PATH="$W/no-duckdb:$PATH" check "no Scout folder and no duckdb: exit 3, not 4" 3 "" "no local lakehouse folder" -- "$COUNT"
telemetry 1
PATH="$W/no-duckdb:$PATH" check "no duckdb: exit 4" 4 "" "needs the duckdb CLI" -- "$COUNT"
check "first query loads the file" 0 $'n\n1' "loaded 1 new telemetry files" -- "$COUNT"
telemetry 2
check "a follow-up loads only the new file" 0 $'n\n2' "loaded 1 new telemetry files" -- "$COUNT"
check "nothing new: loads nothing" 0 $'n\n2' "" -- "$COUNT"
[[ "$(cat "$W/err")" == "" ]] || { echo "FAIL  nothing new printed: $(cat "$W/err")"; fails=$((fails + 1)); }

check "a write is refused" 2 "" "refusing to run" -- "DELETE FROM agent_events_base"
check "a write after a read fails" 1 "" "read-only mode" -- "SELECT 1; DELETE FROM agent_events_base"
check "the write changed nothing" 0 $'n\n2' "" -- "$COUNT"
echo secret > "$W/secret.txt"
check "another file can't be read" 1 "" "disabled by configuration" -- "SELECT * FROM read_text('$W/secret.txt')"
check "the network can't be reached" 1 "" "disabled by configuration" -- "SELECT * FROM read_csv('https://example.com/x.csv')"
check "file access can't be turned back on" 1 "" "Cannot enable external access" -- "SELECT 1; SET enable_external_access = true"
check "the session is UTC" 0 "UTC" "" -- "SELECT current_setting('TimeZone') AS tz"
check "-f reads the SQL from a file" 0 $'n\n2' "" -- -f <(echo "$COUNT")
check "a NULL is an empty cell" 0 $'a,b\n,x' "" -- "SELECT NULL AS a, 'x' AS b"
check "an empty result says so" 0 "n" "-- 0 rows" -- "SELECT 1 AS n WHERE false"
TRACEFORCE_LAKEHOUSE_MAX_ROWS=2 check "the row cap" 0 $'i\n0\n1' "showing 2 of 5" -- "SELECT range AS i FROM range(5)"
[[ "$(cat "$W/out")" == $'i\n0\n1' ]] || { echo "FAIL  the row cap printed: $(cat "$W/out")"; fails=$((fails + 1)); }
TRACEFORCE_LAKEHOUSE_MAX_ROWS=1 check "the cap counts rows, not lines" 0 $'p\n"a\nb"' "showing 1 of 2" -- "SELECT p FROM (VALUES ('a' || chr(10) || 'b'), ('c')) t(p)"
[[ "$(cat "$W/out")" != *c* ]] || { echo "FAIL  a capped row leaked: $(cat "$W/out")"; fails=$((fails + 1)); }

DB="$(ls "$W"/cache/lakehouse-*.duckdb)"
telemetry 3
sleep 3 | duckdb -readonly "$DB" & # another session reading for 3 s: the update can't run
sleep 0.5
check "answers while another session reads" 0 $'n\n2' "not updated, querying what is loaded" -- "$COUNT"
wait
sleep 3 | duckdb "$DB" & # another session loading for 3 s: the query waits for it, then reads
sleep 0.5
check "waits while another session loads" 0 $'n\n2' "not updated, querying what is loaded" -- "$COUNT"
wait
check "the next query loads what was skipped" 0 $'n\n3' "loaded 1 new telemetry files" -- "$COUNT"
telemetry 4
"$SCRIPT" "$COUNT" >"$W/p1" 2>/dev/null & P1=$!
"$SCRIPT" "$COUNT" >"$W/p2" 2>/dev/null & P2=$!
if wait "$P1" && wait "$P2" && [[ "$(cat "$W/p1" "$W/p2")" == *$'n\n'* ]]; then echo "ok    two queries at once"
else echo "FAIL  two queries at once: $(cat "$W/p1" "$W/p2")"; fails=$((fails + 1)); fi

echo
if (( fails )); then echo "$fails FAILED"; exit 1; fi
echo "all passed"
