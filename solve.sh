#!/usr/bin/env bash
#
# solve.sh -- one-command "there's a divergence somewhere in blocks X..Y" ->
# "tx T, class C, field/slot S: java=A, ours=B" for the java-tron-oracle.
#
# It:
#   1. ensures a java oracle dump exists for [LO, HI] (runs the OFFLINE replay
#      if the dump log doesn't already cover the range), then
#   2. runs jtdiff.py to find the FIRST tx where ANY field diverges from java,
#      classified (energy/bandwidth/balance/storage/dynprop/contractRet), printing
#      java's full internal breakdown + state-delta for that tx.
#
# Two diff modes:
#   * FEE mode (default): diff the node-under-test's trace (fees/energy/net/logfp)
#     vs java receipts (ground truth). Needs the node's per-tx trace log.
#   * STATE mode (--diag-data-dir DIR): diff java's per-tx final account/storage/
#     dynprop against the node-under-test's COMMITTED state read read-only via an
#     external "diag" command at a STOPPED data-dir. Needs no trace log.
#
# SETUP: see replay_offline.sh / README for JT_REPO, JDK8, ORACLE_ROOT, etc.
#   JTDIFF_OURS    default path to the node-under-test trace log
#   JTDIFF_JAVA    default path to the java oracle dump (default /tmp/jt_dump.log)
#   JT_REF_HTTP    reference node HTTP for receipts (e.g. http://REF_HOST:8090)
#
# USAGE
#   solve.sh <LO> <HI> [options]
#     --feetrace F        node-under-test trace log (default $JTDIFF_OURS)
#     --dump F            java oracle dump log (default /tmp/jt_dump.log)
#     --reset             reset replay DB from pristine before replaying
#     --no-replay         do NOT (re)run the replay; use the existing --dump as-is
#     --ref URL           reference node HTTP for receipts (default $JT_REF_HTTP)
#     --no-rpc            FEE mode without receipts (oracle-derived fees)
#     --diag-data-dir DIR STATE mode: diff vs committed state at DIR
#     --class C1,C2       restrict STATE diff to classes (storage,balance,dynprop)
#     --tx TXID           skip the diff; deep-dive ONE tx (full java state-delta)
#     --contract HEX      pass JT_CONTRACT to the replay (focus sstore dumps)
#     --addr HEX          pass JT_ADDR to the replay (focus windowed-avg dumps)
#
# EXAMPLES
#   # find the first fee divergence in a range:
#   solve.sh 83317790 83317800 --feetrace our_trace.log --reset
#
#   # deep-dive one tx's full state-delta (storage cascade), focused on a contract:
#   solve.sh 83327780 83327795 --tx <TXID> --contract 41<contract-hex>
#
#   # state diff vs committed DB (node under test stopped):
#   solve.sh 83327780 83327795 --diag-data-dir /path/to/data --class storage,balance
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DUMP="${JTDIFF_JAVA:-/tmp/jt_dump.log}"
FEETRACE="${JTDIFF_OURS:-}"
RESET=0; NO_REPLAY=0; REF="${JT_REF_HTTP:-http://127.0.0.1:8090}"; NO_RPC=0
DIAG_DIR=""; CLASSES=""; TX=""; CONTRACT=""; ADDR=""

LO=""; HI=""
posn=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --feetrace) FEETRACE="$2"; shift 2;;
    --dump) DUMP="$2"; shift 2;;
    --reset) RESET=1; shift;;
    --no-replay) NO_REPLAY=1; shift;;
    --ref) REF="$2"; shift 2;;
    --no-rpc) NO_RPC=1; shift;;
    --diag-data-dir) DIAG_DIR="$2"; shift 2;;
    --class) CLASSES="$2"; shift 2;;
    --tx) TX="$2"; shift 2;;
    --contract) CONTRACT="$2"; shift 2;;
    --addr) ADDR="$2"; shift 2;;
    -h|--help) sed -n '2,45p' "$0"; exit 0;;
    -*) echo "unknown arg: $1" >&2; exit 1;;
    *) if [[ $posn -eq 0 ]]; then LO="$1"; posn=1; elif [[ $posn -eq 1 ]]; then HI="$1"; posn=2; fi; shift;;
  esac
done
[[ -n "$LO" && -n "$HI" ]] || { echo "ERROR: need <LO> <HI>" >&2; sed -n '2,12p' "$0"; exit 1; }

# ---- 1. ensure the java dump covers [LO,HI] --------------------------------
have_range() {
  # true if the dump log contains a JT line in [LO,HI]
  [[ -s "$DUMP" ]] || return 1
  grep -qE "^JT blk=$LO " "$DUMP" 2>/dev/null || \
  awk -v lo="$LO" -v hi="$HI" '
    /^JT blk=/ { n=$0; sub(/^JT blk=/,"",n); sub(/ .*/,"",n);
                 if (n+0>=lo && n+0<=hi) { found=1; exit } }
    END { exit (found?0:1) }' "$DUMP"
}

if [[ "$NO_REPLAY" -eq 0 ]]; then
  if have_range; then
    echo "[solve] java dump $DUMP already covers ~[$LO,$HI]; skipping replay (use --no-replay to force-skip, or delete the log to force replay)."
  else
    echo "[solve] running OFFLINE replay to produce java dump for [$LO,$HI] ..."
    args=(--to "$HI" --from "$LO" --dump-to "$HI" --log "$DUMP")
    [[ "$RESET" -eq 1 ]] && args+=(--reset)
    [[ -n "$CONTRACT" ]] && args+=(--contract "$CONTRACT")
    [[ -n "$ADDR" ]] && args+=(--addr "$ADDR")
    "$HERE/replay_offline.sh" "${args[@]}"
  fi
else
  echo "[solve] --no-replay: using existing dump $DUMP"
fi

# ---- 2. run the diff --------------------------------------------------------
DIFF_ARGS=("$LO" "$HI")
[[ -n "$FEETRACE" ]] && DIFF_ARGS+=("$FEETRACE")
[[ -n "$FEETRACE" ]] && DIFF_ARGS+=("$DUMP")
[[ -z "$FEETRACE" ]] && DIFF_ARGS+=("/dev/null" "$DUMP")
[[ -n "$TX" ]] && DIFF_ARGS+=(--tx "$TX")
[[ -n "$DIAG_DIR" ]] && DIFF_ARGS+=(--diag-data-dir "$DIAG_DIR")
[[ -n "$CLASSES" ]] && DIFF_ARGS+=(--class "$CLASSES")
[[ "$NO_RPC" -eq 1 ]] && DIFF_ARGS+=(--no-rpc)
DIFF_ARGS+=(--rpc "$REF")

echo "[solve] jtdiff.py ${DIFF_ARGS[*]}"
exec python3 "$HERE/jtdiff.py" "${DIFF_ARGS[@]}"
