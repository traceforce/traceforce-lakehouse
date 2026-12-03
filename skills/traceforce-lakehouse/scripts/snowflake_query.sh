#!/usr/bin/env bash
# Run one read-only SQL statement against the TraceForce lakehouse through Snowflake and print
# the result as CSV. Needs python3 with snowflake-connector-python installed.
#
#   snowflake_query.sh "SELECT count(*) FROM \"agent_events\""
#   snowflake_query.sh -f query.sql
#
# Authentication, by what the environment has:
#   - all five of SNOWFLAKE_ORGANIZATION_NAME, SNOWFLAKE_ACCOUNT_NAME, SNOWFLAKE_USER,
#     SNOWFLAKE_AUTHENTICATOR (= "SNOWFLAKE_JWT") and SNOWFLAKE_PRIVATE_KEY set: key-pair auth;
#   - none of them set: the connection the connector resolves on its own
#     ($SNOWFLAKE_DEFAULT_CONNECTION_NAME, else connections.toml's configured default; SSO,
#     password or encrypted-key auth all work).
# A partial set is an error, because the default connection could be another account. The
# Terraform provider reads the same names, so SNOWFLAKE_PRIVATE_KEY must hold the deploy user's
# key whenever terraform apply runs; keep the query user's credentials in a separate shell or in
# connections.toml (README "Grant query access").
#
# Names are fixed by the module (database traceforce_lakehouse, schema traceforce, reader role
# traceforce_lakehouse_reader, query warehouse traceforce_lakehouse_query). A deployment from before
# the query warehouse runs queries on traceforce_lakehouse instead. Optional:
#   TRACEFORCE_LAKEHOUSE_MAX_ROWS           rows to print (default 200; 0 = all)
#   TRACEFORCE_LAKEHOUSE_STATEMENT_TIMEOUT  seconds before Snowflake cancels the query (default
#                                           300; 0 = 7 days, Snowflake's maximum, not unlimited)
#
# Output: CSV on stdout, "-- 0 rows" or a truncation note on stderr; exit 1 with Snowflake's
# failure reason on stderr when the query fails. Ctrl-C or a tool timeout cancels the running query
# in Snowflake instead of leaving it running on the warehouse (exit 130).
#
# Read-only model: every query runs as traceforce_lakehouse_reader with SECONDARY ROLES NONE, so
# a connecting user's broader roles do not leak through. The query is submitted with an exact
# statement count of 1, so Snowflake's own parser rejects a smuggled extra statement. The forms that could re-enable a broader role inside one parsed
# statement are refused below: the ->> operator, a non-read first keyword (Scripting blocks,
# EXECUTE IMMEDIATE) and a bare PROCEDURE/CALL token (anonymous caller's-rights procedure). A
# query user that holds only the reader role is the other half of the guarantee.
set -euo pipefail

DB="traceforce_lakehouse"
SCHEMA="traceforce"
WAREHOUSE="traceforce_lakehouse_query"
OLD_WAREHOUSE="traceforce_lakehouse"
READER_ROLE="traceforce_lakehouse_reader"
MAX_ROWS="${TRACEFORCE_LAKEHOUSE_MAX_ROWS:-200}"
if ! [[ "$MAX_ROWS" =~ ^[0-9]+$ ]]; then
  echo "invalid TRACEFORCE_LAKEHOUSE_MAX_ROWS: $MAX_ROWS -- must be a non-negative integer" >&2
  exit 2
fi
STATEMENT_TIMEOUT="${TRACEFORCE_LAKEHOUSE_STATEMENT_TIMEOUT:-300}"
if ! [[ "$STATEMENT_TIMEOUT" =~ ^[0-9]+$ ]]; then
  echo "invalid TRACEFORCE_LAKEHOUSE_STATEMENT_TIMEOUT: $STATEMENT_TIMEOUT -- must be a non-negative integer" >&2
  exit 2
fi
# 604800 (7 days) is Snowflake's hard maximum for STATEMENT_TIMEOUT_IN_SECONDS. 10# forces base
# 10: bash would otherwise read a leading-zero value as octal, and "08"/"09" make (( )) fail,
# which the if treats as false -- silently skipping this check. The length cap keeps the
# arithmetic inside 64 bits, so an absurdly long digit string cannot wrap past the comparison.
if (( ${#STATEMENT_TIMEOUT} > 18 || 10#$STATEMENT_TIMEOUT > 604800 )); then
  echo "invalid TRACEFORCE_LAKEHOUSE_STATEMENT_TIMEOUT: $STATEMENT_TIMEOUT -- must be <= 604800 (Snowflake's own max, 7 days)" >&2
  exit 2
fi

if [[ "${1:-}" == "-f" ]]; then
  if [[ -z "${2:-}" ]]; then
    echo "usage: $0 \"SQL\" | -f file.sql" >&2
    exit 2
  fi
  SQL="$(cat "$2")"
else
  SQL="${1:-}"
fi
if [[ -z "$SQL" ]]; then
  echo "usage: $0 \"SQL\" | -f file.sql" >&2
  exit 2
fi

# The python steps read $SQL from a file; a large query passed as argv hits the OS argument-size
# limit.
SQL_FILE="$(mktemp)"
trap 'rm -f "$SQL_FILE"' EXIT
printf '%s' "$SQL" > "$SQL_FILE"

# ->> chains full statements (USE ROLE, DML) into one parsed statement. A plain substring check,
# so it cannot hide inside a quote or comment.
if [[ "$SQL" == *"->>"* ]]; then
  echo "refusing to run: the Snowflake pipe operator (->>) can chain a read into privileged statements as one Snowflake-parsed statement -- not allowed here (to search stored text for those characters, split the literal: LIKE '%-' || '>>%')" >&2
  exit 2
fi

command -v python3 >/dev/null 2>&1 || { echo "python3 is required (see the header)" >&2; exit 2; }

# Scan the bare tokens (outside string literals, quoted identifiers and comments): the first
# keyword must be a read, and no PROCEDURE or CALL token may appear anywhere. Control/Unicode
# line separators and non-UTF-8 input are refused so this scanner never has to agree with
# Snowflake's lexer about where a comment ends (a bare CR never reaches either side: both file
# reads are text-mode, which turns it into a newline). A column or JSON key named call/procedure
# has to be double-quoted.
SCAN="$(python3 -c '
import re, sys
try:
    sql = open(sys.argv[1], encoding="utf-8").read().lstrip("\ufeff")
except UnicodeDecodeError:
    print("|utf8")
    sys.exit(0)
if re.search("[\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029]", sql):
    print("|linesep")
    sys.exit(0)
i, n = 0, len(sql)
words = []
while i < n:
    c = sql[i]
    if c.isspace():
        i += 1
    elif sql.startswith("--", i) or sql.startswith("//", i):
        j = sql.find("\n", i)
        i = n if j == -1 else j + 1
    elif sql.startswith("/*", i):
        j = sql.find("*/", i + 2)
        i = n if j == -1 else j + 2
    elif sql.startswith("$$", i):
        j = sql.find("$$", i + 2)
        i = n if j == -1 else j + 2
    elif c == "\x27" or c == "\"":
        j = i + 1
        while j < n:
            if c == "\x27" and sql[j] == "\\":
                j += 2
            elif sql[j] == c:
                if j + 1 < n and sql[j + 1] == c:
                    j += 2
                else:
                    break
            else:
                j += 1
        i = j + 1
    elif c.isalnum() or c in "_$":
        j = i
        while j < n and (sql[j].isalnum() or sql[j] in "_$"):
            j += 1
        words.append(sql[i:j].upper())
        i = j
    else:
        i += 1
print((words[0] if words else "") + "|" + ("procedure" if "PROCEDURE" in words or "CALL" in words else ""))
' "$SQL_FILE")"
FIRST="${SCAN%%|*}"
ESCAPE="${SCAN#*|}"
case "$ESCAPE" in
  utf8) echo "refusing to run: the query text is not valid UTF-8" >&2; exit 2 ;;
  linesep) echo "refusing to run: the query contains a control or Unicode line-separator character (U+000B, U+000C, U+001C-U+001E, U+0085, U+2028 or U+2029); use plain newlines" >&2; exit 2 ;;
esac
case "$FIRST" in
  SELECT|WITH|SHOW|DESCRIBE|DESC|EXPLAIN) ;;
  *) echo "refusing to run a non-read statement (first keyword: ${FIRST:-none found})" >&2; exit 2 ;;
esac
if [[ "$ESCAPE" == "procedure" ]]; then
  echo "refusing to run: the statement contains a bare CALL or PROCEDURE token; an anonymous WITH ... AS PROCEDURE ... CALL block runs with the caller's full rights as one Snowflake-parsed statement, so neither keyword is allowed here (double-quote a column or JSON key named call/procedure)" >&2
  exit 2
fi

# Key-pair auth needs all five; none means connections.toml. A partial set is refused (see header).
MISSING=()
for v in SNOWFLAKE_ORGANIZATION_NAME SNOWFLAKE_ACCOUNT_NAME SNOWFLAKE_USER SNOWFLAKE_AUTHENTICATOR SNOWFLAKE_PRIVATE_KEY; do
  [[ -z "${!v:-}" ]] && MISSING+=("$v")
done
if [[ ${#MISSING[@]} -eq 0 ]]; then
  HAVE_ENV_CREDS=1
  # The connector forces key-pair auth whenever a private key is given, so any other value here
  # would be silently ignored; refuse it instead.
  if [[ "$(printf '%s' "$SNOWFLAKE_AUTHENTICATOR" | tr '[:lower:]' '[:upper:]')" != "SNOWFLAKE_JWT" ]]; then
    echo "SNOWFLAKE_AUTHENTICATOR must be SNOWFLAKE_JWT for key-pair auth (got: $SNOWFLAKE_AUTHENTICATOR); unset all five SNOWFLAKE_* variables to use connections.toml instead" >&2
    exit 2
  fi
elif [[ ${#MISSING[@]} -eq 5 ]]; then
  HAVE_ENV_CREDS=0
else
  echo "partial key-pair env var set -- missing: ${MISSING[*]}" >&2
  echo "set all five (listed in this script's header) or none to use connections.toml instead" >&2
  exit 2
fi

# TIMEZONE is pinned to UTC because the account default is America/Los_Angeles and
# CURRENT_TIMESTAMP()/CURRENT_DATE() resolve in the session zone; the ts columns are UTC.
# STATEMENT_TIMEOUT_IN_SECONDS is the runaway-cost guard: the warehouses' resource monitor is
# notify-only so it never suspends the ingest/export Tasks. The warehouse is chosen before this
# (below), as the reader role alone.
PREAMBLE="USE ROLE \"$READER_ROLE\"; USE SECONDARY ROLES NONE; USE DATABASE \"$DB\"; USE SCHEMA \"$SCHEMA\"; ALTER SESSION SET TIMEZONE = 'UTC'; ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = $STATEMENT_TIMEOUT"

# Capture the import's own error: a missing package gets the install command, a broken one
# (e.g. a cryptography/pyOpenSSL mismatch) gets its real last line.
if ! IMPORT_ERR="$(python3 -c 'import snowflake.connector' 2>&1 >/dev/null)"; then
  case "$IMPORT_ERR" in
    *"No module named"*) echo "snowflake-connector-python is not installed: pip install snowflake-connector-python" >&2 ;;
    *) echo "snowflake-connector-python failed to import: $(printf '%s\n' "$IMPORT_ERR" | tail -1)" >&2 ;;
  esac
  exit 2
fi

# In the background so Ctrl-C or a tool timeout's TERM reaches Python, which cancels the running
# query (the trap after the heredoc).
python3 - "$PREAMBLE" "$SQL_FILE" "$MAX_ROWS" "$HAVE_ENV_CREDS" "$READER_ROLE" "$WAREHOUSE" "$OLD_WAREHOUSE" <<'PY' &
import csv
import os
import signal
import sys
import threading
import time
import warnings

# The connector's FutureWarnings (deprecated defaults) say nothing about the query, and an agent
# reads stderr.
warnings.filterwarnings("ignore", category=FutureWarning, module=r"snowflake\.")


# Ctrl-C and TERM raise KeyboardInterrupt, except at two points where unwinding would skip the
# cancel, so the signal is only noted (repeats are ignored: a TERM to the process group arrives
# directly and again through the bash wrapper):
#   - while the query is being submitted: Snowflake may have accepted it before its id is back; it
#     is cancelled once the id arrives, with a 10 s grace period in case it never does;
#   - while recovering from a failed status check, which is bounded by the cancel's own deadline.
submitting, recovering, pending = False, False, False


def give_up_waiting_for_id():
    time.sleep(10)
    if submitting:
        print("interrupted; Snowflake returned no query id within 10 s; the query may still run until"
              " the statement timeout", file=sys.stderr)
        sys.stderr.flush()
        os._exit(130)


def interrupted(*_):
    global pending
    if submitting or recovering:
        if submitting and not pending:
            threading.Thread(target=give_up_waiting_for_id, daemon=True).start()
        pending = True
        return
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)


def within(seconds, fn):
    """Run fn with a deadline: the connector retries network calls without limit by default. True
    when fn returned in time without raising."""
    done = []
    def run():
        try:
            fn()
            done.append(True)
        except Exception:  # noqa: BLE001 -- best effort; the caller reports
            pass
    t = threading.Thread(target=run, daemon=True)
    t.start()
    t.join(seconds)
    return bool(done)

import snowflake.connector
from snowflake.connector.config_manager import CONFIG_MANAGER
from cryptography.hazmat.primitives import serialization

preamble, sql_file, max_rows = sys.argv[1], sys.argv[2], int(sys.argv[3])
have_env_creds = sys.argv[4] == "1"
reader_role, warehouse, old_warehouse = sys.argv[5], sys.argv[6], sys.argv[7]
with open(sql_file, encoding="utf-8") as f:
    sql = f.read().lstrip("\ufeff")
# max_rows was validated as a non-negative integer in bash.
# The preamble is fixed text, so splitting on ";" counts its statements.
preamble_statements = sum(1 for s in preamble.split(";") if s.strip())


def load_der_key() -> bytes:
    # The connector wants DER PKCS8 bytes; the env var (shared with the Terraform provider) holds PEM text.
    pem = os.environ["SNOWFLAKE_PRIVATE_KEY"].encode()
    try:
        key = serialization.load_pem_private_key(pem, password=None)
    except TypeError:
        # cryptography raises TypeError for an encrypted key when no password is given.
        print(
            "SNOWFLAKE_PRIVATE_KEY is an encrypted key; this script takes an unencrypted PEM in the environment."
            " For an encrypted key use a connections.toml connection (private_key_file + private_key_file_pwd).",
            file=sys.stderr,
        )
        sys.exit(2)
    except ValueError as e:
        print(f"invalid SNOWFLAKE_PRIVATE_KEY: {e}", file=sys.stderr)
        sys.exit(2)
    return key.private_bytes(
        encoding=serialization.Encoding.DER,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )


# The role is named at connect time, quoted (the connector uppercases unquoted names), so a user
# without the reader role is refused at sign-in. The warehouse is chosen below, as the reader alone.
session = {"role": f'"{reader_role}"'}
con, qid, finished = None, None, False


def cancel():
    """Cancel the submitted query, within 10 s, and say what Snowflake answered: "cancelled" (it
    confirmed: "query [<id>] terminated."), "ended" (it says the query is not running: it had
    finished or failed), or None (no answer, an error, or an answer it can't be sure of: the
    query may still be running)."""
    outcome = []

    def run():
        # Snowflake answers in the result (seen live: a query that had already failed still returns
        # a row, not an error); some versions may raise instead. Either way the text says which.
        try:
            row = con.cursor().execute(f"SELECT SYSTEM$CANCEL_QUERY('{qid}')").fetchone()
            answer = str(row[0] if row else "").lower()
        except snowflake.connector.errors.Error as e:
            answer = str(e).lower()
        if "not currently executing" in answer:
            outcome.append("ended")
        elif "terminated" in answer:
            outcome.append("cancelled")

    within(10, run)
    return outcome[0] if outcome else None


try:
    if have_env_creds:
        con = snowflake.connector.connect(
            account=f"{os.environ['SNOWFLAKE_ORGANIZATION_NAME']}-{os.environ['SNOWFLAKE_ACCOUNT_NAME']}",
            user=os.environ["SNOWFLAKE_USER"],
            private_key=load_der_key(),
            authenticator=os.environ["SNOWFLAKE_AUTHENTICATOR"],
            **session,
        )
    else:
        # The connection the connector would pick on its own ($SNOWFLAKE_DEFAULT_CONNECTION_NAME, else the
        # configured default), named explicitly: with other arguments, connect() no longer looks it up.
        con = snowflake.connector.connect(connection_name=CONFIG_MANAGER["default_connection_name"], **session)
    cur = con.cursor()
    # A multi-statement request needs a warehouse in the session before it starts, so it is chosen here,
    # with secondary roles off: the reader role alone must be able to use it (a warehouse picked through
    # another role would fail once the preamble turns them off). A deployment from before the query
    # warehouse has only the one its readers used.
    cur.execute("USE SECONDARY ROLES NONE")
    try:
        cur.execute(f'USE WAREHOUSE "{warehouse}"')
    except snowflake.connector.errors.ProgrammingError:
        try:
            cur.execute(f'USE WAREHOUSE "{old_warehouse}"')
        except snowflake.connector.errors.ProgrammingError as e:
            print(
                f'no lakehouse warehouse for the reader role: "{warehouse}" and "{old_warehouse}" each'
                f" does not exist or is not authorized -- re-apply the lakehouse module, or ask a Snowflake"
                f' admin to grant the role USAGE on "{warehouse}" ({e})',
                file=sys.stderr,
            )
            sys.exit(1)
    cur.execute(preamble, num_statements=preamble_statements)
    # Asynchronously, so the query id is known while it runs and an interrupt can cancel it.
    # num_statements=1: Snowflake rejects the request if $SQL holds more than one statement.
    submitting = True
    try:
        cur.execute_async(sql, num_statements=1)
        qid = cur.sfqid
    finally:
        submitting = False
    if pending:
        raise KeyboardInterrupt
    delay = 0.1
    while con.is_still_running(con.get_query_status_throw_if_error(qid)):
        time.sleep(delay)
        delay = min(delay * 2, 1.0)
    finished = True
    # The query's own result, in its own order. (get_results_from_sfqid re-reads it with RESULT_SCAN
    # on older connectors, without ORDER BY, so a capped result could show the wrong rows.)
    cur.query_result(qid)

    # fetchmany bounds the download (one extra row detects truncation); rowcount gives the true total.
    # The columns are read after the first fetch, when every connector version has filled them in.
    if max_rows == 0:
        rows = cur.fetchall()
        total = len(rows)
    else:
        rows = cur.fetchmany(max_rows + 1)
        total = cur.rowcount
    columns = [c[0] for c in cur.description]
except KeyboardInterrupt:
    signal.signal(signal.SIGINT, signal.SIG_IGN)  # finish the cancel even if signalled again
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if qid is None:
        print("interrupted before Snowflake returned a query id; if it was submitted, it may still run"
              " until the statement timeout", file=sys.stderr)
    else:
        outcome = cancel()
        if outcome == "cancelled":
            print(f"interrupted; query {qid} cancelled", file=sys.stderr)
        elif outcome == "ended":
            print(f"interrupted; query {qid} had already ended", file=sys.stderr)
        else:
            print(f"interrupted; query {qid} could not be cancelled; it may still be running", file=sys.stderr)
            sys.stderr.flush()
            os._exit(130)  # skip closing the connection: Snowflake may be unreachable
    sys.exit(130)
except (snowflake.connector.errors.Error, ValueError, TypeError) as e:
    # errno 8 is the statement-count mismatch: Snowflake rejected the request.
    # The base Error class covers connect()-time failures as well as query errors.
    if getattr(e, "errno", None) == 8:
        print(
            "refusing to run more than one statement -- run one query at a time",
            file=sys.stderr,
        )
        sys.exit(2)
    print(e, file=sys.stderr)
    # Don't leave the query running after a failed status check: the error alone doesn't say it
    # ended (a network or session failure, or a response the connector couldn't read, which it also
    # raises as ProgrammingError). Ask Snowflake to cancel it; its answer says whether it was still
    # running. A query that failed on its own has ended, and gets no extra line.
    if qid is not None and not finished:
        recovering = True
        outcome = cancel()
        if outcome == "cancelled":
            print(f"-- query {qid} cancelled", file=sys.stderr)
        elif outcome is None:
            print(f"-- query {qid} could not be cancelled; it may still be running", file=sys.stderr)
    sys.exit(130 if pending else 1)
finally:
    # Closed explicitly (otherwise the connector warns about it on stderr at exit), within a deadline.
    if con is not None:
        within(5, con.close)

if not rows:
    print("-- 0 rows", file=sys.stderr)
    sys.exit(0)

# rowcount is None for result types that carry no total; then only "more exist" is known.
exact_total = total is not None
if total is None:
    total = len(rows)
out_rows = rows if max_rows == 0 else rows[:max_rows]
# Slicing rows (not CSV lines) keeps the cutoff on a row boundary even with multi-line fields.
try:
    w = csv.writer(sys.stdout, lineterminator="\n")
    w.writerow(columns)
    w.writerows(out_rows)
    sys.stdout.flush()
except BrokenPipeError:
    # The reader (e.g. head) closed stdout: stop quietly instead of printing a traceback.
    os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
    sys.exit(0)
if max_rows != 0 and total > max_rows:
    shown = f"-- showing {max_rows} of {total} rows" if exact_total else f"-- showing {max_rows} rows; more exist"
    print(f"{shown}; set TRACEFORCE_LAKEHOUSE_MAX_ROWS=0 for all", file=sys.stderr)
PY
PY_PID=$!
# A background job doesn't get Ctrl-C (bash ignores SIGINT for it), so both signals are passed on
# as TERM. A trap makes wait return early (128+signal); wait again for Python's own exit status,
# which bash keeps even after the process is gone.
SIGNALLED=0
trap 'SIGNALLED=1; kill -TERM "$PY_PID" 2>/dev/null || true' INT TERM
set +e
wait "$PY_PID"; RC=$?
while (( SIGNALLED )); do SIGNALLED=0; wait "$PY_PID"; RC=$?; done
exit "$RC"
