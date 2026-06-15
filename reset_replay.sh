#!/usr/bin/env bash
#
# reset_replay.sh -- FAST local reset of the writable replay DB from a pristine
# RocksDB snapshot, for the java-tron-oracle OFFLINE replay flow.
#
# The replay DB "poisons forward" each run (it advances past your target block).
# To re-run a range from a clean pre-state you must reset it. A full `cp -a` of
# a multi-GB snapshot takes minutes; this script instead does it in SECONDS by
# HARD-LINKING the immutable RocksDB .sst files (RocksDB never mutates an
# existing SST -- they are content-immutable) and COPYING only the small,
# mutable per-store metadata (CURRENT / MANIFEST-* / OPTIONS-* / *.log / LOCK /
# IDENTITY / engine.properties / rocksdict-config.json). It SKIPS LOG / LOG.old.*
# (debug logs, not needed). The pristine dir is never written.
#
# Safety: hard-linking SSTs is exactly what a RocksDB checkpoint/backup does.
# The writable replay only ever creates NEW SSTs and rewrites its OWN copied
# metadata, so the shared SST inodes (and thus the pristine) are never modified.
#
# Caveat: after a hard-link reset RocksDB may run a one-time compaction on the
# first open (re-evaluating level structure from the copied MANIFEST), so the
# FIRST boot after a fast reset can be slower than after a `cp -a` (which opens
# an exact copy with no compaction). Net time is similar; the fast reset wins
# for back-to-back reruns of the same range. Use --full for a normal first boot.
#
# SETUP (export these, or pass the matching flags):
#   PRISTINE     pristine snapshot dir (contains database/)   READ-ONLY
#   REPLAY_DIR   writable replay dir to (re)create
#
# USAGE
#   reset_replay.sh [--pristine DIR] [--replay DIR] [--full]
#     --pristine DIR   pristine snapshot dir (contains database/)  [default $PRISTINE]
#     --replay   DIR   writable replay dir to (re)create           [default $REPLAY_DIR]
#     --full           use a plain `cp -a` instead of hard-links (slow but
#                      maximally conservative)
#
# A running JVM MUST be stopped and the RocksDB LOCK released first; this script
# refuses to run if it sees a replay JVM.
set -uo pipefail

ORACLE_ROOT="${ORACLE_ROOT:-./oracle-work}"
PRISTINE="${PRISTINE:-$ORACLE_ROOT/LiteFullNode_output-directory}"
REPLAY_DIR="${REPLAY_DIR:-$ORACLE_ROOT/replay}"
FULL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pristine) PRISTINE="$2"; shift 2;;
    --replay)   REPLAY_DIR="$2"; shift 2;;
    --full)     FULL=1; shift;;
    -h|--help)  sed -n '2,40p' "$0"; exit 0;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

SRC="$PRISTINE/database"
DST="$REPLAY_DIR/database"

[[ -d "$SRC" ]] || { echo "ERROR: pristine database missing: $SRC" >&2; exit 1; }

# refuse if a replay JVM is alive or a LOCK lingers
if pgrep -f 'org.tron.program.OracleReplay' >/dev/null 2>&1 \
   || pgrep -f "FullNode.jar.*$REPLAY_DIR" >/dev/null 2>&1; then
  echo "ERROR: a replay JVM is still running. Stop it first." >&2
  exit 1
fi
if compgen -G "$DST/*/LOCK" >/dev/null 2>&1; then
  # LOCK files exist in the snapshot too (they're just empty marker files), so
  # only treat as fatal if a JVM holds one. We already checked for the JVM, so
  # this is fine.
  :
fi

# ensure same filesystem for hard-links
if [[ "$FULL" -eq 0 ]]; then
  src_fs=$(stat -f -c '%i' "$SRC" 2>/dev/null)
  mkdir -p "$REPLAY_DIR"
  dst_fs=$(stat -f -c '%i' "$REPLAY_DIR" 2>/dev/null)
  if [[ "$src_fs" != "$dst_fs" ]]; then
    echo "[reset] pristine and replay are on different filesystems -- falling back to --full cp" >&2
    FULL=1
  fi
fi

echo "[reset] removing old replay DB: $DST"
rm -rf "$DST"
mkdir -p "$DST"

t0=$(date +%s)
if [[ "$FULL" -eq 1 ]]; then
  echo "[reset] FULL copy (cp -a) $SRC -> $DST ..."
  cp -a "$SRC/." "$DST/"
else
  echo "[reset] FAST hard-link reset $SRC -> $DST ..."
  # Recreate dir tree
  (cd "$SRC" && find . -type d -print0) | (cd "$DST" && xargs -0 mkdir -p)
  # Hard-link immutable SSTs (the bulk; instant, no data copied)
  (cd "$SRC" && find . -type f -name '*.sst' -print0) \
    | (cd "$DST" && xargs -0 -I{} cp -al "$SRC/{}" "{}" 2>/dev/null)
  # Copy the small mutable metadata fresh (so the replay rewrites ITS copy)
  (cd "$SRC" && find . -type f \
      \( -name 'CURRENT' -o -name 'MANIFEST-*' -o -name 'OPTIONS-*' \
         -o -name '*.log' -o -name 'LOCK' -o -name 'IDENTITY' \
         -o -name 'engine.properties' -o -name 'rocksdict-config.json' \) -print0) \
    | (cd "$DST" && xargs -0 -I{} cp -a "$SRC/{}" "{}")
fi
t1=$(date +%s)

nsst=$(find "$DST" -type f -name '*.sst' | wc -l)
echo "[reset] done in $((t1 - t0))s. linked/copied $nsst .sst files."
echo "[reset] replay DB ready: $DST"
