# Instrumentation — building the "oracle" java-tron jar

The oracle is an **instrumented build of java-tron** (tag
`GreatVoyage-v4.8.1.1`) whose env-gated dumps expose java's hidden internal
accounting per transaction. Every dump is gated behind `JT_DUMP=1`, so the jar
is **completely inert by default** — the hot path is unaffected when the
facility is off (each check is a couple of cheap reads behind one boolean).

This directory contains everything you need to reproduce that build:

- `java/` — the **3 new, self-contained files** to drop into a java-tron
  checkout (copy them to the matching package paths under the source tree):
  - `common/src/main/java/org/tron/common/utils/JtDump.java` — the central
    helper: reads the env once, holds the thread-local `(blockNum, txid)` and
    the per-tx account before-snapshot map, and formats/emits every `JT …` line.
  - `framework/src/main/java/org/tron/program/OracleFetch.java` — a standalone
    `main` that pre-fetches a contiguous block range from a reference node's
    gRPC into a length-prefixed `.blocks` file (byte-exact `Block.toByteArray()`).
  - `framework/src/main/java/org/tron/program/OracleReplay.java` — a standalone
    `main` that boots the same Spring context java-tron uses (so accounting is
    byte-identical) with `p2pDisable=true`, gets the `Manager`, and applies each
    block from the `.blocks` file via `Manager.pushBlock` — OFFLINE, no peers.
- `instrumentation-hooks.patch` — a unified diff that adds the env-gated hooks
  to **8 existing java-tron files** (see the table below). Apply it on top of a
  clean `GreatVoyage-v4.8.1.1` checkout.

## Apply

```bash
# 1) clean java-tron at the exact tag
git clone https://github.com/tronprotocol/java-tron.git
cd java-tron
git checkout GreatVoyage-v4.8.1.1

# 2) copy in the 3 new files (preserving package paths)
cp -r /path/to/this/repo/instrumentation/java/* .

# 3) apply the hook patch to the 8 existing files
git apply /path/to/this/repo/instrumentation/instrumentation-hooks.patch

# 4) build the fat jar with a JDK 8 toolchain
JAVA_HOME=/path/to/jdk8 PATH=/path/to/jdk8/bin:$PATH \
  ./gradlew :framework:buildFullNodeJar -x test -x check --no-daemon \
  -Dorg.gradle.java.home=/path/to/jdk8
# output: framework/build/libs/FullNode.jar

# 5) confirm the jar is instrumented
unzip -l framework/build/libs/FullNode.jar | grep -E 'JtDump|OracleReplay|OracleFetch'
```

Notes:
- The fat-jar task is `:framework:buildFullNodeJar` (not the default `build`).
- java-tron 4.8.1.1 builds with a **JDK 8** toolchain. If you hit *"Unsupported
  class file major version 65"*, clear the stale Gradle cache for the wrapper
  version in use (e.g. `rm -rf ~/.gradle/caches/7.6.4`).
- The patch intentionally does **not** include `gradle.properties`: pinning the
  JDK home there is a local convenience, not part of the instrumentation. Set
  your JDK via `JAVA_HOME` / `-Dorg.gradle.java.home` as above.

## What each hook emits

All lines start `JT blk=<n> tx=<txid> phase=<p>`. Env gating (read once at
startup by `JtDump`): `JT_DUMP=1` enables everything; `JT_FROM`/`JT_TO` bound
the block range; `JT_ADDR` (41-hex) gates the high-volume windowed-average +
`setEnergyUsage` dumps; `JT_CONTRACT` (41-hex) gates `phase=sstore` to one
contract (unset = all SSTOREs in range); `JT_STATEDELTA=0` suppresses the
universal state-delta and keeps only the fee/energy/net phases.

### Modified files (the hook patch)

| file | hooks it adds (env-gated) |
|------|---------------------------|
| `chainbase/.../db/BandwidthProcessor.java` | `phase=bandwidth` (owner/contractType/bytesSize/limits/fees), `phase=bwBurn` (transactionFee burn), `phase=bwAccountNet` (staked-net branch), `phase=bwFreeNet` (free-net branch + PUBLIC_NET_USAGE), `phase=bwCreateNewAccount` + `phase=bwCreateNewAccountFee` (new-account create cost/fee) |
| `chainbase/.../db/ResourceProcessor.java` | `phase=increase` / `phase=increaseV2` — the windowed-average sub-unit math (lastUsage/usage/window/averages/newUsage), `JT_ADDR`-gated |
| `chainbase/.../capsule/ReceiptCapsule.java` | `phase=payEnergyBill` (split: callerEnergyLeft/originEnergyLeft/percent/originUsageRaw→originUsage/callerUsage) and `phase=payEnergyBillPay` (the actual split outcome: coveredByStake vs burn, energyUsage/energyFee) |
| `chainbase/.../capsule/AccountCapsule.java` | `phase=setEnergyUsage` (`JT_ADDR`-gated), and the canonical per-account field snapshot used by the universal `phase=acct` delta |
| `chainbase/.../store/AccountStore.java` | records the per-tx "before" snapshot the first time each account is written (feeds `phase=acct`) |
| `actuator/.../actuator/VMActuator.java` | `phase=energyBudgetCaller` (getAccountEnergyLimitWithFixRatio inputs) and `phase=energyBudgetTotal` (getTotalEnergyLimitWithFixRatio inputs) |
| `actuator/.../vm/program/Program.java` | `phase=sstore` at the SSTORE op (`contract slot old new`, full 32-byte hex; `JT_CONTRACT`-gated) |
| `framework/.../db/Manager.java` | sets the per-tx `(blockNum, txid)` and account before-snapshot map at block/tx entry; emits the universal `phase=dynprop` (changed global counters) and `phase=receipt` (energy/net totals + contractRet + runtimeError + hreturn) at end of `processTransaction` |

### Dump schema (every phase + its fields)

**Fee / energy / bandwidth phases** (always on within range):

| phase | source | fields |
|-------|--------|--------|
| `bandwidth` | `BandwidthProcessor.consume` | `owner contractType bytesSize contractCreateNewAccount supportVM netUsageBefore freeNetUsageBefore netLimit freeNetLimit createNewAccountBandwidthRate transactionFee createAccountFee` |
| `bwBurn` | `useTransactionFee` | `branch=burn(transactionFee) bytes transactionFee netFee` |
| `bwAccountNet` | `useAccountNet` | `branch=accountNet(staked) bytes netLimit netUsageBefore newNetUsage netFee=0` |
| `bwFreeNet` | `useFreeNet` | `branch=freeNet bytes freeNetLimit freeNetUsageBefore newFreeNetUsage publicNetUsageBefore newPublicNetUsage netFee=0` |
| `bwCreateNewAccount` | `consumeBandwidthForCreateNewAccount` | `bytes createNewAccountBandwidthRatio netCost netLimit netUsageBefore newNetUsage(recovered) available coveredByStake` |
| `bwCreateNewAccountFee` | `consumeFeeForCreateNewAccount` | `branch=createNewAccount-FEE createAccountFee netFee` |
| `payEnergyBill` | `ReceiptCapsule.payEnergyBill` | `branch=selfCall…|split callerEnergyLeft originEnergyLeft energyUsageTotal percent originEnergyLimit [originUsageRaw originUsage callerUsage]` |
| `payEnergyBillPay` | `ReceiptCapsule` private `payEnergyBill` | `branch=coveredByStake|burn accountEnergyLeft usage [sunPerEnergy] energyUsage energyFee [balanceBefore]` |
| `energyBudgetCaller` | `VMActuator.getAccountEnergyLimitWithFixRatio` | `acct leftFrozenEnergy energyFromBalance energyFromFeeLimit availableEnergy sunPerEnergy feeLimit callValue balance energyLimit` |
| `energyBudgetTotal` | `VMActuator.getTotalEnergyLimitWithFixRatio` | `creator caller callerEnergyLimit creatorEnergyLimit originEnergyLeft originEnergyLimit consumeUserResourcePercent energyLimit` |
| `increase` / `increaseV2` | `ResourceProcessor` (`JT_ADDR`-gated) | `acct resource lastUsage usage lastTime now oldWindowSize averageLastUsage averageUsage newUsage newWindowSize` |
| `setEnergyUsage` | `AccountCapsule` (`JT_ADDR`-gated) | `acct energyUsage` |

**Universal per-tx STATE-DELTA** (on when `JT_STATEDELTA≠0`) — the divergence
finder; any balance/energy/net/frozen/delegation/storage/outcome divergence
surfaces here without knowing the subsystem in advance:

| phase | source | fields |
|-------|--------|--------|
| `sstore` | `Program.storageSave` | `contract slot old new` — every contract storage write, old→new, full 32-byte hex (`JT_CONTRACT`-gated) |
| `acct` | per-tx from `AccountStore.put` before-snapshots | `acct=<hex> created=<bool> | before <fields> | after <fields>` for EVERY account the tx touched. Fields: `balance energy_usage net_usage free_net_usage frozenV1_bw frozen_energy_bal frozenV2_bw frozenV2_energy acq_deleg_bw acq_deleg_energy deleg_bw deleg_energy allowance latest_consume_t latest_consume_free_t` |
| `dynprop` | per-tx diff in `Manager.processTransaction` | `NAME=<before>-><after>` for each CHANGED curated global counter: `PUBLIC_NET_USAGE TOTAL_NET_WEIGHT TOTAL_ENERGY_WEIGHT TOTAL_ENERGY_CURRENT_LIMIT BLOCK_ENERGY_USAGE TOTAL_TRANSACTION_COST TOTAL_CREATE_ACCOUNT_COST` |
| `receipt` | end of `Manager.processTransaction` | `energy_usage_total energy_fee net_usage net_fee contractRet runtimeError hreturn` |
