"""Stand-in for snowflake-connector-python, for tests/skill/test_snowflake_query.sh. Behaviour is
set by STUB_MODE (ok, slow, fail); every call that matters is appended to $STUB_LOG."""
import os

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
            self._rows = [("query cancelled",)]
        return self

    def execute_async(self, sql, num_statements=None):
        log(f"ASYNC n={num_statements} {sql}")
        self.sfqid = QID

    def get_results_from_sfqid(self, qid):
        # Like the real connector: the result (and description, rowcount) arrives on the first fetch.
        self._pending = True

    def _ready(self):
        if getattr(self, "_pending", False):
            self._pending = False
            self.description = [("A",), ("B",)]
            self._rows = [(1, "x"), (2, "y")]
            self.rowcount = 2

    def fetchmany(self, n):
        self._ready()
        return self._rows[:n]

    def fetchall(self):
        self._ready()
        return self._rows


class Connection:
    def cursor(self):
        return Cursor()

    def get_query_status_throw_if_error(self, qid):
        if MODE == "fail":
            raise errors.ProgrammingError("000904: invalid identifier 'NOPE'", errno=904)
        return "RUNNING" if MODE == "slow" else "SUCCESS"

    def is_still_running(self, status):
        return status == "RUNNING"

    def close(self):
        log("CLOSE")


def connect(**kwargs):
    log(f"CONNECT role={kwargs.get('role')}")
    return Connection()
