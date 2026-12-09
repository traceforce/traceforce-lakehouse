#!/usr/bin/env python3
"""Run the golden fixture through the local (trial) lakehouse's DuckDB load
(skills/traceforce-lakehouse/scripts/duckdb_sync.sh and duckdb/*.sql) and compare with expected/
(AWS's output). Offline: needs only bash and the duckdb CLI.

    python3 tests/golden/run_duckdb.py [--out DIR]   # DIR: also write this run's rows there

Builds a Scout lakehouse folder from the fixture in a scratch folder under tests/golden/ (removed at
the end): telemetry/ is the fixture's raw telemetry; each mirror step becomes a snapshot generation
(snapshot/<gen>/<table>.jsonl.gz + manifest.json, named by snapshot/current). The cloud mirrors
pick each table's newest snapshot dated within the last 8 days, so each generation holds that file
per table: agents from day 1, then day 2, then the broken and the malformed one;
agent_conversation_files from D-7; issue_type_controls has no file in the window, so the manifest
lists it with no file (the table stays empty). llm_model_prices is a file in every generation, with
the rows the other runners seed. The load window is 3 days (TRACEFORCE_LAKEHOUSE_DAYS=3), the
lookback expected/ assumes.

Also checks: Scout's *.tmp files are never read; an empty or cut-short gzip (telemetry or snapshot)
is skipped without blocking the rest; a re-run loads nothing new; a generation already loaded isn't
read again; the broken and the malformed newest snapshots change nothing (locally the sync succeeds
and keeps the table, where the cloud mirror run fails on the malformed one), including a malformed
line among valid rows; a shorter window deletes the older rows and forgets their files; a database
built by other load SQL is rebuilt.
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
DAYS = g.LOOKBACK_DAYS
MIRROR_WINDOW = 8  # the cloud mirrors read snapshots dated today and the 7 days before

# Differences from AWS that are accepted; each cell must differ exactly as its rule allows.
KNOWN = {
    # DuckDB writes characters outside the Basic Multilingual Plane (the emoji) as UTF-8; AWS
    # escapes them as surrogate pairs. Same JSON value.
    ("telemetry/agent=AGENT_IDENTITY_CLAUDE_CODE/dt=@D0@/SERIAL-1/dev@example.com_0b5c1f6e-1d2a-4c3b-9e8f-7a6b5c4d3e2f/"
     "sess-1/@D0@_120000.123_11111111-1111-4111-8111-111111111111_logs.json.gz#user_prompt", "attrs_json"):
        "non_bmp_escape",
}


def duckdb(db, sql):
    """Rows of one query as [{column: text or None}] (every value cast to text in the SQL)."""
    out = subprocess.run(["duckdb", "-readonly", "-json", db, "-c", sql], check=True,
                         capture_output=True, text=True,
                         env={**os.environ, "DUCKDB_AGENT_MODE": "0"}).stdout
    return json.loads(out) if out.strip() else []


def dump(db, table, cols):
    sel = ", ".join(f'CAST("{n}" AS VARCHAR) AS "{n}"' for n, _, _ in cols)
    return duckdb(db, f'SELECT {sel} FROM "{table}"')


def generation(root, exports, gen, tokens):
    """snapshot/<gen>/ from the exports laid out so far, then point snapshot/current at it."""
    d = os.path.join(root, "snapshot", gen)
    os.makedirs(d)
    window = {tokens[f"@D{'0' if n == 0 else f'{-n:+d}'}-@"] for n in range(MIRROR_WINDOW)}
    tables = []
    for t in g.MIRRORS:
        files = [f for f in glob.glob(os.path.join(exports, t, "dt=*", "*.jsonl.gz"))
                 if os.path.basename(os.path.dirname(f))[3:] in window]
        if files:
            shutil.copyfile(max(files), os.path.join(d, f"{t}.jsonl.gz"))
        tables.append({"name": t, "scope": "org", "etag": gen})
    with gzip.open(os.path.join(d, f"{g.PRICES_TABLE}.jsonl.gz"), "wt") as f:
        for r in g.PRICE_ROWS:
            f.write(json.dumps(r) + "\n")
    tables.append({"name": g.PRICES_TABLE, "scope": "global", "etag": gen})
    json.dump({"generated_at": "2026-01-01T00:00:00Z", "tables": tables},
              open(os.path.join(d, "manifest.json"), "w"))
    point_current(root, gen)


def point_current(root, gen):
    """snapshot/current as Scout writes it: complete, then renamed into place."""
    tmp = os.path.join(root, "snapshot", ".current.tmp")
    open(tmp, "w").write(gen + "\n")
    os.replace(tmp, os.path.join(root, "snapshot", "current"))


def main():
    today = g.utc_today()
    tokens = g.day_tokens(today)
    bad = 0
    with tempfile.TemporaryDirectory(prefix=".run-duckdb-", dir=g.HERE) as work:
        root = os.path.join(work, "lakehouse")
        staging = os.path.join(work, "staging")
        exports = os.path.join(staging, "exports")
        db = os.path.join(work, "cache", "lakehouse.duckdb")
        env = {**os.environ, "TRACEFORCE_LAKEHOUSE_DIR": root, "TRACEFORCE_LAKEHOUSE_DB": db,
               "TRACEFORCE_LAKEHOUSE_DAYS": str(DAYS)}
        telemetry_root = os.path.join(root, "telemetry") + "/"

        def sync():
            r = subprocess.run(["bash", SYNC], env=env, capture_output=True, text=True)
            if r.returncode != 0 or r.stdout:
                raise SystemExit(f"duckdb_sync.sh exited {r.returncode}: {r.stdout}{r.stderr}")
            return r.stderr

        def events():
            return g.normalise(dump(db, "agent_events", g.AGENT_EVENTS), g.AGENT_EVENTS, tokens,
                               telemetry_root)

        def mirror(t):
            return g.normalise(dump(db, t, g.MIRRORS[t]), g.MIRRORS[t], tokens)

        def loaded():
            return duckdb(db, "SELECT count(*) AS n FROM loaded_files")[0]["n"]

        os.makedirs(root)
        g.lay_out(staging, tokens, phase=1)
        shutil.move(os.path.join(staging, "telemetry"), os.path.join(root, "telemetry"))
        # Next to a real file of today: Scout's temp copy of it (never read), an empty file (left
        # by a power loss before the rename reached the disk) and one cut short (skipped, not
        # blocking the rest).
        real = sorted(glob.glob(os.path.join(root, "telemetry", "*", f"dt={tokens['@D0@']}", "**",
                                             "*.json.gz"), recursive=True))[0]
        data = open(real, "rb").read()
        open(real + ".tmp", "wb").write(data)
        open(os.path.join(os.path.dirname(real), "empty_logs.json.gz"), "wb").close()
        open(os.path.join(os.path.dirname(real), "cut_logs.json.gz"), "wb").write(data[:len(data) // 2])
        generation(root, exports, "gen-1", tokens)
        sync()
        ev = events()
        day1 = mirror(g.MIRROR_TABLE)
        files = loaded()
        sync()  # nothing new: no file loads twice
        if events() != ev or loaded() != files:
            print("re-run changed agent_events or loaded_files (not idempotent)")
            bad += 1
        # gen-1 again with different content: a generation already loaded is not read again
        with gzip.open(os.path.join(root, "snapshot", "gen-1", f"{g.MIRROR_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "not-reloaded"}\n')
        sync()
        if mirror(g.MIRROR_TABLE) != day1:
            print("a generation already loaded was read again")
            bad += 1

        g.lay_out(staging, tokens, phase=2)  # day 2, now the newest
        generation(root, exports, "gen-2", tokens)
        sync()  # updates a1, keeps a2, deletes a3, inserts a4
        mirrored = mirror(g.MIRROR_TABLE)
        g.lay_out(staging, tokens, phase=3)  # broken newest snapshot (rows without an id)
        generation(root, exports, "gen-3", tokens)
        sync()
        if mirror(g.MIRROR_TABLE) != mirrored:
            print("broken newest snapshot changed the mirror")
            bad += 1
        g.lay_out(staging, tokens, phase=4)  # malformed newest snapshot (not JSON)
        generation(root, exports, "gen-4", tokens)
        sync()
        if mirror(g.MIRROR_TABLE) != mirrored:
            print("the malformed newest snapshot changed the mirror")
            bad += 1
        # gen-5: agents has a valid row and a malformed line; agent_conversation_files is cut short.
        # Both tables keep their rows; the other tables still load.
        gen5 = os.path.join(root, "snapshot", "gen-5")
        shutil.copytree(os.path.join(root, "snapshot", "gen-4"), gen5)
        with gzip.open(os.path.join(gen5, f"{g.MIRROR_TABLE}.jsonl.gz"), "wt") as f:
            f.write('{"id": "a9"}\nnot json\n')
        acf = os.path.join(gen5, "agent_conversation_files.jsonl.gz")
        acf_data = open(acf, "rb").read()
        open(acf, "wb").write(acf_data[:len(acf_data) // 2])
        point_current(root, "gen-5")
        sync()
        if mirror(g.MIRROR_TABLE) != mirrored:
            print("a malformed line among valid rows changed the mirror")
            bad += 1
        others = {t: mirror(t) for t in g.OTHER_MIRRORS}
        state = {r["key"]: r["value"] for r in duckdb(db, "SELECT key, value FROM sync_state")}
        if state.get("snapshot_generation") != "gen-5":
            print(f"snapshot_generation is {state.get('snapshot_generation')}, expected gen-5")
            bad += 1
        # Retention: a 1-day window keeps only rows uploaded today or later (tomorrow, for fast
        # device clocks) and forgets the older files, so a wider window would load them again.
        env["TRACEFORCE_LAKEHOUSE_DAYS"] = "1"
        sync()
        recent = [r for r in ev if r["upload_ts"][:6] in ("@D0-@ ", "@D+1-@")]
        kept = loaded()
        if events() != recent or duckdb(db, "SELECT count(*) AS n FROM loaded_files WHERE dt < "
                                            "CAST(make_timestamp(epoch_us(now())) AS DATE)")[0]["n"]:
            print(f"1-day retention kept {len(events())} rows, expected {len(recent)}, "
                  "or kept older loaded_files entries")
            bad += 1
        subprocess.run(["duckdb", db, "-c", "UPDATE sync_state SET value = 'stale' WHERE key = 'schema_version'"],
                       check=True, capture_output=True, env={**os.environ, "DUCKDB_AGENT_MODE": "0"})
        if "rebuilt" not in sync() or events() != recent:
            print("a database built by other load SQL wasn't rebuilt from Scout's folder")
            bad += 1
        print(f"agent_events {len(ev)} rows from {files} files ({len(recent)} rows, {kept} files after "
              f"a 1-day retention); {g.MIRROR_TABLE} {len(mirrored)} rows; "
              + ", ".join(f"{t} {len(r)} rows" for t, r in others.items()))
    g.check_same_day(today)

    if "--out" in sys.argv:  # keep this run's rows for inspection
        out = sys.argv[sys.argv.index("--out") + 1]
        g.write_rows(os.path.join(out, "agent_events.jsonl"), ev)
        g.write_rows(os.path.join(out, f"{g.MIRROR_TABLE}_day1.jsonl"), day1)
        g.write_rows(os.path.join(out, f"{g.MIRROR_TABLE}.jsonl"), mirrored)
        for t, rows in others.items():
            g.write_rows(os.path.join(out, f"{t}.jsonl"), rows)
    bad += g.diff("agent_events", g.read_rows(os.path.join(g.EXPECTED, "agent_events.jsonl")), ev, KNOWN)
    bad += g.diff(f"{g.MIRROR_TABLE}_day1", g.read_rows(os.path.join(g.EXPECTED, f"{g.MIRROR_TABLE}_day1.jsonl")), day1, KNOWN)
    bad += g.diff(g.MIRROR_TABLE, g.read_rows(os.path.join(g.EXPECTED, f"{g.MIRROR_TABLE}.jsonl")), mirrored, KNOWN)
    for t, rows in others.items():
        bad += g.diff(t, g.read_rows(os.path.join(g.EXPECTED, f"{t}.jsonl")), rows, KNOWN)
    print("PASS" if not bad else f"FAIL ({bad})")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
