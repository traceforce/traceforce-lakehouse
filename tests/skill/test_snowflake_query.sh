#!/usr/bin/env bash
# snowflake_query.sh's query lifecycle, without Snowflake: a stand-in connector (snowflake_stub/)
# records the calls. An interrupt (Ctrl-C or a tool timeout's TERM) must cancel the running query by
# its id and exit 130, also when it arrives while the query is being submitted, and within a
# deadline when Snowflake doesn't answer the cancel; a failed status check cancels too; a normal
# query prints CSV from the query's own result; a failing one exits 1; the connection is closed.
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
log_has() { grep -qF -- "$1" "$STUB_LOG"; }

# Runs the script, waits until the stand-in logs MARKER (so the signal lands at a known point,
# however slow the machine), then sends SIGNAL, as a terminal's Ctrl-C or a tool's timeout would.
# From Python, because a background job of this shell would start with SIGINT ignored. The script
# runs in its own process group, so a timeout kills the Python worker too, not just the wrapper.
run_signalled() { # signal marker sql
  python3 -c '
import os, signal, subprocess, sys, time
sig, marker, log = sys.argv[1], sys.argv[2], sys.argv[3]
p = subprocess.Popen(sys.argv[4:], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                     start_new_session=True)
deadline = time.monotonic() + 15
while marker not in open(log).read().split("\n"):
    if time.monotonic() > deadline or p.poll() is not None:
        os.killpg(p.pid, signal.SIGKILL); p.wait()
        print(f"marker {marker} never appeared", file=sys.stderr); sys.exit(98)
    time.sleep(0.05)
for i, s in enumerate(sig.split(",")):  # e.g. SIGTERM,SIGTERM: a group TERM arrives directly and via bash
    if i:
        time.sleep(0.3)  # apart, or the OS merges the two into one pending signal
    p.send_signal(getattr(signal, s))
try:
    out, err = p.communicate(timeout=20)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL); p.wait()
    print("still running 20 s after the signal", file=sys.stderr); sys.exit(99)
sys.stderr.write(err); sys.exit(p.returncode)
' "$1" "$2" "$STUB_LOG" "$SCRIPT" "$3"
}

cancelled_ok() { # name mode signal marker
  local err code
  : > "$STUB_LOG"
  err="$(STUB_MODE="$2" run_signalled "$3" "$4" "SELECT 1 AS a" 2>&1)"; code=$?
  if [[ $code -eq 130 && "$err" == *"interrupted; query 01stub-query-id cancelled"* ]] \
     && log_has "SELECT SYSTEM\$CANCEL_QUERY('01stub-query-id')" && log_has "CLOSE"; then
    pass "$1"
  else
    fail "$1 -> exit $code: $err / $(tr '\n' '|' < "$STUB_LOG")"
  fi
}

cancelled_ok "SIGINT while running cancels the query and exits 130" slow SIGINT POLL
cancelled_ok "SIGTERM while running cancels the query and exits 130" slow SIGTERM POLL
cancelled_ok "SIGTERM during submission cancels once the id is back" slowsubmit SIGTERM SUBMITTING
cancelled_ok "a repeated SIGTERM during submission still cancels" slowsubmit SIGTERM,SIGTERM SUBMITTING

: > "$STUB_LOG"
start=$SECONDS
err="$(STUB_MODE=hangsubmit run_signalled SIGTERM SUBMITTING "SELECT 1 AS a" 2>&1)"; code=$?
if [[ $code -eq 130 && "$err" == *"returned no query id within 10 s"* ]] && (( SECONDS - start < 15 )); then
  pass "a submission that never returns an id gives up after its grace period, exit 130"
else
  fail "hangsubmit -> exit $code after $((SECONDS - start)) s: $err"
fi

: > "$STUB_LOG"
start=$SECONDS
err="$(STUB_MODE=hangcancel run_signalled SIGTERM POLL "SELECT 1 AS a" 2>&1)"; code=$?
if [[ $code -eq 130 && "$err" == *"could not be cancelled; it may still be running"* ]] && (( SECONDS - start < 15 )); then
  pass "a cancel Snowflake doesn't answer gives up within its deadline, exit 130"
else
  fail "hangcancel -> exit $code after $((SECONDS - start)) s: $err"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=oddcancel run_signalled SIGTERM POLL "SELECT 1 AS a" 2>&1)"; code=$?
if [[ $code -eq 130 && "$err" == *"could not be cancelled; it may still be running"* ]]; then
  pass "a cancel answer Snowflake didn't confirm is reported as may still be running"
else
  fail "oddcancel -> exit $code: $err"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=pollerror "$SCRIPT" "SELECT 1 AS a" 2>&1 >/dev/null)"; code=$?
if [[ $code -eq 1 && "$err" == *"failed to get a response"* && "$err" == *"-- query 01stub-query-id cancelled"* ]] \
   && log_has "SELECT SYSTEM\$CANCEL_QUERY('01stub-query-id')"; then
  pass "a failed status check keeps its error and cancels the query"
else
  fail "pollerror -> exit $code: $err"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=pollbad "$SCRIPT" "SELECT 1 AS a" 2>&1 >/dev/null)"; code=$?
if [[ $code -eq 1 && "$err" == *"no query status"* && "$err" == *"-- query 01stub-query-id cancelled"* ]]; then
  pass "a ProgrammingError while the query still runs keeps its error and cancels the query"
else
  fail "pollbad -> exit $code: $err"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=pollslow run_signalled SIGTERM "EXECUTE SELECT SYSTEM\$CANCEL_QUERY('01stub-query-id')" "SELECT 1 AS a" 2>&1)"; code=$?
if [[ $code -eq 130 && "$err" == *"failed to get a response"* && "$err" == *"-- query 01stub-query-id cancelled"* ]] && log_has "CLOSE"; then
  pass "a signal during that recovery doesn't skip the cancel; exit 130"
else
  fail "pollslow -> exit $code: $err / $(tr '\n' '|' < "$STUB_LOG")"
fi

: > "$STUB_LOG"
out="$(STUB_MODE=ok "$SCRIPT" "SELECT a, b FROM t" 2>/dev/null)"; code=$?
if [[ $code -eq 0 && "$out" == $'A,B\n1,x\n2,y' ]] && log_has "ASYNC n=1 SELECT a, b FROM t" \
   && log_has "USE SECONDARY ROLES NONE" && log_has "CLOSE" && ! log_has "CANCEL"; then
  pass "a query runs alone (statement count 1) after the preamble, prints its own result as CSV, closes"
else
  fail "ok -> exit $code: $out / $(tr '\n' '|' < "$STUB_LOG")"
fi

: > "$STUB_LOG"
err="$(STUB_MODE=fail "$SCRIPT" "SELECT nope FROM t" 2>&1 >/dev/null)"; code=$?
if [[ $code -eq 1 && "$err" == "000904: invalid identifier 'NOPE'" ]] && log_has "CLOSE"; then
  pass "a failing query exits 1 with only Snowflake's message (the cancel finds it ended), closes"
else
  fail "fail -> exit $code: $err"
fi

[[ $fails -eq 0 ]] && echo "all passed" || { echo "$fails failed"; exit 1; }
