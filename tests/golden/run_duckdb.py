#!/usr/bin/env python3
"""Run the golden fixture through the local (trial) lakehouse's DuckDB load
(skills/traceforce-lakehouse/scripts/duckdb_sync.sh) and compare with expected/ (AWS's output).
Offline: needs only bash and the duckdb CLI.

    python3 tests/golden/run_duckdb.py

Builds a Scout lakehouse folder from the fixture in a scratch folder under tests/golden/ (removed
at the end). telemetry/ holds the fixture's raw telemetry for the upload days AWS's 3-day lookback
reads (the local load reads whatever Scout keeps). Each mirror step becomes a snapshot generation
(snapshot/<gen>/<table>.jsonl.gz, named by snapshot/current) holding each table's newest export
within the cloud mirrors' 8-day window. agent_events must match expected/ value for value; each
mirror table must hold expected/'s ids (DuckDB infers its column types, so values aren't compared).

Also checks: Scout's *.tmp files are never read; an empty or cut-short gzip is skipped without
blocking the rest; a re-run loads nothing; a generation already loaded isn't read again; a broken
(no ids), malformed or cut-short snapshot file keeps its table; a file Scout deletes takes its rows
with it; a database built by other load code is deleted; a price file without the price columns
doesn't break the next sync.
"""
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

        def sync():
            r = subprocess.run(["bash", SYNC], env=env, capture_output=True, text=True)
            if r.returncode != 0:
                raise SystemExit(f"duckdb_sync.sh exited {r.returncode}: {r.stderr}")
            return r.stdout.strip()

        def events():
            cols = ", ".join(f'CAST("{n}" AS VARCHAR) AS "{n}"' for n, _, _ in g.AGENT_EVENTS)
            return g.normalise(query(db, f"SELECT {cols} FROM agent_events"), g.AGENT_EVENTS,
                               tokens, telemetry_root)

        def ids(t):
            if not query(db, f"SELECT 1 FROM duckdb_tables() WHERE table_name = '{t}'"):
                return []
            return [r["id"] for r in query(db, f'SELECT id FROM "{t}" ORDER BY id')]

        def loaded():
            return query(db, "SELECT count(*) AS n FROM loaded_files")[0]["n"]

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
        open(os.path.join(os.path.dirname(real), "empty_logs.json.gz"), "wb").close()
        open(os.path.join(os.path.dirname(real), "cut_logs.json.gz"), "wb").write(data[:len(data) // 2])
        generation(root, exports, "gen-1", tokens)
        db = sync()
        ev = events()
        files = loaded()
        day1 = ids(g.MIRROR_TABLE)
        check(sync() == db and events() == ev and loaded() == files, "a re-run changed agent_events")
        # gen-1 again with different content: a generation already loaded is not read again
        with gzip.open(os.path.join(root, "snapshot", "gen-1", f"{g.MIRROR_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "not-reloaded"}\n')
        sync()
        check(ids(g.MIRROR_TABLE) == day1, "a generation already loaded was read again")

        g.lay_out(staging, tokens, phase=2)  # day 2, now the newest
        generation(root, exports, "gen-2", tokens)
        sync()  # a1 updated, a2 kept, a3 deleted, a4 inserted
        mirrored = ids(g.MIRROR_TABLE)
        for phase, gen, what in ((3, "gen-3", "the broken (no ids)"), (4, "gen-4", "the malformed")):
            g.lay_out(staging, tokens, phase=phase)
            generation(root, exports, gen, tokens)
            sync()
            check(ids(g.MIRROR_TABLE) == mirrored, f"{what} newest snapshot changed the mirror")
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
        check(ids(g.MIRROR_TABLE) == mirrored, "a malformed line among valid rows changed the mirror")
        check(ids(g.LONG_TABLE) == acf_before, "a cut-short snapshot file changed its table")
        gen = query(db, "SELECT gen FROM snapshot_generation")
        check(gen == [{"gen": "gen-5"}], f"snapshot_generation is {gen}, expected gen-5")
        others = {t: ids(t) for t in g.OTHER_MIRRORS}

        # A file Scout deletes (it keeps 30 days) takes its rows and its loaded_files entry along.
        gone = ev[0]["source_object"]
        os.remove(telemetry_root + g._sub(gone, tokens)[len("telemetry/"):])
        sync()
        check(events() == [r for r in ev if r["source_object"] != gone] and loaded() == files - 1,
              "a deleted telemetry file kept its rows or its loaded_files entry")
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
        print(f"agent_events {len(ev)} rows from {files} files; {g.MIRROR_TABLE} {len(mirrored)} rows; "
              + ", ".join(f"{t} {len(r)} rows" for t, r in others.items()))
    g.check_same_day(today)

    n = len(bad) + g.diff("agent_events", g.read_rows(os.path.join(g.EXPECTED, "agent_events.jsonl")),
                          ev, KNOWN)
    for name, got in ((f"{g.MIRROR_TABLE}_day1", day1), (g.MIRROR_TABLE, mirrored), *others.items()):
        want = sorted(r["id"] for r in g.read_rows(os.path.join(g.EXPECTED, f"{name}.jsonl")))
        if got != want:
            print(f"  {name}: ids {got}, expected {want}")
            n += 1
    print("PASS" if not n else f"FAIL ({n})")
    sys.exit(1 if n else 0)


if __name__ == "__main__":
    main()
