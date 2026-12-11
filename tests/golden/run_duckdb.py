#!/usr/bin/env python3
"""Run the golden fixture through the local (trial) lakehouse's DuckDB load
(skills/traceforce-lakehouse/scripts/duckdb_sync.sh) and compare with expected/ (AWS's output).
Offline: needs only bash and the duckdb CLI.

    python3 tests/golden/run_duckdb.py

Builds a Scout lakehouse folder from the fixture in a scratch folder under tests/golden/ (removed
at the end). telemetry/ holds the fixture's raw telemetry for the upload days AWS's 3-day lookback
reads (the local load reads whatever Scout keeps). Each mirror step becomes a snapshot generation
(snapshot/<gen>/<table>.jsonl.gz, named by snapshot/current) holding each table's newest export
within the cloud mirrors' 8-day window. agent_events and each mirror table must match expected/
value for value.

Also checks: Scout's *.tmp files are never read; an empty or cut-short gzip is skipped without
blocking the rest and isn't recorded, so each sync tries it again and loads it once it is readable;
a re-run loads nothing; a generation already loaded isn't read again; every table has
columns.json's columns and types, and one whose snapshot file is empty or missing is empty; a
broken (no ids), malformed or cut-short snapshot file keeps its table; whole UTC upload days are
kept until they ended more than 30 days ago; a database built by other load code is deleted, and so
is the database once Scout's folder is gone; a price file without the price columns doesn't break
the next sync.
"""
import datetime as dt
import glob
import gzip
import json
import os
import shutil
import subprocess
import sys
import tempfile

import golden as g

SYNC = os.path.join(g.REPO, "skills", "traceforce-lakehouse", "scripts", "duckdb_sync.sh")
MIRROR_WINDOW = 8  # the cloud mirrors read snapshots dated today and the 7 days before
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


def generation(root, exports, gen, tokens):
    """snapshot/<gen>/ from the exports laid out so far, then point snapshot/current at it."""
    d = os.path.join(root, "snapshot", gen)
    os.makedirs(d)
    window = {tokens[f"@D{'0' if n == 0 else f'{-n:+d}'}-@"] for n in range(MIRROR_WINDOW)}
    for t in g.MIRRORS:
        files = [f for f in glob.glob(os.path.join(exports, t, "dt=*", "*.jsonl.gz"))
                 if os.path.basename(os.path.dirname(f))[3:] in window]
        if files:
            shutil.copyfile(max(files), os.path.join(d, f"{t}.jsonl.gz"))
    with gzip.open(os.path.join(d, f"{g.PRICES_TABLE}.jsonl.gz"), "wt") as f:
        f.writelines(json.dumps(r) + "\n" for r in g.PRICE_ROWS)
    point_current(root, gen)


def point_current(root, gen):
    """snapshot/current as Scout writes it: complete, then renamed into place."""
    tmp = os.path.join(root, "snapshot", ".current.tmp")
    open(tmp, "w").write(gen + "\n")
    os.replace(tmp, os.path.join(root, "snapshot", "current"))


def main():
    today = g.utc_today()
    tokens = g.day_tokens(today)
    bad = []
    with tempfile.TemporaryDirectory(prefix=".run-duckdb-", dir=g.HERE) as work:
        root = os.path.join(work, "lakehouse")
        staging = os.path.join(work, "staging")
        exports = os.path.join(staging, "exports")
        cache = os.path.join(work, "cache")
        env = {**ENV, "TRACEFORCE_LAKEHOUSE_DIR": root, "TRACEFORCE_LAKEHOUSE_CACHE": cache}
        telemetry_root = os.path.join(root, "telemetry") + "/"

        err = ""

        def sync():
            nonlocal err
            r = subprocess.run(["bash", SYNC], env=env, capture_output=True, text=True)
            if r.returncode != 0:
                raise SystemExit(f"duckdb_sync.sh exited {r.returncode}: {r.stderr}")
            err = r.stderr
            return r.stdout.strip()

        def events():
            cols = ", ".join(f'CAST("{n}" AS VARCHAR) AS "{n}"' for n, _, _ in g.AGENT_EVENTS)
            return g.normalise(query(db, f"SELECT {cols} FROM agent_events"), g.AGENT_EVENTS,
                               tokens, telemetry_root)

        def ids(t):
            return [r["id"] for r in query(db, f'SELECT id FROM "{t}" ORDER BY id')]

        def mirror(t):
            cols = ", ".join(f'CAST("{n}" AS VARCHAR) AS "{n}"' for n, _, _ in g.MIRRORS[t])
            return g.normalise(query(db, f'SELECT {cols} FROM "{t}"'), g.MIRRORS[t], tokens)

        def loaded():
            return query(db, "SELECT count(*) AS n FROM loaded_files")[0]["n"]

        def skipped():
            """The last sync skipped both unreadable files, and neither is recorded as loaded."""
            recorded = {r["path"] for r in query(db, "SELECT path FROM loaded_files")}
            return all(f"skipped {p}" in err and p not in recorded for p in (empty, cut))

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
        generation(root, exports, "gen-1", tokens)
        gzip.open(os.path.join(root, "snapshot", "gen-1", "user_groups.jsonl.gz"), "wt").close()
        db = sync()
        ev = events()
        files = loaded()
        check(skipped(), f"an unreadable file was recorded or not skipped; sync said: {err.strip()}")
        day1 = mirror(g.MIRROR_TABLE)
        # Every table has columns.json's columns and types; those gen-1 has no rows for (user_groups'
        # file is empty; issue_type_controls and most others have no file) are there anyway, empty.
        cols = {}
        for r in query(db, "SELECT table_name, column_name, data_type FROM duckdb_columns() "
                           "ORDER BY column_index"):
            cols.setdefault(r["table_name"], []).append(f"{r['column_name']}:{r['data_type']}")
        for t, want in g.SCHEMA["export_tables"].items():
            want = [f"{n}:{TYPES[ty]}" for n, ty in (c.split(":") for c in want)]
            loaded_rows = t in (g.MIRROR_TABLE, g.LONG_TABLE, g.PRICES_TABLE)
            check(cols.get(t) == want and (ids(t) != []) == loaded_rows,
                  f"{t} hasn't columns.json's columns, or {'no' if loaded_rows else ''} rows: {cols.get(t)}")
        check(sync() == db and events() == ev and loaded() == files, "a re-run changed agent_events")
        check(skipped(), f"a re-run didn't try the unreadable files again; sync said: {err.strip()}")
        # gen-1 again with different content: a generation already loaded is not read again
        with gzip.open(os.path.join(root, "snapshot", "gen-1", f"{g.MIRROR_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "not-reloaded"}\n')
        sync()
        check(mirror(g.MIRROR_TABLE) == day1, "a generation already loaded was read again")

        g.lay_out(staging, tokens, phase=2)  # day 2, now the newest
        generation(root, exports, "gen-2", tokens)
        sync()  # a1 updated, a2 kept, a3 deleted, a4 inserted
        mirrored = mirror(g.MIRROR_TABLE)
        for phase, gen, what in ((3, "gen-3", "the broken (no ids)"), (4, "gen-4", "the malformed")):
            g.lay_out(staging, tokens, phase=phase)
            generation(root, exports, gen, tokens)
            sync()
            check(mirror(g.MIRROR_TABLE) == mirrored, f"{what} newest snapshot changed the mirror")
        # gen-5: agents has a valid row and a malformed line; agent_conversation_files is cut short
        gen5 = os.path.join(root, "snapshot", "gen-5")
        shutil.copytree(os.path.join(root, "snapshot", "gen-4"), gen5)
        with gzip.open(os.path.join(gen5, f"{g.MIRROR_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "a9"}\nnot json\n')
        acf = os.path.join(gen5, f"{g.LONG_TABLE}.jsonl.gz")
        acf_before = ids(g.LONG_TABLE)
        acf_data = open(acf, "rb").read()
        open(acf, "wb").write(acf_data[:len(acf_data) // 2])
        point_current(root, "gen-5")
        sync()
        check(mirror(g.MIRROR_TABLE) == mirrored, "a malformed line among valid rows changed the mirror")
        check(ids(g.LONG_TABLE) == acf_before, "a cut-short snapshot file changed its table")
        gen = query(db, "SELECT gen FROM snapshot_generation")
        check(gen == [{"gen": "gen-5"}], f"snapshot_generation is {gen}, expected gen-5")
        others = {t: mirror(t) for t in g.OTHER_MIRRORS}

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

        sync()
        check("loaded 1 new telemetry files" in err and rows(31) == 0 and rows(30) > 0 and loaded() == files + 1,
              f"30-day window: {rows(31)} rows of the 31-day file, {rows(30)} of the 30-day one, "
              f"{loaded()} files loaded, expected {files + 1}; sync said: {err.strip()}")
        # A day on, rows and loaded_files entries of a day that ended over 30 days ago are deleted: the
        # 30-day file's rows are moved back a day, and the 31-day file recorded as if loaded back then.
        subprocess.run(["duckdb", db, "-c", "UPDATE agent_events_base SET upload_ts = upload_ts - INTERVAL 1 DAY "
                        f"WHERE source_object LIKE '%/sess-30d/%'; INSERT INTO loaded_files VALUES ('{old[31]}')"],
                       check=True, capture_output=True, env=ENV)
        sync()
        check(rows(30) == 0 and loaded() == files + 1,
              f"rows or loaded_files entries over 30 days old were kept: {rows(30)} rows, {loaded()} files")
        # A database built by other load code is deleted; the current one is kept.
        stale = os.path.join(cache, "lakehouse-0.duckdb")
        open(stale, "w").close()
        check(sync() == db and not os.path.exists(stale), "a stale database file was not deleted")
        # A price file without the price columns: no estimates, but the next sync still works.
        shutil.copytree(gen5, os.path.join(root, "snapshot", "gen-6"))
        with gzip.open(os.path.join(root, "snapshot", "gen-6", f"{g.PRICES_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "p1", "model_key": "gpt-golden"}\n')
        point_current(root, "gen-6")
        sync()
        check(sync() == db, "a price file without the price columns broke the next sync")
        # A skipped file that has become readable loads on the next sync.
        open(empty, "wb").write(data)
        sync()
        check("loaded 1 new telemetry files" in err and loaded() == files + 2,
              f"a skipped file now readable wasn't loaded; sync said: {err.strip()}")
        # Without Scout's folder, the database is deleted.
        shutil.rmtree(root)
        r = subprocess.run(["bash", SYNC], env=env, capture_output=True, text=True)
        check(r.returncode == 3 and not glob.glob(os.path.join(cache, "lakehouse-*.duckdb*")),
              f"the database outlived Scout's folder: exit {r.returncode}, {os.listdir(cache)}")
        print(f"agent_events {len(ev)} rows from {files} files; {g.MIRROR_TABLE} {len(mirrored)} rows; "
              + ", ".join(f"{t} {len(r)} rows" for t, r in others.items()))
    g.check_same_day(today)

    n = len(bad) + g.diff("agent_events", g.read_rows(os.path.join(g.EXPECTED, "agent_events.jsonl")),
                          ev, KNOWN)
    for name, got in ((f"{g.MIRROR_TABLE}_day1", day1), (g.MIRROR_TABLE, mirrored), *others.items()):
        n += g.diff(name, g.read_rows(os.path.join(g.EXPECTED, f"{name}.jsonl")), got)
    print("PASS" if not n else f"FAIL ({n})")
    sys.exit(1 if n else 0)


if __name__ == "__main__":
    main()
