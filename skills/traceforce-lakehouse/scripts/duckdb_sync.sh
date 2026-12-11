#!/usr/bin/env bash
# Print the local (trial) lakehouse's database path (stdout), then bring it up to date from Scout's
# on-device lakehouse folder. Needs the duckdb CLI, 1.3 or newer. What it loaded goes to stderr.
#
#   DB="$(duckdb_sync.sh)" && duckdb -readonly "$DB" -c "SELECT count(*) FROM agent_events"
#
# Scout's folder (read only: telemetry/ and snapshot/):
#   macOS   /Library/Application Support/Traceforce/lakehouse
#   Windows C:\ProgramData\Traceforce\lakehouse
#   Linux   /var/lib/traceforce/lakehouse
# The database is a per-user cache, named after this load code, columns.json and the duckdb
# version, so a change to any of them builds a new one from Scout's folder:
#   macOS   ~/Library/Caches/traceforce/lakehouse/
#   Windows %LOCALAPPDATA%\traceforce\lakehouse\
#   Linux   ${XDG_CACHE_HOME:-~/.cache}/traceforce/lakehouse/
# TRACEFORCE_LAKEHOUSE_DIR and TRACEFORCE_LAKEHOUSE_CACHE override them (tests).
# It keeps telemetry by whole UTC upload days, until a day ended more than 30 days ago.
#
# Exit codes: 0 synced; 1 the telemetry load failed (the database is unchanged by it); 3 no Scout
# folder (the database is deleted); 4 no duckdb 1.3 or newer.
set -euo pipefail

SQL="$(cd "$(dirname "${BASH_SOURCE[0]}")/../duckdb" && pwd)/telemetry.sql"
COLUMNS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../terraform/schema" && pwd)/columns.json"
export DUCKDB_AGENT_MODE=0 # duckdb 2.x formats output for coding agents; this script reads text

case "$(uname -s)" in
  Darwin) ROOT="/Library/Application Support/Traceforce/lakehouse"
          CACHE="$HOME/Library/Caches/traceforce/lakehouse" ;;
  MINGW*|MSYS*|CYGWIN*) ROOT="C:/ProgramData/Traceforce/lakehouse"
          CACHE="${LOCALAPPDATA//\\//}/traceforce/lakehouse" ;;
  *) ROOT="/var/lib/traceforce/lakehouse"
     CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/traceforce/lakehouse" ;;
esac
ROOT="${TRACEFORCE_LAKEHOUSE_DIR:-$ROOT}"
CACHE="${TRACEFORCE_LAKEHOUSE_CACHE:-$CACHE}"

# Paths go to duckdb inside SQL text: / separators (Windows accepts them), no trailing /.
native() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then p="$(cygpath -m "$p")"; fi
  p="${p//\\//}"
  printf '%s' "${p%/}"
}
lit() { printf "'%s'" "${1//\'/\'\'}"; } # SQL string literal

# The folder first: without one, this device has no local lakehouse, so the agent should ask which
# engine to use, not have the user install duckdb.
if [[ ! -d "$ROOT" ]]; then
  # Scout deleted its folder, so this copy of it goes too.
  rm -f "$CACHE"/lakehouse-*.duckdb*
  echo "no local lakehouse folder at $ROOT (Scout creates it on a trial device)" >&2
  exit 3
fi
if ! duckdb -c "SELECT list_transform([1], lambda x: x)" >/dev/null 2>&1; then
  echo "the local lakehouse needs the duckdb CLI, 1.3 or newer" >&2
  exit 4
fi
ROOT="$(native "$ROOT")"
mkdir -p "$CACHE"
DB="$CACHE/lakehouse-$(cat "$SQL" "$COLUMNS" "${BASH_SOURCE[0]}" <(duckdb -version) | cksum | cut -d' ' -f1).duckdb"
for f in "$CACHE"/lakehouse-*.duckdb*; do [[ "$f" == "$DB"* ]] || rm -f "$f"; done
echo "$DB" # first, so a failed update still leaves what is loaded queryable
EMPTY="$CACHE/empty.json"
ERR="$CACHE/sync.err"
: > "$EMPTY"

# Every snapshot table, empty, with the cloud's columns: as in the cloud, a table whose file is
# empty or missing still answers a query. A snapshot file with rows replaces it below.
duckdb -batch -noheader -list <<SQL | duckdb -bail -batch "$DB"
SELECT format('CREATE TABLE IF NOT EXISTS "{}" ({});', t.key, array_to_string(list_transform(t.value,
  lambda c: format('"{}" {}', split_part(c, ':', 1), split_part(c, ':', 2))), ', '))
FROM (SELECT unnest(map_entries(export_tables)) AS t
      FROM read_json($(lit "$(native "$COLUMNS")"), columns = {export_tables: 'MAP(VARCHAR, VARCHAR[])'}));
SQL

# New telemetry. A file DuckDB can't read (empty or cut short by a power loss before Scout's
# rename reached the disk, unreadable, or deleted by Scout meanwhile) fails the whole load: load
# the rest again without it. It isn't recorded, so the next sync tries it again.
SKIP=""
while ! NEW="$(duckdb -bail -batch -noheader -list "$DB" \
    -cmd "SET VARIABLE root = $(lit "$ROOT"); SET VARIABLE empty = $(lit "$(native "$EMPTY")");
          SET VARIABLE skip = [$SKIP]::VARCHAR[];" \
    -f "$SQL" 2>"$ERR" | tail -n 1)"; do
  E="$(<"$ERR")"
  E="${E//\\//}"
  BAD="${E#*"$ROOT/telemetry/"}"
  BAD="$ROOT/telemetry/${BAD%%.json.gz*}.json.gz"
  if [[ "$E" != "IO Error: "*"$ROOT/telemetry/"*.json.gz* || "$SKIP" == *"$(lit "$BAD")"* ]]; then
    cat "$ERR" >&2; exit 1
  fi
  SKIP+="${SKIP:+, }$(lit "$BAD")"
  echo "-- local lakehouse: skipped $BAD (DuckDB can't read it; the next sync tries it again)" >&2
done
if [[ "$NEW" != "0" ]]; then echo "-- local lakehouse: loaded $NEW new telemetry files" >&2; fi

# The snapshot generation named by snapshot/current, once. Each <table>.jsonl.gz replaces its
# table in one statement, with the cloud's columns and types as above: a column the file lacks is
# NULL, and a key or table that columns.json lacks is left out, as in the cloud. A file that is
# unreadable, not JSON lines, or without a row with an id fails that statement, which keeps the
# table as it was (duckdb goes on to the next one).
GEN=""
if [[ -f "$ROOT/snapshot/current" ]]; then GEN="$(tr -d '[:space:]' < "$ROOT/snapshot/current")"; fi
if [[ -n "$GEN" && "$GEN" != *[/\\]* && "$GEN" != .* && -d "$ROOT/snapshot/$GEN" && "$GEN" != \
    "$(duckdb -batch -noheader -list "$DB" -c "CREATE TABLE IF NOT EXISTS snapshot_generation (gen VARCHAR);
                                               SELECT gen FROM snapshot_generation")" ]]; then
  # One statement per file of a table in columns.json. Each value is read as text and converted as the
  # cloud's mirror does, NULL when it doesn't convert: a timestamp from an ISO 8601 date or date-time
  # (its offset applied, to UTC), a long or int from whole-number text, a double or boolean by TRY_CAST.
  LOAD="$(duckdb -batch -noheader -list <<SQL
SELECT format('CREATE OR REPLACE TABLE "{0}" AS SELECT {1} FROM {2} WHERE id IS NOT NULL AND (SELECT CASE WHEN count(id) > 0 THEN true ELSE error(''no row with an id'') END FROM {2});',
  t.key, array_to_string(list_transform(t.value, lambda c: format(CASE split_part(c, ':', 2)
    WHEN 'string' THEN '"{0}"'
    WHEN 'timestamp' THEN 'CAST(TRY_CAST(CASE WHEN regexp_matches("{0}", ''^[0-9-]+(T|$)'') THEN "{0}" END AS TIMESTAMPTZ) AS TIMESTAMP)'
    WHEN 'long' THEN 'TRY_CAST(CASE WHEN regexp_matches("{0}", ''^[+-]?[0-9]+$'') THEN "{0}" END AS {1})'
    WHEN 'int' THEN 'TRY_CAST(CASE WHEN regexp_matches("{0}", ''^[+-]?[0-9]+$'') THEN "{0}" END AS {1})'
    ELSE 'TRY_CAST("{0}" AS {1})' END || ' AS "{0}"', split_part(c, ':', 1), split_part(c, ':', 2))), ', '),
  format('read_json(''{}'', columns = {{{}}})', replace(replace(file, '\', '/'), '''', ''''''),
    array_to_string(list_transform(t.value, lambda c: format('''{}'': ''VARCHAR''', split_part(c, ':', 1))), ', ')))
FROM (SELECT unnest(map_entries(export_tables)) AS t
      FROM read_json($(lit "$(native "$COLUMNS")"), columns = {export_tables: 'MAP(VARCHAR, VARCHAR[])'})),
     glob($(lit "$ROOT/snapshot/$GEN/*.jsonl.gz"))
WHERE ends_with(replace(file, '\', '/'), '/' || t.key || '.jsonl.gz');
SQL
)"
  N="$(grep -c '^CREATE' <<<"$LOAD" || true)"
  KEPT="$(duckdb -batch "$DB" <<<"SET TimeZone = 'UTC';
$LOAD
CREATE OR REPLACE TABLE snapshot_generation AS SELECT $(lit "$GEN") AS gen;" 2>&1 >/dev/null | grep -c ' Error: ' || true)"
  echo "-- local lakehouse: snapshot $GEN: $((N - KEPT)) tables replaced, $KEPT kept (unreadable or invalid file)" >&2
fi
