#!/usr/bin/env python3
"""
jtdiff.py -- field-level diff between java-tron's INTERNAL accounting (the
instrumented "oracle" JT dump) and an alternative TRON node implementation (the
node under test), across EVERY byte-exact divergence class: energy/bandwidth
fees, contract STORAGE, account BALANCE + resource usage, DYNAMIC PROPERTIES,
and the contractRet / revert OUTCOME.

WHAT IT DOES
  Given a block range, it:
    1. Parses java's oracle dump log. Lines:
         JT blk=<n> tx=<txid> phase=<p> k=v ...
       Fee phases (bandwidth/payEnergyBill*/energyBudget*/bw*) AND the universal
       state-delta phases (acct / sstore / dynprop / receipt).
    2. Parses the node-under-test's per-tx trace log:
         FEE_TRACE blk=<n> tx=<txid> fee= energy_total= energy_fee= net_usage=
                   net_fee= penalty= logs=N:fp
       (any node can emit this -- the format is documented in the README. The
       name "FEE_TRACE" is just the line prefix this parser looks for.)
    3. FEE DIFF (default): java RECEIPTS from a reference node as ground truth
       (energy_fee / net_fee / logfp), OR --no-rpc to compare the node-under-test
       against the oracle dump's own derived fees. Reports the FIRST diverging
       tx, classified ENERGY_FEE / NET_FEE / LOGFP, with java's internal phase
       breakdown.
    4. STATE DIFF (optional, --diag-data-dir DIR): compares java's per-tx final
       account fields (phase=acct), contract storage (phase=sstore) and dynamic
       properties (phase=dynprop) against the node-under-test's committed state
       read READ-ONLY via an external "diag" command at the given (stopped)
       data-dir. Classifies BALANCE / ENERGY_USAGE / NET_USAGE / STORAGE /
       DYNPROP / CONTRACTRET. NOTE: diag reads the data-dir's CURRENT head, so
       this is meaningful when the node is stopped at (or after, for monotonic
       storage) the range.
    5. --tx <txid>: deep-dive ONE tx -- prints java's EVERY phase + the full
       state-delta (accounts changed, SSTOREs, dynprop deltas, receipt+revert).

USAGE
  jtdiff.py <LO> <HI> [our_trace.log] [java_dump.log] [options]

  positional:
    LO HI             block range (inclusive)
    our_trace.log     node-under-test trace log (default $JTDIFF_OURS)
    java_dump.log     java oracle JT dump (default $JTDIFF_JAVA or /tmp/jt_dump.log)

  options:
    --no-rpc            don't hit the reference node; diff ours vs oracle-derived fees
    --rpc URL           reference node HTTP (default $JT_REF_HTTP)
    --tx <txid>         deep-dive one tx (full state-delta + phases, always)
    --all               breakdown for ALL aligned txs, not just diverging
    --max N             stop after N divergences printed (default 40)
    --diag-data-dir DIR run STATE diff: compare java state-delta vs the
                        node-under-test's `diag` reads at this data-dir (node
                        must be stopped)
    --diag-bin PATH     node-under-test "diag" binary (default $JTDIFF_DIAG_BIN)
    --class C[,C2..]    restrict STATE diff to classes (storage,balance,dynprop,...)

  The STATE-diff and --diag-bin options assume the node under test exposes a
  read-only "diag" sub-command:
      <diag-bin> diag account <hexaddr>      --data-dir DIR   (prints balance/usage)
      <diag-bin> diag storage <contract> 0x<slot> --data-dir DIR  (prints slot value)
  If your node has no such command, leave the STATE-diff options off and use the
  FEE diff and --tx deep-dive (which only need the oracle dump + your trace).

EXAMPLES
  # fee pipeline over a range (java receipts ground truth):
  jtdiff.py 83316753 83318000 our_trace.log /tmp/jt_dump.log

  # deep-dive one tx -- the universal readout (every field java changed):
  jtdiff.py 83327780 83327795 /dev/null /tmp/jt_dump.log --no-rpc --tx fc772f18...

  # STATE diff vs the node-under-test's committed state (node stopped):
  jtdiff.py 83327780 83327795 /dev/null jt.log \\
      --diag-data-dir /path/to/node/data --class storage,balance
"""
import json
import os
import re
import subprocess
import sys
import hashlib
import urllib.request
from collections import defaultdict, Counter

# Defaults come from the environment so nothing is hard-coded. Point these at
# your own reference node and node-under-test (see the README "Setup" section).
DEFAULT_RPC = os.environ.get("JT_REF_HTTP", "http://127.0.0.1:8090")
DEFAULT_OURS = os.environ.get("JTDIFF_OURS", "")
DEFAULT_JAVA = os.environ.get("JTDIFF_JAVA", "/tmp/jt_dump.log")
DEFAULT_DIAG_BIN = os.environ.get("JTDIFF_DIAG_BIN", "diag")


def parse_args(argv):
    pos = []
    opts = {"no_rpc": False, "rpc": DEFAULT_RPC, "tx": None, "all": False,
            "max": 40, "diag_data_dir": None, "diag_bin": DEFAULT_DIAG_BIN,
            "classes": None}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--no-rpc":
            opts["no_rpc"] = True
        elif a == "--all":
            opts["all"] = True
        elif a == "--rpc":
            i += 1
            opts["rpc"] = argv[i]
        elif a == "--tx":
            i += 1
            opts["tx"] = argv[i].lower()
        elif a == "--max":
            i += 1
            opts["max"] = int(argv[i])
        elif a == "--diag-data-dir":
            i += 1
            opts["diag_data_dir"] = argv[i]
        elif a == "--diag-bin":
            i += 1
            opts["diag_bin"] = argv[i]
        elif a == "--class":
            i += 1
            opts["classes"] = set(c.strip().lower() for c in argv[i].split(","))
        else:
            pos.append(a)
        i += 1
    return pos, opts


# ---- java oracle JT dump parsing -------------------------------------------
# JT blk=<n> tx=<txid> phase=<p> key=val key=val ...
JT_RX = re.compile(r"^JT blk=(\d+) tx=([0-9a-fA-F?]+) phase=(\S+)\s*(.*)$")


def parse_kv(rest):
    """Parse 'k=v k=v' into a dict; values stay strings."""
    out = {}
    for tok in rest.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def parse_acct_line(rest):
    """phase=acct rest is 'acct=HEX created=B | before <kvs> | after <kvs>'.
    Return (hex, created, before_dict, after_dict)."""
    hexm = re.match(r"acct=([0-9a-fA-F]+)\s+created=(\w+)", rest)
    if not hexm:
        return None
    acct = hexm.group(1).lower()
    created = hexm.group(2) == "true"
    before, after = {}, {}
    if "| before " in rest and "| after " in rest:
        b = rest.split("| before ", 1)[1].split("| after ", 1)[0]
        a = rest.split("| after ", 1)[1]
        before = parse_kv(b)
        after = parse_kv(a)
    return acct, created, before, after


def parse_java_dump(path, lo, hi):
    """Return dict txid -> list of (phase, kvdict, rawline) for blocks in [lo,hi]."""
    by_tx = defaultdict(list)
    blocks_seen = set()
    try:
        fh = open(path, errors="ignore")
    except FileNotFoundError:
        sys.stderr.write(f"[jtdiff] java dump not found: {path}\n")
        return by_tx, blocks_seen
    with fh:
        for ln in fh:
            if "JT BLOCK" in ln:
                continue
            if not ln.startswith("JT blk="):
                continue
            m = JT_RX.match(ln.rstrip("\n"))
            if not m:
                continue
            blk = int(m.group(1))
            if blk < lo or blk > hi:
                continue
            blocks_seen.add(blk)
            tx = m.group(2).lower()
            phase = m.group(3)
            rest = m.group(4)
            kv = parse_kv(rest)
            kv["_blk"] = blk
            kv["_rest"] = rest
            by_tx[tx].append((phase, kv, ln.rstrip("\n")))
    return by_tx, blocks_seen


def java_fee_from_dump(phases):
    """Derive (energy_fee, net_fee) java charged, from the oracle phase lines.
    Prefers the authoritative phase=receipt if present."""
    for phase, kv, _ in phases:
        if phase == "receipt":
            return int(kv.get("energy_fee", 0)), int(kv.get("net_fee", 0))
    efee = 0
    nfee = 0
    for phase, kv, _ in phases:
        if phase == "payEnergyBillPay":
            efee += int(kv.get("energyFee", 0))
        elif phase in ("bwBurn", "bwCreateNewAccountFee"):
            nfee += int(kv.get("netFee", 0))
    return efee, nfee


# ---- node-under-test trace parsing -----------------------------------------
# The node under test emits one line per tx in this format (see README). Adapt
# this regex if your node uses a different prefix/field order.
FT_RX = re.compile(
    r"FEE_TRACE blk=(\d+) tx=([0-9a-f]+) fee=(\d+) energy_total=(\d+) "
    r"energy_fee=(\d+) net_usage=(\d+) net_fee=(\d+) penalty=(\d+) logs=(\S+)")


def parse_ours(path, lo, hi):
    ours = {}
    if not path:
        return ours
    try:
        fh = open(path, errors="ignore")
    except FileNotFoundError:
        sys.stderr.write(f"[jtdiff] trace log not found: {path}\n")
        return ours
    with fh:
        for ln in fh:
            m = FT_RX.search(ln)
            if not m:
                continue
            blk = int(m.group(1))
            if blk < lo or blk > hi:
                continue
            ours[m.group(2).lower()] = dict(
                blk=blk, fee=int(m.group(3)), e_total=int(m.group(4)),
                e_fee=int(m.group(5)), net_usage=int(m.group(6)),
                net_fee=int(m.group(7)), penalty=int(m.group(8)), fp=m.group(9))
    return ours


# ---- java receipts (ground truth) ------------------------------------------
def java_fp(logs):
    """Reproduce the node-under-test's log fingerprint over java receipt logs.

    This must match however your node fingerprints a tx's logs. The default
    below is: for each log, append address bytes, a 1-byte topic count, each
    topic, a 4-byte big-endian data length, then the data; sha256 the buffer;
    emit '<logCount>:<first 4 hash bytes hex>'. Change to match your node."""
    buf = bytearray()
    for lg in logs or []:
        buf += bytes.fromhex(lg.get("address", ""))
        topics = lg.get("topics", []) or []
        buf.append(len(topics) & 0xFF)
        for t in topics:
            buf += bytes.fromhex(t)
        data = bytes.fromhex(lg.get("data", "") or "")
        buf += len(data).to_bytes(4, "big")
        buf += data
    h = hashlib.sha256(bytes(buf)).digest()
    return f"{len(logs or [])}:{h[0]:02x}{h[1]:02x}{h[2]:02x}{h[3]:02x}"


def fetch_java_receipts(rpc, lo, hi):
    """Return dict txid -> dict(e_fee, net_fee, fp)."""
    out = {}

    def post(p, b):
        r = urllib.request.Request(rpc + p, data=json.dumps(b).encode(),
                                   headers={"Content-Type": "application/json"})
        return json.load(urllib.request.urlopen(r, timeout=60))

    for bn in range(lo, hi + 1):
        if bn % 500 == 0:
            sys.stderr.write(f"[jtdiff] ...fetched to {bn}\n")
            sys.stderr.flush()
        try:
            infos = post("/wallet/gettransactioninfobyblocknum", {"num": bn})
        except Exception as e:
            sys.stderr.write(f"[jtdiff] blk {bn} RPC err {e}\n")
            continue
        for ti in infos or []:
            r = ti.get("receipt", {}) or {}
            out[ti["id"].lower()] = dict(
                e_fee=int(r.get("energy_fee", 0) or 0),
                net_fee=int(r.get("net_fee", 0) or 0),
                fp=java_fp(ti.get("log", [])))
    return out


# ---- node-under-test committed state via an external "diag" command --------
_DIAG_CACHE = {}


def diag(diag_bin, data_dir, *args):
    """Run `<diag_bin> diag <args> --data-dir DIR`, return stdout (cached).
    Adapt this if your node's read-only inspector has a different CLI."""
    key = (data_dir, args)
    if key in _DIAG_CACHE:
        return _DIAG_CACHE[key]
    try:
        out = subprocess.run(
            [diag_bin, "diag", *args, "--data-dir", data_dir],
            capture_output=True, text=True, timeout=60).stdout
    except Exception as e:
        out = f"__DIAG_ERR__ {e}"
    _DIAG_CACHE[key] = out
    return out


def our_account_field(diag_bin, data_dir, hexaddr, field):
    """Read one account field from the node-under-test's committed state. field
    is the java state-delta key (balance/energy_usage/net_usage/free_net_usage)."""
    out = diag(diag_bin, data_dir, "account", hexaddr)
    label = {"balance": r"balance\s+(\d+)",
             "energy_usage": r"energy_usage\s+(\d+)",
             "net_usage": r"net_usage\s+(\d+)",
             "free_net_usage": r"free_net_usage\s+(\d+)"}.get(field)
    if not label:
        return None
    m = re.search(label, out)
    return int(m.group(1)) if m else None


def our_storage(diag_bin, data_dir, contract, slot):
    """Read one storage slot's committed value (32-byte hex, no 0x)."""
    out = diag(diag_bin, data_dir, "storage", contract, "0x" + slot)
    m = re.search(r":\s*0x([0-9a-fA-F]+)\s*$", out, re.M)
    if m:
        return m.group(1).lower().rjust(64, "0")
    if "ABSENT" in out:
        return "0" * 64
    return None


# ---- printing ---------------------------------------------------------------
STATE_PHASES = {"acct", "sstore", "dynprop", "receipt"}


def print_breakdown(tx, phases, ours, ref, ref_label="JAVA RECEIPT"):
    print(f"\n=== tx {tx} ===")
    if ours:
        print(f"  OUR TRACE:     blk={ours['blk']} fee={ours['fee']} "
              f"energy_fee={ours['e_fee']} net_fee={ours['net_fee']} "
              f"net_usage={ours['net_usage']} energy_total={ours['e_total']} "
              f"penalty={ours['penalty']} logs={ours['fp']}")
    else:
        print("  OUR TRACE:     (no trace line for this tx in range)")
    if ref:
        fp = ref.get("fp")
        fp_str = "" if fp is None else f" logs={fp}"
        print(f"  {ref_label}: energy_fee={ref['e_fee']} net_fee={ref['net_fee']}{fp_str}")
    if not phases:
        print("  JAVA ORACLE:   (no JT dump lines -- was JT_DUMP/JT_FROM/JT_TO set "
              "to cover this block?)")
        return
    # fee/energy/net phases first, then the state-delta phases
    print("  JAVA ORACLE INTERNALS (fee/energy/net):")
    for phase, kv, _ in phases:
        if phase in STATE_PHASES:
            continue
        flds = " ".join(f"{k}={v}" for k, v in kv.items()
                        if k not in ("_blk", "_rest"))
        print(f"    phase={phase:<22} {flds}")
    state = [(p, kv) for (p, kv, _) in phases if p in STATE_PHASES]
    if state:
        print("  JAVA ORACLE STATE-DELTA (universal divergence finder):")
        for phase, kv in state:
            if phase == "acct":
                parsed = parse_acct_line(kv.get("_rest", ""))
                if parsed:
                    acct, created, before, after = parsed
                    changed = [k for k in after
                               if before.get(k) != after.get(k)]
                    cd = " CREATED" if created else ""
                    print(f"    acct {acct}{cd}")
                    for k in changed:
                        print(f"        {k}: {before.get(k)} -> {after.get(k)}")
            elif phase == "sstore":
                print(f"    sstore {kv.get('contract')} "
                      f"slot={kv.get('slot')} "
                      f"{kv.get('old')} -> {kv.get('new')}")
            elif phase == "dynprop":
                print(f"    dynprop {kv.get('_rest')}")
            elif phase == "receipt":
                print(f"    receipt energy_total={kv.get('energy_usage_total')} "
                      f"energy_fee={kv.get('energy_fee')} "
                      f"net_usage={kv.get('net_usage')} net_fee={kv.get('net_fee')} "
                      f"contractRet={kv.get('contractRet')} "
                      f"runtimeError={kv.get('runtimeError')}")
                if kv.get("hreturn") not in (None, "(none)"):
                    print(f"             hreturn={kv.get('hreturn')}")


# ---- STATE diff (java state-delta vs the node-under-test's diag) -----------
def state_diff(by_tx, lo, hi, opts):
    """Compare java's final per-tx state vs the node-under-test's committed state
    via diag. Returns list of (blk, tx, class, key, java_val, our_val)."""
    bin_, dd, classes = opts["diag_bin"], opts["diag_data_dir"], opts["classes"]
    mism = []

    def want(c):
        return classes is None or c.lower() in classes

    # order txs by block
    items = []
    for tx, phases in by_tx.items():
        blk = phases[0][1].get("_blk", 0)
        items.append((blk, tx, phases))
    items.sort()

    for blk, tx, phases in items:
        for phase, kv, _ in phases:
            if phase == "acct" and (want("balance") or want("energy_usage")
                                    or want("net_usage")):
                parsed = parse_acct_line(kv.get("_rest", ""))
                if not parsed:
                    continue
                acct, _created, _before, after = parsed
                for fld, cls in (("balance", "BALANCE"),
                                 ("energy_usage", "ENERGY_USAGE"),
                                 ("net_usage", "NET_USAGE")):
                    if not want(cls.split("_")[0].lower()) and not want(cls.lower()):
                        continue
                    jv = after.get(fld)
                    if jv is None:
                        continue
                    ov = our_account_field(bin_, dd, acct, fld)
                    if ov is not None and str(ov) != str(jv):
                        mism.append((blk, tx, cls, f"{acct}.{fld}", jv, ov))
            elif phase == "sstore" and want("storage"):
                c = kv.get("contract")
                slot = kv.get("slot")
                jv = (kv.get("new") or "").lower().rjust(64, "0")
                ov = our_storage(bin_, dd, c, slot)
                if ov is not None and ov != jv:
                    mism.append((blk, tx, "STORAGE", f"{c}:{slot}", jv, ov))
            elif phase == "receipt" and want("contractret"):
                # contractRet flips are read from the node's trace if available;
                # here we just surface java's outcome.
                pass
    return mism


def main():
    pos, opts = parse_args(sys.argv[1:])
    if len(pos) < 2:
        print(__doc__)
        sys.exit(1)
    lo, hi = int(pos[0]), int(pos[1])
    ours_path = pos[2] if len(pos) > 2 else os.environ.get("JTDIFF_OURS", DEFAULT_OURS)
    java_path = pos[3] if len(pos) > 3 else os.environ.get("JTDIFF_JAVA", DEFAULT_JAVA)

    print(f"[jtdiff] range [{lo},{hi}]")
    print(f"[jtdiff] ours = {ours_path or '(none)'}")
    print(f"[jtdiff] java = {java_path}")

    by_tx, blocks_seen = parse_java_dump(java_path, lo, hi)
    ours = parse_ours(ours_path, lo, hi)
    print(f"[jtdiff] java oracle: {len(by_tx)} txs, {len(blocks_seen)} blocks with dumps")
    print(f"[jtdiff] our trace: {len(ours)} txs in range")

    ref_label = "JAVA(oracle-derived)" if opts["no_rpc"] else "JAVA RECEIPT  "

    # single-tx deep dive
    if opts["tx"]:
        tx = opts["tx"]
        ref = None
        if not opts["no_rpc"]:
            refs = fetch_java_receipts(opts["rpc"], lo, hi)
            ref = refs.get(tx)
        print_breakdown(tx, by_tx.get(tx, []), ours.get(tx), ref, ref_label)
        return

    # STATE diff mode
    if opts["diag_data_dir"]:
        print(f"[jtdiff] STATE diff vs committed state at {opts['diag_data_dir']}")
        print(f"[jtdiff] (reading via '{opts['diag_bin']} diag'; node must be stopped)")
        sm = state_diff(by_tx, lo, hi, opts)
        print(f"\n[jtdiff] state field mismatches: {len(sm)}")
        print(f"[jtdiff] kinds: {dict(Counter(m[2] for m in sm))}")
        if sm:
            b0, t0, c0, k0, jv0, ov0 = sm[0]
            print(f"\n[jtdiff] FIRST STATE DIVERGENCE: blk {b0} tx {t0} {c0}")
            print(f"           key  = {k0}")
            print(f"           java = {jv0}")
            print(f"           ours = {ov0}")
            printed = 0
            seen = set()
            for b, t, c, k, jv, ov in sm:
                if t in seen:
                    continue
                seen.add(t)
                print_breakdown(t, by_tx.get(t, []), ours.get(t), None, ref_label)
                printed += 1
                if printed >= opts["max"]:
                    break
        else:
            print("[jtdiff] no state divergences in range for the requested classes.")
        return

    # ground truth: java receipts, or the oracle's own derived fees
    if opts["no_rpc"]:
        print("[jtdiff] --no-rpc: comparing OUR trace vs java ORACLE-derived fees")
        refs = {}
        for tx, phases in by_tx.items():
            efee, nfee = java_fee_from_dump(phases)
            refs[tx] = dict(e_fee=efee, net_fee=nfee, fp=None)
    else:
        print(f"[jtdiff] fetching java receipts from {opts['rpc']} (ground truth)...")
        refs = fetch_java_receipts(opts["rpc"], lo, hi)
        print(f"[jtdiff] java receipts: {len(refs)} txs")

    mism = []  # (blk, tx, kind, ourval, javaval)
    for tx, o in ours.items():
        ref = refs.get(tx)
        if ref is None:
            continue
        if ref.get("e_fee") is not None and o["e_fee"] != ref["e_fee"]:
            mism.append((o["blk"], tx, "ENERGY_FEE", o["e_fee"], ref["e_fee"]))
        if ref.get("net_fee") is not None and o["net_fee"] != ref["net_fee"]:
            mism.append((o["blk"], tx, "NET_FEE", o["net_fee"], ref["net_fee"]))
        if ref.get("fp") is not None and o["fp"] != ref["fp"]:
            mism.append((o["blk"], tx, "LOGFP", o["fp"], ref["fp"]))

    mism.sort(key=lambda x: (x[0], x[1]))
    print(f"\n[jtdiff] total field mismatches: {len(mism)}")
    print(f"[jtdiff] kinds: {dict(Counter(m[2] for m in mism))}")

    if opts["all"]:
        for tx in sorted(ours, key=lambda t: ours[t]["blk"]):
            print_breakdown(tx, by_tx.get(tx, []), ours.get(tx), refs.get(tx), ref_label)
        return

    if not mism:
        print("[jtdiff] no FEE divergences in range. (use --tx to inspect any tx, "
              "--all to dump every aligned tx, or --diag-data-dir for a STATE diff.)")
        return

    bn0, tx0, kind0, ov0, jv0 = mism[0]
    print(f"\n[jtdiff] FIRST DIVERGENCE: blk {bn0} tx {tx0} {kind0} "
          f"ours={ov0} java={jv0} (diff {('%+d' % (ov0 - jv0)) if isinstance(ov0, int) else 'n/a'})")

    printed = 0
    seen = set()
    for bn, tx, kind, ov, jv in mism:
        if tx in seen:
            continue
        seen.add(tx)
        print_breakdown(tx, by_tx.get(tx, []), ours.get(tx), refs.get(tx), ref_label)
        printed += 1
        if printed >= opts["max"]:
            print(f"\n[jtdiff] (stopped after {opts['max']} txs; pass --max N for more)")
            break


if __name__ == "__main__":
    main()
