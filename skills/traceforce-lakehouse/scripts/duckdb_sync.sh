#!/usr/bin/env bash
# Bring the local (trial) lakehouse up to date from Scout's on-device lakehouse folder: load new
# raw telemetry, swap in a new metadata snapshot, and drop data older than the window. Needs the
# duckdb CLI. Prints what it loaded, if anything, on stderr ("-- local lakehouse: ..."); nothing on
# stdout.
#
#   duckdb_sync.sh
#
# Scout's folder (read only; only telemetry/ and snapshot/ are read, never findings/ or anything
# else):
#   macOS   /Library/Application Support/Traceforce/lakehouse
#   Windows C:\ProgramData\Traceforce\lakehouse
#   Linux   /var/lib/traceforce/lakehouse
# The database is a per-user cache, rebuilt from that folder whenever the load SQL changes:
#   macOS   ~/Library/Caches/traceforce/lakehouse/lakehouse.duckdb
#   Windows %LOCALAPPDATA%\traceforce\lakehouse\lakehouse.duckdb
#   Linux   ${XDG_CACHE_HOME:-~/.cache}/traceforce/lakehouse/lakehouse.duckdb
# Optional:
#   TRACEFORCE_LAKEHOUSE_DIR   Scout's folder (tests)
#   TRACEFORCE_LAKEHOUSE_DB    the database file (tests)
#   TRACEFORCE_LAKEHOUSE_DAYS  upload days kept (default 30; the golden test uses 3)
#
# Exit codes: 0 synced; 1 a load failed (the database is unchanged by it); 3 no Scout folder;
# 4 duckdb is not installed or older than 1.3.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_DIR="$(cd "$HERE/../duckdb" && pwd)"
# duckdb 2.x renders output for coding agents when it detects one; this script reads plain text.
export DUCKDB_AGENT_MODE=0

windows() { case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) return 0 ;; *) return 1 ;; esac; }

default_root() {
  case "$(uname -s)" in
    Darwin) echo "/Library/Application Support/Traceforce/lakehouse" ;;
    MINGW*|MSYS*|CYGWIN*) echo "C:/ProgramData/Traceforce/lakehouse" ;;
    *) echo "/var/lib/traceforce/lakehouse" ;;
  esac
}

default_db() {
  case "$(uname -s)" in
    Darwin) echo "$HOME/Library/Caches/traceforce/lakehouse/lakehouse.duckdb" ;;
    MINGW*|MSYS*|CYGWIN*) echo "${LOCALAPPDATA//\\//}/traceforce/lakehouse/lakehouse.duckdb" ;;
    *) echo "${XDG_CACHE_HOME:-$HOME/.cache}/traceforce/lakehouse/lakehouse.duckdb" ;;
  esac
}

# Paths go to duckdb inside SQL text: / separators (Windows accepts them), no trailing /.
native() {
  local p="$1"
  if windows && command -v cygpath >/dev/null 2>&1; then p="$(cygpath -m "$p")"; fi
  p="${p//\\//}"
  printf '%s' "${p%/}"
}
lit() { printf "'%s'" "${1//\'/\'\'}"; } # SQL string literal

ROOT="$(native "${TRACEFORCE_LAKEHOUSE_DIR:-$(default_root)}")"
DB="${TRACEFORCE_LAKEHOUSE_DB:-$(default_db)}"
DAYS="${TRACEFORCE_LAKEHOUSE_DAYS:-30}"
EMPTY="$(native "$SQL_DIR/empty.txt")"

if ! command -v duckdb >/dev/null 2>&1; then
  echo "duckdb is not installed" >&2
  exit 4
fi
# The load SQL uses DuckDB 1.3's lambda syntax.
VERSION="$(duckdb -version 2>/dev/null | sed -nE 's/^v?([0-9]+)\.([0-9]+).*/\1 \2/p' | head -n 1)"
read -r MAJOR MINOR <<<"${VERSION:-0 0}"
if (( MAJOR < 1 || (MAJOR == 1 && MINOR < 3) )); then
  echo "duckdb $(duckdb -version 2>/dev/null | head -n 1) is too old: the local lakehouse needs 1.3 or newer" >&2
  exit 4
fi
if [[ ! -d "$ROOT" ]]; then
  echo "no local lakehouse folder at $ROOT (Scout creates it on a trial device)" >&2
  exit 3
fi
if ! [[ "$DAYS" =~ ^[1-9][0-9]*$ ]]; then
  echo "TRACEFORCE_LAKEHOUSE_DAYS must be a positive whole number of days" >&2
  exit 2
fi
mkdir -p "$(dirname "$DB")"

# run FILE [SET VARIABLE ...]: one SQL file in one duckdb process, stopping at the first error.
# Prints the file's last result (its summary), if any.
run() {
  local file="$1"; shift
  local args=() v
  for v in "$@"; do args+=(-cmd "SET VARIABLE $v;"); done
  duckdb -bail -batch -noheader -list "$DB" ${args[@]+"${args[@]}"} -f "$SQL_DIR/$file" | tail -n 1
}

# load FILE [SET VARIABLE ...]: run FILE. A gzip DuckDB can't read (empty or cut short, e.g. by a
# power loss before Scout's rename reached the disk) fails the whole run, so run it again with that
# file in the skip list: one bad file can't block the rest.
ERRF="$(mktemp)"
trap 'rm -f "$ERRF"' EXIT
load() {
  local skip=() list out bad s
  while :; do
    list=""
    for s in ${skip[@]+"${skip[@]}"}; do list+="${list:+, }$(lit "$s")"; done
    if out="$(run "$@" "skip = CAST([$list] AS VARCHAR[])" 2>"$ERRF")"; then
      printf '%s' "$out"
      return 0
    fi
    bad="$(sed -nE 's/^IO Error: .*GZIP stream: (.*)$/\1/p' "$ERRF" | head -n 1)"
    bad="${bad//\\//}"
    for s in ${skip[@]+"${skip[@]}"}; do [[ "$s" == "$bad" ]] && bad=""; done
    if [[ "$bad" != "$ROOT/"* ]]; then cat "$ERRF" >&2; return 1; fi
    skip+=("$bad")
    echo "-- local lakehouse: skipped $bad (not a readable gzip file)" >&2
  done
}

# Tables and the version check. A database built by other load SQL (or one this duckdb can't
# open) is a stale cache: delete it and build a new one from Scout's folder.
if ! ERR="$(run schema.sql 2>&1 >/dev/null)"; then
  if grep -qE 'traceforce: schema version mismatch|not a valid DuckDB database|older version|newer version' <<<"$ERR"; then
    rm -f "$DB" "$DB.wal"
    run schema.sql >/dev/null
    echo "-- local lakehouse: rebuilt for this version of the skill" >&2
  else
    echo "$ERR" >&2
    exit 1
  fi
fi

NEW="$(load telemetry.sql "root = $(lit "$ROOT")" "days = $DAYS" "empty = $(lit "$EMPTY")")"
if [[ "$NEW" != "0" ]]; then echo "-- local lakehouse: loaded $NEW new telemetry files" >&2; fi

# The snapshot: the generation named by snapshot/current, loaded as a unit, once.
CURRENT="$ROOT/snapshot/current"
if [[ -f "$CURRENT" ]]; then
  GEN="$(tr -d '[:space:]' < "$CURRENT")"
  if [[ -n "$GEN" && "$GEN" != *[/\\]* && "$GEN" != .* && -d "$ROOT/snapshot/$GEN" ]]; then
    LAST="$(duckdb -batch -noheader -list "$DB" \
      -c "SELECT value FROM sync_state WHERE key = 'snapshot_generation'")"
    if [[ "$GEN" != "$LAST" ]]; then
      SNAP="$(load snapshot.sql "gen_dir = $(lit "$ROOT/snapshot/$GEN")" "gen = $(lit "$GEN")" \
        "empty = $(lit "$EMPTY")")"
      echo "-- local lakehouse: snapshot $GEN: ${SNAP%|*} tables replaced, ${SNAP#*|} kept (file missing, empty or invalid)" >&2
    fi
  fi
fi
