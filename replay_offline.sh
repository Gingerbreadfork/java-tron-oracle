#!/usr/bin/env bash
#
# replay_offline.sh -- the CONTENTION-PROOF, re-runnable java-tron-oracle replay.
#
# It pre-fetches the target blocks ONCE into a local file and applies them
# OFFLINE via the OracleReplay harness (Manager.pushBlock, no peers). This is
# deterministic, contention-proof, and fully re-runnable. (A live-p2p variant
# exists for reference -- replay.sh -- but it stalls under CPU contention when a
# peer drops the node on a keepalive timeout. Prefer this offline flow.)
#
# Pipeline:
#   1. (optional) reset the writable replay DB from the pristine snapshot (FAST
#      hard-link reset, ~5s) so the range runs from a clean pre-state.
#   2. fetch blocks [head+1 .. TO] from the reference node's gRPC into a local
#      .blocks file (skipped if the file already covers the range).
#   3. replay OFFLINE with JT_DUMP gating -> dump log (the JT state-delta etc.).
#
# SETUP (export these, or pass the matching flags). See README "Setup".
#   JT_REPO      your instrumented java-tron checkout (built FullNode.jar)
#   JDK8         JDK 8 home used to build/run java-tron (e.g. ~/jdk8/...)
#   ORACLE_ROOT  scratch dir holding the pristine snapshot + replay DB + blocks
#   PRISTINE     pristine java LiteFullNode RocksDB snapshot (READ-ONLY)
#   REPLAY_DIR   writable replay DB dir (created/reset from PRISTINE)
#   CONF         java-tron conf for the replay node (ROCKSDB engine, no witness)
#   BLOCKS_DIR   dir for fetched .blocks files
#   REF          reference node gRPC host:port (must be PAST your target block)
#   PRISTINE_HEAD  block number at the head of PRISTINE (so fetch starts head+1)
#
# USAGE
#   replay_offline.sh --to <TARGET_BLOCK> [options]
#     --to N            apply blocks up to and including N (required)
#     --from N          JT_FROM: only DUMP blocks >= N (default: fetch-from)
#     --fetch-from N    fetch blocks starting at N (= DB head+1; MUST link).
#                       Default PRISTINE_HEAD+1 (correct after --reset). Pass
#                       <currentHead+1> when RESUMING without --reset.
#     --dump-to N       JT_TO:   only DUMP blocks <= N (default: --to)
#     --addr HEX        JT_ADDR: gate windowed-avg + setEnergyUsage dumps to acct
#     --contract HEX    JT_CONTRACT: gate phase=sstore dumps to one contract
#     --no-statedelta   JT_STATEDELTA=0 (suppress acct/sstore/dynprop/receipt)
#     --reset           FAST hard-link reset the replay DB from pristine first
#     --reset-full      FULL cp -a reset (slow, maximally conservative)
#     --ref HOST:PORT   reference gRPC node (default $REF)
#     --blocks FILE     block file path (default: auto under --blocks-dir)
#     --blocks-dir D    dir for block files (default $BLOCKS_DIR)
#     --log F           dump log path (default /tmp/jt_dump.log)
#     --xmx N           JVM heap (default 10g)
#     --stop-at N       OracleReplay stop-at (default = --to)
#     --refetch         force re-fetch even if a covering block file exists
#
# OUTPUT
#   The JT dump lines + harness progress -> the dump log. grep '^JT ' for dumps.
set -uo pipefail

# ---- paths (override via env or the matching flags) ------------------------
# Defaults are PLACEHOLDERS rooted under ./oracle-work; point them at your own
# java-tron checkout, JDK, snapshot, and scratch dir.
JT_REPO="${JT_REPO:?set JT_REPO to your instrumented java-tron checkout}"
JAR="${JAR:-$JT_REPO/framework/build/libs/FullNode.jar}"
JDK8="${JDK8:?set JDK8 to your JDK 8 home}"
ORACLE_ROOT="${ORACLE_ROOT:-./oracle-work}"
PRISTINE="${PRISTINE:-$ORACLE_ROOT/LiteFullNode_output-directory}"
REPLAY_DIR="${REPLAY_DIR:-$ORACLE_ROOT/replay}"
CONF="${CONF:-$ORACLE_ROOT/replay.conf}"
BLOCKS_DIR="${BLOCKS_DIR:-$ORACLE_ROOT/replay-blocks}"
JT_LOG="${JT_LOG:-/tmp/jt_dump.log}"
HERE="$(cd "$(dirname "$0")" && pwd)"

TO=""; FROM=""; DUMP_TO=""; ADDR=""; CONTRACT=""; STATEDELTA=1
RESET=0; RESET_FULL=0; REF="${REF:-127.0.0.1:50051}"; BLOCKS=""; XMX="10g"
STOP_AT=""; REFETCH=0; FETCH_FROM=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to) TO="$2"; shift 2;;
    --from) FROM="$2"; shift 2;;
    --fetch-from) FETCH_FROM="$2"; shift 2;;
    --dump-to) DUMP_TO="$2"; shift 2;;
    --addr) ADDR="$2"; shift 2;;
    --contract) CONTRACT="$2"; shift 2;;
    --no-statedelta) STATEDELTA=0; shift;;
    --reset) RESET=1; shift;;
    --reset-full) RESET=1; RESET_FULL=1; shift;;
    --ref) REF="$2"; shift 2;;
    --blocks) BLOCKS="$2"; shift 2;;
    --blocks-dir) BLOCKS_DIR="$2"; shift 2;;
    --log) JT_LOG="$2"; shift 2;;
    --xmx) XMX="$2"; shift 2;;
    --stop-at) STOP_AT="$2"; shift 2;;
    --refetch) REFETCH=1; shift;;
    -h|--help) sed -n '2,57p' "$0"; exit 0;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

[[ -n "$TO" ]] || { echo "ERROR: --to <block> required" >&2; exit 1; }
REF_HOST="${REF%%:*}"; REF_PORT="${REF##*:}"
[[ -z "$STOP_AT" ]] && STOP_AT="$TO"
mkdir -p "$BLOCKS_DIR"

for f in "$JAR" "$JDK8/bin/java" "$CONF"; do
  [[ -e "$f" ]] || { echo "ERROR: missing $f" >&2; exit 1; }
done

# refuse if a replay JVM is alive
if pgrep -f 'org.tron.program.OracleReplay' >/dev/null 2>&1; then
  echo "ERROR: an OracleReplay JVM is already running. Stop it first." >&2; exit 1
fi

# ---- 1. reset (optional) ----------------------------------------------------
if [[ "$RESET" -eq 1 ]]; then
  if [[ "$RESET_FULL" -eq 1 ]]; then
    "$HERE/reset_replay.sh" --pristine "$PRISTINE" --replay "$REPLAY_DIR" --full
  else
    "$HERE/reset_replay.sh" --pristine "$PRISTINE" --replay "$REPLAY_DIR"
  fi
fi

[[ -d "$REPLAY_DIR/database" ]] || { echo "ERROR: $REPLAY_DIR/database missing; run with --reset" >&2; exit 1; }

# ---- determine the FETCH start (= DB head + 1, so the file LINKS) -----------
# The block file MUST begin at (current DB head + 1) or pushBlock throws
# UnLinkedBlock. This is INDEPENDENT of the DUMP window (--from/JT_FROM, which
# only controls which blocks emit JT lines). The harness skips any block <= its
# head, so starting the file at-or-below head is safe (over-fetch low is fine).
# After --reset the DB head == the pristine head, so we fetch from
# PRISTINE_HEAD+1. If you RESUME without --reset (DB already advanced), pass
# --fetch-from <currentHead+1> (or just --reset, which is ~5s).
PRISTINE_HEAD="${PRISTINE_HEAD:?set PRISTINE_HEAD to the head block of your snapshot (or pass --fetch-from)}"
FETCH_FROM="${FETCH_FROM:-$((PRISTINE_HEAD + 1))}"

# ---- 2. fetch (once) --------------------------------------------------------
if [[ -z "$BLOCKS" ]]; then
  BLOCKS="$BLOCKS_DIR/blocks_${FETCH_FROM}-${TO}.blocks"
fi
need_fetch=1
if [[ "$REFETCH" -eq 0 && -s "$BLOCKS" ]]; then
  echo "[replay-offline] reusing existing block file: $BLOCKS"
  need_fetch=0
fi
if [[ "$need_fetch" -eq 1 ]]; then
  echo "[replay-offline] fetching blocks [$FETCH_FROM, $TO] from $REF -> $BLOCKS"
  "$JDK8/bin/java" -cp "$JAR" org.tron.program.OracleFetch \
    "$REF_HOST" "$REF_PORT" "$FETCH_FROM" "$TO" "$BLOCKS" || {
      echo "ERROR: fetch failed" >&2; exit 1; }
fi

# ---- 3. replay OFFLINE ------------------------------------------------------
export JT_DUMP=1
[[ -n "$FROM" ]] && export JT_FROM="$FROM" || export JT_FROM="$FETCH_FROM"
[[ -n "$DUMP_TO" ]] && export JT_TO="$DUMP_TO" || export JT_TO="$TO"
[[ -n "$ADDR" ]] && export JT_ADDR="$ADDR"
[[ -n "$CONTRACT" ]] && export JT_CONTRACT="$CONTRACT"
export JT_STATEDELTA="$STATEDELTA"
export JAVA_HOME="$JDK8"

echo "[replay-offline] JT_DUMP=1 JT_FROM=$JT_FROM JT_TO=$JT_TO "\
"JT_ADDR=${JT_ADDR:-(none)} JT_CONTRACT=${JT_CONTRACT:-(none)} JT_STATEDELTA=$JT_STATEDELTA"
echo "[replay-offline] dump log: $JT_LOG   replay-dir: $REPLAY_DIR   xmx: $XMX"
echo "[replay-offline] applying $BLOCKS offline (no p2p) ..."

: > "$JT_LOG"
"$JDK8/bin/java" -Xmx"$XMX" -XX:+UseG1GC -cp "$JAR" \
  org.tron.program.OracleReplay -c "$CONF" -d "$REPLAY_DIR" \
  --blocks "$BLOCKS" --stop-at "$STOP_AT" >> "$JT_LOG" 2>&1
rc=$?

echo "[replay-offline] replay exited rc=$rc"
grep '\[OracleReplay\] DONE' "$JT_LOG" 2>/dev/null | tail -1
echo "[replay-offline] JT dump lines: $(grep -c '^JT ' "$JT_LOG" 2>/dev/null || echo 0)"
echo "[replay-offline] dump log: $JT_LOG"
