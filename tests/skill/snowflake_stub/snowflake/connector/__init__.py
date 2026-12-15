"""Stand-in for snowflake-connector-python, for tests/skill/test_snowflake_query.sh. Behaviour is
set by STUB_MODE; every call that matters is appended to $STUB_LOG.

  ok           the query finishes at once with two rows
  slow         the query never finishes
  slowsubmit   submitting takes 2 s (Snowflake has accepted it before its id is back), then slow
  hangcancel   slow, and cancelling hangs (Snowflake unreachable)
  hangsubmit   submitting never returns (Snowflake unreachable)
  pollerror    the status check fails with a network error, without a result
  pollbad      the status check fails with a ProgrammingError while the query still runs
  pollslow     pollerror, and the cancel takes 1 s (a signal can land during the recovery)
  fail         the query fails (a SQL error); the cancel answers that it is not running
  oddcancel    slow, and the cancel's answer is unrecognized
"""
import os
import time

from . import errors  # noqa: F401

MODE = os.environ.get("STUB_MODE", "ok")
QID = "01stub-query-id"


def log(line):
    with open(os.environ["STUB_LOG"], "a") as f:
        f.write(line + "\n")


class Cursor:
    def __init__(self):
        self.sfqid, self.description, self.rowcount, self._rows = None, None, None, []

    def execute(self, sql, num_statements=None):
        log(f"EXECUTE {sql}")
        if sql.startswith("SELECT SYSTEM$CANCEL_QUERY"):
            if MODE == "hangcancel":
                time.sleep(60)
            if MODE == "pollslow":
                time.sleep(1)
            # Like Snowflake: the answer is the result, even for a query that has already ended.
            self._rows = [("Identified SQL statement is not currently executing." if MODE == "fail"
                           else "something else" if MODE == "oddcancel"
                           else f"query [{QID}] terminated.",)]
        return self

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def execute_async(self, sql, num_statements=None):
        log(f"ASYNC n={num_statements} {sql}")
        if MODE in ("slowsubmit", "hangsubmit"):
            log("SUBMITTING")
            time.sleep(2 if MODE == "slowsubmit" else 60)
        self.sfqid = QID

    def query_result(self, qid):
        # The original result, fetched by id, as the real connector does.
        self.description = [("A",), ("B",)]
        self._rows = [(1, "x"), (2, "y")]
        self.rowcount = 2
        return self

    def fetchmany(self, n):
        return self._rows[:n]

    def fetchall(self):
        return self._rows


class Connection:
    def cursor(self):
        return Cursor()

    def get_query_status_throw_if_error(self, qid):
        log("POLL")
        if MODE == "fail":
            raise errors.ProgrammingError("000904: invalid identifier 'NOPE'", errno=904)
        if MODE in ("pollerror", "pollslow"):
            raise errors.OperationalError("250003: failed to get a response from Snowflake", errno=250003)
        if MODE == "pollbad":
            raise errors.ProgrammingError("251012: no query status in the response", errno=251012)
        return "SUCCESS" if MODE == "ok" else "RUNNING"

    def is_still_running(self, status):
        return status == "RUNNING"

    def close(self):
        log("CLOSE")


def connect(**kwargs):
    log(f"CONNECT role={kwargs.get('role')}")
    return Connection()
