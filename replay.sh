#!/usr/bin/env bash
#
# replay.sh -- [SUPERSEDED -- use replay_offline.sh] live-p2p snapshot replay.
#
# *** SUPERSEDED by replay_offline.sh. *** This script syncs the replay node
# LIVE from a peer, which STALLS under CPU contention (java-tron's apply falls
# behind the peer keepalive and the peer drops it with reason TIME_OUT). The
# offline flow (replay_offline.sh: pre-fetch blocks once, apply with no peers)
# is deterministic and contention-proof -- prefer it. This is kept only for
# reference / the rare case you want a live-syncing node.
#
# It (optionally) resets the writable replay DB from the READ-ONLY pristine
# snapshot, then launches FullNode.jar with JT_DUMP gating so only the target
# range (and optional account) is dumped. The node syncs forward from its
# configured peer(s); poll the head and stop once past the target.
#
# SETUP (export these, or pass the matching flags). See README "Setup".
#   JT_REPO JDK8 ORACLE_ROOT PRISTINE REPLAY_DIR CONF
#
# USAGE
#   replay.sh --to <TARGET_BLOCK> [options]
#     --to N            sync until head >= N, then stop the node (required unless --no-stop)
#     --from N          JT_FROM: only dump blocks >= N         (default: snapshot head)
#     --dump-to N       JT_TO:   only dump blocks <= N         (default: --to)
#     --addr HEX        JT_ADDR: gate windowed-average + account-delta dumps to this
#                       41-prefixed hex account
#     --refresh         wipe the replay DB and re-copy from the pristine snapshot first
#     --no-stop         run indefinitely (don't auto-stop at --to); Ctrl-C to end
#     --xmx N           JVM heap (default 16g)
#     --replay-dir D    writable replay dir   (default $REPLAY_DIR)
#     --log F           dump log path         (default $JT_LOG or /tmp/jt_dump.log)
#
# OUTPUT
#   All node stderr (incl. the JT dump lines) -> the dump log. Grep '^JT ' for dumps.
#   The PID is written to <replay-dir>.pid so you can stop it manually.
set -uo pipefail

# ---- paths (override via env) ----------------------------------------------
JT_REPO="${JT_REPO:?set JT_REPO to your instrumented java-tron checkout}"
JAR="${JAR:-$JT_REPO/framework/build/libs/FullNode.jar}"
JDK8="${JDK8:?set JDK8 to your JDK 8 home}"
ORACLE_ROOT="${ORACLE_ROOT:-./oracle-work}"
PRISTINE="${PRISTINE:-$ORACLE_ROOT/LiteFullNode_output-directory}"
REPLAY_DIR="${REPLAY_DIR:-$ORACLE_ROOT/replay}"
CONF="${CONF:-$ORACLE_ROOT/replay.conf}"
JT_LOG="${JT_LOG:-/tmp/jt_dump.log}"
HTTP_PORT="${HTTP_PORT:-18190}"

# ---- args ------------------------------------------------------------------
TO=""; FROM=""; DUMP_TO=""; ADDR=""; REFRESH=0; NO_STOP=0; XMX="16g"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to) TO="$2"; shift 2;;
    --from) FROM="$2"; shift 2;;
    --dump-to) DUMP_TO="$2"; shift 2;;
    --addr) ADDR="$2"; shift 2;;
    --refresh) REFRESH=1; shift;;
    --no-stop) NO_STOP=1; shift;;
    --xmx) XMX="$2"; shift 2;;
    --replay-dir) REPLAY_DIR="$2"; shift 2;;
    --log) JT_LOG="$2"; shift 2;;
    -h|--help) sed -n '2,40p' "$0"; exit 0;;
    *) echo "unknown arg: $1" >&2; exit 1;;
  esac
done

if [[ -z "$TO" && "$NO_STOP" -eq 0 ]]; then
  echo "ERROR: --to <block> is required (or pass --no-stop)" >&2; exit 1
fi
[[ -z "$DUMP_TO" && -n "$TO" ]] && DUMP_TO="$TO"
[[ -z "$DUMP_TO" ]] && DUMP_TO=999999999

for f in "$JAR" "$JDK8/bin/java" "$CONF" "$PRISTINE/database"; do
  [[ -e "$f" ]] || { echo "ERROR: missing $f" >&2; exit 1; }
done

# ---- refresh replay DB from pristine ---------------------------------------
if [[ "$REFRESH" -eq 1 ]]; then
  echo "[replay] refreshing $REPLAY_DIR from pristine $PRISTINE ..."
  if [[ -f "$REPLAY_DIR.pid" ]] && kill -0 "$(cat "$REPLAY_DIR.pid")" 2>/dev/null; then
    echo "ERROR: a replay is already running (pid $(cat "$REPLAY_DIR.pid")). Stop it first." >&2
    exit 1
  fi
  rm -rf "$REPLAY_DIR"
  mkdir -p "$REPLAY_DIR"
  cp -a "$PRISTINE/database" "$REPLAY_DIR/database"
  echo "[replay] refresh done."
fi

if [[ ! -d "$REPLAY_DIR/database" ]]; then
  echo "ERROR: $REPLAY_DIR/database missing. Run with --refresh first." >&2
  exit 1
fi

# ---- JT_DUMP env -----------------------------------------------------------
export JT_DUMP=1
[[ -n "$FROM" ]] && export JT_FROM="$FROM"
export JT_TO="$DUMP_TO"
[[ -n "$ADDR" ]] && export JT_ADDR="$ADDR"
export JAVA_HOME="$JDK8"

echo "[replay] JT_DUMP=1 JT_FROM=${JT_FROM:-0} JT_TO=$JT_TO JT_ADDR=${JT_ADDR:-(none)}"
echo "[replay] dump log: $JT_LOG"
echo "[replay] conf: $CONF  replay-dir: $REPLAY_DIR  xmx: $XMX"

# ---- launch ----------------------------------------------------------------
cd "$REPLAY_DIR" || exit 1
: > "$JT_LOG"
"$JDK8/bin/java" -Xmx"$XMX" -XX:+UseG1GC \
  -jar "$JAR" -c "$CONF" -d "$REPLAY_DIR" \
  >> "$JT_LOG" 2>&1 &
PID=$!
echo "$PID" > "$REPLAY_DIR.pid"
echo "[replay] launched FullNode pid=$PID (pidfile $REPLAY_DIR.pid)"

stop_node() {
  echo "[replay] stopping pid $PID ..."
  kill "$PID" 2>/dev/null
  for _ in $(seq 1 30); do kill -0 "$PID" 2>/dev/null || break; sleep 1; done
  kill -9 "$PID" 2>/dev/null
  rm -f "$REPLAY_DIR.pid"
}
trap 'stop_node; exit 130' INT TERM

if [[ "$NO_STOP" -eq 1 ]]; then
  echo "[replay] --no-stop: running until you Ctrl-C. Tail: tail -f $JT_LOG | grep '^JT '"
  wait "$PID"; exit 0
fi

# ---- poll head, stop once >= TO --------------------------------------------
echo "[replay] waiting for head >= $TO (polling http://127.0.0.1:$HTTP_PORT) ..."
head=0
while kill -0 "$PID" 2>/dev/null; do
  sleep 10
  h=$(curl -s -X POST "http://127.0.0.1:$HTTP_PORT/wallet/getnowblock" 2>/dev/null \
        | grep -o '"number":[0-9]*' | head -1 | grep -o '[0-9]*')
  if [[ -n "$h" ]]; then
    head="$h"
    njt=$(grep -c '^JT ' "$JT_LOG" 2>/dev/null || echo 0)
    echo "[replay] head=$head (target $TO)  JT-lines=$njt"
    if [[ "$head" -ge "$TO" ]]; then
      echo "[replay] reached target $TO. stopping."
      stop_node
      break
    fi
  else
    b=$(grep '^JT BLOCK ' "$JT_LOG" 2>/dev/null | tail -1 | awk '{print $3}')
    [[ -n "$b" ]] && echo "[replay] (http not ready) last JT BLOCK=$b"
  fi
done

echo "[replay] done. dump log: $JT_LOG  (head=$head)"
echo "[replay] JT dump lines: $(grep -c '^JT ' "$JT_LOG" 2>/dev/null || echo 0)"
