#!/usr/bin/env python3
"""Run the golden fixture through the local (trial) lakehouse's telemetry load,
skills/traceforce-lakehouse/duckdb/telemetry.sql (Scout embeds it unchanged and runs it into the
database it builds on the device), and compare agent_events with expected/ (AWS's output).
Offline: needs only the duckdb CLI.

    python3 tests/golden/run_duckdb.py

Builds a Scout lakehouse folder from the fixture in a scratch folder under tests/golden/ (removed
at the end): telemetry/ holds the fixture's raw telemetry for the upload days AWS's 3-day lookback
reads (the local load reads whatever Scout keeps). As Scout does, it first creates every table in
columns.json (the agent_events view joins llm_model_prices, here holding the fixture's prices), then
runs telemetry.sql with root, empty and skip set. agent_events must match expected/ value for value.

Also checks: Scout's *.tmp files are never read; an empty or cut-short gzip fails the load with an
IO Error naming it (Scout skips it then), and a skipped file isn't recorded, so it loads once it is
readable; a re-run loads nothing; whole UTC upload days are kept until they ended more than 30 days
ago.
"""
import datetime as dt
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile

import golden as g

TELEMETRY_SQL = os.path.join(g.REPO, "skills", "traceforce-lakehouse", "duckdb", "telemetry.sql")
ENV = {**os.environ, "DUCKDB_AGENT_MODE": "0"}
# columns.json's types as DuckDB names them
TYPES = {"string": "VARCHAR", "long": "BIGINT", "int": "INTEGER", "double": "DOUBLE",
         "boolean": "BOOLEAN", "timestamp": "TIMESTAMP"}

# Differences from AWS that are accepted; each cell must differ exactly as its rule allows.
KNOWN = {
    # DuckDB writes characters outside the Basic Multilingual Plane (the emoji) as UTF-8, where
    # AWS escapes them as surrogate pairs, and doubles in attribute text as plain decimals (0.0001),
    # where AWS writes them as Java does (1.0E-4). Same values.
    ("telemetry/agent=AGENT_IDENTITY_CLAUDE_CODE/dt=@D0@/SERIAL-1/dev@example.com_0b5c1f6e-1d2a-4c3b-9e8f-7a6b5c4d3e2f/"
     "sess-1/@D0@_120000.123_11111111-1111-4111-8111-111111111111_logs.json.gz#user_prompt", "attrs_json"):
        "same_values",
}


def query(db, sql):
    """Rows of one query as [{column: value}]."""
    out = subprocess.run(["duckdb", "-readonly", "-json", db, "-c", sql], check=True,
                         capture_output=True, text=True, env=ENV).stdout
    return json.loads(out) if out.strip() else []


def lit(v):
    return "'" + v.replace("'", "''") + "'"


def main():
    today = g.utc_today()
    tokens = g.day_tokens(today)
    bad = []
    with tempfile.TemporaryDirectory(prefix=".run-duckdb-", dir=g.HERE) as work:
        root = os.path.join(work, "lakehouse")
        staging = os.path.join(work, "staging")
        db = os.path.join(work, "lakehouse.duckdb")
        empty_json = os.path.join(work, "empty.json")
        open(empty_json, "w").close()
        telemetry_root = os.path.join(root, "telemetry") + "/"

        def load(skip=(), ok=True):
            """telemetry.sql as Scout runs it; returns the files it loaded (or the error when not ok)."""
            sql = (f"SET VARIABLE root = {lit(root)}; SET VARIABLE empty = {lit(empty_json)}; "
                   f"SET VARIABLE skip = [{', '.join(lit(p) for p in skip)}]::VARCHAR[];\n"
                   + open(TELEMETRY_SQL).read())
            r = subprocess.run(["duckdb", "-bail", "-batch", "-noheader", "-list", db], input=sql,
                               capture_output=True, text=True, env=ENV)
            if r.returncode != 0 and ok:
                raise SystemExit(f"telemetry.sql failed: {r.stderr}")
            return int(r.stdout.split()[-1]) if ok else r.stderr

        def events():
            cols = ", ".join(f'CAST("{n}" AS VARCHAR) AS "{n}"' for n, _, _ in g.AGENT_EVENTS)
            return g.normalise(query(db, f"SELECT {cols} FROM agent_events"), g.AGENT_EVENTS,
                               tokens, telemetry_root)

        def recorded():
            return {r["path"] for r in query(db, "SELECT path FROM loaded_files")}

        def check(ok, what):
            if not ok:
                print(what)
                bad.append(what)

        os.makedirs(root)
        g.lay_out(staging, tokens, phase=1)
        days = {tokens[t] for t in ("@D-2@", "@D-1@", "@D0@", "@D+1@")}  # AWS's lookback window
        for d in glob.glob(os.path.join(staging, "telemetry", "*", "dt=*")):
            if os.path.basename(d)[3:] not in days:
                shutil.rmtree(d)
        shutil.move(os.path.join(staging, "telemetry"), os.path.join(root, "telemetry"))
        # Next to a real file of today: Scout's temp copy of it (never read), an empty file (left
        # by a power loss before the rename reached the disk) and one cut short.
        real = sorted(glob.glob(os.path.join(root, "telemetry", "*", f"dt={tokens['@D0@']}", "**",
                                             "*.json.gz"), recursive=True))[0]
        data = open(real, "rb").read()
        open(real + ".tmp", "wb").write(data)
        name = f"{tokens['@D0@']}_120000.500_{{}}-0000-4000-8000-000000000000_logs.json.gz"
        empty, cut = (os.path.join(os.path.dirname(real), name.format(c * 8)) for c in "ec")
        open(empty, "wb").close()
        open(cut, "wb").write(data[:len(data) // 2])

        # Scout's first step: every snapshot table, empty, with the cloud's columns.
        create = "".join('CREATE TABLE "{}" ({});\n'.format(t, ", ".join(
            '"{}" {}'.format(n, TYPES[ty]) for n, ty in (c.split(":") for c in cols)))
            for t, cols in g.SCHEMA["export_tables"].items())
        create += f"INSERT INTO {g.PRICES_TABLE} VALUES " + g.price_values(
            lambda v, t: "NULL" if v is None else (lit(v) if t == "string" else f"CAST({v} AS DOUBLE)")) + ";"
        subprocess.run(["duckdb", "-bail", db], input=create, check=True, capture_output=True, text=True, env=ENV)

        err = load(ok=False)
        check(err.startswith("IO Error: ") and (empty in err or cut in err),
              f"an unreadable file didn't fail the load with an IO Error naming it: {err.strip()}")
        files = load(skip=(empty, cut))
        ev = events()
        check(files > 0 and not {empty, cut, real + ".tmp"} & recorded(),
              f"an unreadable or *.tmp file was recorded, or nothing loaded ({files} files)")
        check(load(skip=(empty, cut)) == 0 and events() == ev, "a re-run loaded files or changed agent_events")

        # Whole UTC days are kept until they ended more than 30 days ago: a copy of today's file named
        # at the start of the day 30 days ago is read (an exact 30-day cutoff would drop it), one 31 days
        # ago isn't.
        old = {}
        for n in (31, 30):
            day = (today - dt.timedelta(days=n)).strftime("%Y%m%d")
            d = os.path.join(root, "telemetry", "agent=AGENT_IDENTITY_CLAUDE_CODE", f"dt={day}",
                             "SERIAL-1", "dev@example.com", f"sess-{n}d")
            os.makedirs(d)
            old[n] = os.path.join(d, f"{day}_000000.000_{n:08d}-0000-4000-8000-000000000000_logs.json.gz")
            open(old[n], "wb").write(data)

        def rows(n):
            return query(db, "SELECT count(*) AS n FROM agent_events "
                             f"WHERE source_object LIKE '%/sess-{n}d/%'")[0]["n"]

        n = load(skip=(empty, cut))
        check(n == 1 and rows(31) == 0 and rows(30) > 0 and len(recorded()) == files + 1,
              f"30-day window: {n} files loaded, {rows(31)} rows of the 31-day file, {rows(30)} of the 30-day one")
        # A day on, rows and loaded_files entries of a day that ended over 30 days ago are deleted: the
        # 30-day file's rows are moved back a day, and the 31-day file recorded as if loaded back then.
        subprocess.run(["duckdb", db, "-c", "UPDATE agent_events_base SET upload_ts = upload_ts - INTERVAL 1 DAY "
                        f"WHERE source_object LIKE '%/sess-30d/%'; INSERT INTO loaded_files VALUES ('{old[31]}')"],
                       check=True, capture_output=True, env=ENV)
        load(skip=(empty, cut))
        check(rows(30) == 0 and len(recorded()) == files + 1,
              f"rows or loaded_files entries over 30 days old were kept: {rows(30)} rows, {len(recorded())} files")
        # A skipped file that has become readable loads on the next run.
        open(empty, "wb").write(data)
        check(load(skip=(cut,)) == 1 and empty in recorded(), "a skipped file now readable wasn't loaded")
        print(f"agent_events {len(ev)} rows from {files} files")
    g.check_same_day(today)

    n = len(bad) + g.diff("agent_events", g.read_rows(os.path.join(g.EXPECTED, "agent_events.jsonl")),
                          ev, KNOWN)
    print("PASS" if not n else f"FAIL ({n})")
    sys.exit(1 if n else 0)


if __name__ == "__main__":
    main()
