#!/usr/bin/env bash
# duckdb_query.sh on a stand-in for Scout's database, offline (bash and the duckdb CLI): it finds
# Scout's database and CLI on each OS, opens the database read-only with no other files or network,
# says so when there is no database or Scout holds it to load, and answers beside other readers.
#
#   tests/skill/test_duckdb_query.sh
set -u
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/skills/traceforce-lakehouse/scripts/duckdb_query.sh"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
DB="$W/lakehouse.duckdb"
TRACEFORCE_DUCKDB="$(command -v duckdb)"
export TRACEFORCE_LAKEHOUSE_DB="$DB" TRACEFORCE_DUCKDB DUCKDB_AGENT_MODE=0
duckdb "$DB" -c "CREATE TABLE agent_events_base AS SELECT range AS id FROM range(2);
                 CREATE VIEW agent_events AS SELECT * FROM agent_events_base" >/dev/null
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
COUNT="SELECT count(*) AS n FROM agent_events"

# Scout's paths on each OS: a fake uname picks the OS, and a fake CLI prints the arguments it got.
mkdir -p "$W/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$W/args" && chmod +x "$W/args"
for os in "Darwin|/Library/Application Support/Traceforce/lakehouse/db/lakehouse.duckdb|/Applications/Traceforce.app/Contents/MacOS/duckdb|/dev/null" \
          "Linux|/var/lib/traceforce/lakehouse/db/lakehouse.duckdb|/opt/traceforce/bin/duckdb|/dev/null" \
          "MINGW64_NT-10.0|C:/ProgramData/Traceforce/lakehouse/db/lakehouse.duckdb|C:/Program Files/Traceforce/duckdb.exe|NUL"; do
  IFS='|' read -r name db cli init <<<"$os"
  printf '#!/bin/sh\necho %s\n' "$name" > "$W/bin/uname" && chmod +x "$W/bin/uname"
  # Scout's database: named in the missing-database message, or (on a device with Scout) passed to the CLI
  PATH="$W/bin:$PATH" TRACEFORCE_LAKEHOUSE_DB="" TRACEFORCE_DUCKDB="$W/args" "$SCRIPT" "$COUNT" >"$W/out" 2>&1
  if grep -qxF "$db" "$W/out" || grep -qF "$db is missing" "$W/out"; then echo "ok    $name: Scout's database"
  else echo "FAIL  $name: Scout's database, got: $(head -c 300 "$W/out")"; fails=$((fails + 1)); fi
  # Scout's CLI: named in the missing-CLI message, or (on a device with Scout) it answers
  PATH="$W/bin:$PATH" TRACEFORCE_DUCKDB="" "$SCRIPT" "$COUNT" >"$W/out" 2>&1
  if grep -qF "$cli is missing" "$W/out" || { [[ -f "$cli" ]] && [[ "$(cat "$W/out")" == $'n\n2' ]]; }; then echo "ok    $name: Scout's CLI"
  else echo "FAIL  $name: Scout's CLI, got: $(head -c 300 "$W/out")"; fails=$((fails + 1)); fi
  PATH="$W/bin:$PATH" TRACEFORCE_DUCKDB="$W/args" "$SCRIPT" "$COUNT" >"$W/out" 2>&1
  if [[ "$(cat "$W/out")" == *$'-readonly\n-init\n'"$init"$'\n'*"$DB"* ]]; then echo "ok    $name: opens it read-only, with no init file"
  else echo "FAIL  $name: opens it read-only, with no init file, got: $(head -c 300 "$W/out")"; fails=$((fails + 1)); fi
done

TRACEFORCE_LAKEHOUSE_DB="$W/none" check "no database: exit 3, says why" 3 "" "no local lakehouse on this device: $W/none is missing (local storage is off" -- "$COUNT"
mkdir -m 000 "$W/closed"
TRACEFORCE_LAKEHOUSE_DB="$W/closed/db" check "a database closed to this account: exit 1, says why" 1 "" "you can't read this device's local lakehouse" -- "$COUNT"
rmdir "$W/closed"
TRACEFORCE_DUCKDB="$W/none" check "no Scout CLI: exit 3" 3 "" "no local lakehouse on this device: $W/none is missing" -- "$COUNT"
check "a query answers" 0 $'n\n2' "" -- "$COUNT"
[[ "$(cat "$W/err")" == "" ]] || { echo "FAIL  a query printed: $(cat "$W/err")"; fails=$((fails + 1)); }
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

sleep 3 | duckdb -readonly "$DB" & # another reader
sleep 0.5
check "answers beside another reader" 0 $'n\n2' "" -- "$COUNT"
wait
sleep 3 | duckdb "$DB" & # Scout loading for 3 s: the query waits for it
sleep 0.5
check "waits while Scout loads" 0 $'n\n2' "" -- "$COUNT"
wait
sleep 13 | duckdb "$DB" & # Scout loading for longer than the query waits
sleep 0.5
check "says Scout is updating the database" 1 "" "Scout is updating the local lakehouse database" -- "$COUNT"
wait
"$SCRIPT" "$COUNT" >"$W/p1" 2>/dev/null & P1=$!
"$SCRIPT" "$COUNT" >"$W/p2" 2>/dev/null & P2=$!
if wait "$P1" && wait "$P2" && [[ "$(cat "$W/p1" "$W/p2")" == $'n\n2\nn\n2' ]]; then echo "ok    two queries at once"
else echo "FAIL  two queries at once: $(cat "$W/p1" "$W/p2")"; fails=$((fails + 1)); fi

echo
if (( fails )); then echo "$fails FAILED"; exit 1; fi
echo "all passed"
