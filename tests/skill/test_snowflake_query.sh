#!/usr/bin/env bash
# snowflake_query.sh's query lifecycle, without Snowflake: a stand-in connector (snowflake_stub/)
# records the calls. An interrupt (Ctrl-C or a tool timeout's TERM) must cancel the running query by
# its id and exit 130; a normal query prints CSV; a failing one exits 1; the connection is always
# closed.
#
#   tests/skill/test_snowflake_query.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../../skills/traceforce-lakehouse/scripts/snowflake_query.sh"
export PYTHONPATH="$HERE/snowflake_stub" PYTHONDONTWRITEBYTECODE=1
unset SNOWFLAKE_ORGANIZATION_NAME SNOWFLAKE_ACCOUNT_NAME SNOWFLAKE_USER SNOWFLAKE_AUTHENTICATOR SNOWFLAKE_PRIVATE_KEY
STUB_LOG="$(mktemp)"; export STUB_LOG
trap 'rm -f "$STUB_LOG"' EXIT
fails=0
pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# Runs the script and sends it a signal after a second, as a terminal's Ctrl-C or a tool's timeout
# would. From Python, because a background job of this shell would start with SIGINT ignored.
run_signalled() { # signal sql
  python3 -c '
import signal, subprocess, sys, time
p = subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
time.sleep(1)
p.send_signal(getattr(signal, sys.argv[1]))
try:
    out, err = p.communicate(timeout=10)
except subprocess.TimeoutExpired:
    p.kill(); print("still running 10 s after the signal", file=sys.stderr); sys.exit(99)
sys.stderr.write(err); sys.exit(p.returncode)
' "$1" "$SCRIPT" "$2"
}

for sig in SIGINT SIGTERM; do
  : > "$STUB_LOG"
  err="$(STUB_MODE=slow run_signalled "$sig" "SELECT 1 AS a" 2>&1)"; code=$?
  if [[ $code -eq 130 && "$err" == *"interrupted; query 01stub-query-id cancelled"* ]] \
     && grep -q "SYSTEM\$CANCEL_QUERY('01stub-query-id')" "$STUB_LOG" && grep -q '^CLOSE$' "$STUB_LOG"; then
    pass "$sig cancels the running query and exits 130"
  else
    fail "$sig -> exit $code: $err / $(tr '\n' '|' < "$STUB_LOG")"
  fi
done

: > "$STUB_LOG"
out="$(STUB_MODE=ok "$SCRIPT" "SELECT a, b FROM t" 2>/dev/null)"; code=$?
if [[ $code -eq 0 && "$out" == $'A,B\n1,x\n2,y' ]] && grep -q '^ASYNC n=1 SELECT a, b FROM t$' "$STUB_LOG" \
   && grep -q 'USE SECONDARY ROLES NONE' "$STUB_LOG" && grep -q '^CLOSE$' "$STUB_LOG" && ! grep -q CANCEL "$STUB_LOG"; then
  pass "a query runs alone (statement count 1) after the preamble, prints CSV, closes the connection"
else
  fail "ok -> exit $code: $out / $(tr '\n' '|' < "$STUB_LOG")"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=fail "$SCRIPT" "SELECT nope FROM t" 2>&1 >/dev/null)"; code=$?
if [[ $code -eq 1 && "$err" == *"invalid identifier"* ]] && grep -q '^CLOSE$' "$STUB_LOG"; then
  pass "a failing query exits 1 with Snowflake's message and closes the connection"
else
  fail "fail -> exit $code: $err"
fi

[[ $fails -eq 0 ]] && echo "all passed" || { echo "$fails failed"; exit 1; }
