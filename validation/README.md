# Worked examples — what the oracle reads for arbitrary mainnet transactions

These are neutral demonstrations of the oracle's output, captured by replaying a
pristine mainnet snapshot through the instrumented java-tron build (OFFLINE, via
`replay_offline.sh`). They reference real, public mainnet transactions purely to
show the *shape* of the readout — every value below is read straight from
java-tron's internal accounting, not derived or reverse-engineered.

Reproduce any of them with:

```bash
# dump a range, then deep-dive one tx (no reference RPC needed):
./replay_offline.sh --reset --to <HI> --from <LO> --dump-to <HI> --log /tmp/jt.log
./jtdiff.py <LO> <HI> /dev/null /tmp/jt.log --no-rpc --tx <TXID>
```

The raw dump snippets these examples were distilled from are in this directory:
`example_bandwidth.log`, `example_transfer.log`, `example_energy_split.log`.

---

## 1. Bandwidth burn — a TriggerSmartContract whose bytes burn at the flat rate

A tx where the owner has staked net but `netLimit=0` for this resource window
and free-net is short, so the whole serialized tx burns at `transactionFee=1000`
sun/byte. The oracle reads the byte count, the branch taken, the fee, and the
exact balance debit:

```
phase=bandwidth  bytesSize=559  contractCreateNewAccount=false
                 netLimit=0 freeNetLimit=600 freeNetUsageBefore=269
phase=bwBurn     branch=burn(transactionFee)  bytes=559  transactionFee=1000  netFee=559000
phase=acct       owner balance 48000000 -> 47441000   (= -559000, exactly net_fee)
phase=receipt    net_fee=559000  contractRet=SUCCESS
```

The readout makes "how many bytes did java charge for, on which branch, and what
did it debit" directly observable — useful when a node-under-test computes a
different serialized size or picks a different bandwidth branch.

## 2. TransferContract — the per-tx balance delta and net-fee burn

A plain TRX transfer. The oracle's `phase=acct` lines show java's exact
before→after balance for *every* account the tx touches (sender and recipient),
so the precise pre-state java assumed is observable:

```
phase=bandwidth  contractType=TransferContract bytesSize=269 netLimit=0 freeNetLimit=600
phase=bwBurn     branch=burn(transactionFee) bytes=269 netFee=269000
phase=acct       sender  balance 685844864 -> 575864    (685000000 sent + 269000 burned)
phase=acct       to      balance 0         -> 685000000
phase=dynprop    TOTAL_TRANSACTION_COST=...+269000
phase=receipt    net_fee=269000 contractRet=DEFAULT(=success)
```

If a node-under-test flips `InsufficientBalance` on a tx like this, the oracle's
per-tx pre-state shows whether the divergence is here or in an *earlier* tx that
mis-set the sender's balance — dump a wider window (or `JT_ADDR=<sender>`) to
walk back to the first diverging tx.

## 3. Energy split — origin/caller fee-payer accounting (the hardest class)

A contract call where the origin (contract creator) covers part of the energy
under its `consumeUserResourcePercent`, the caller covers the rest, and the
origin's remaining staked energy floors the split. The oracle exposes the *exact
inputs* to java's two-phase energy charge — none of which appear in a receipt:

```
phase=energyBudgetCaller acct=<caller> leftFrozenEnergy=0 energyFromBalance=45894590
                         energyFromFeeLimit=150000 availableEnergy=45894590
                         sunPerEnergy=100 feeLimit=15000000 energyLimit=150000
phase=energyBudgetTotal  creator=<origin> caller=<caller> callerEnergyLimit=150000
                         creatorEnergyLimit=400000 originEnergyLeft=431384884
                         consumeUserResourcePercent=1 energyLimit=550000
phase=payEnergyBill      branch=split energyUsageTotal=103353 percent=99
                         originUsageRaw=102319 originUsage=102319 callerUsage=1034
phase=payEnergyBillPay   branch=burn accountEnergyLeft=0 usage=1034 energyUsage=0 energyFee=103400
```

`originUsageRaw` vs `originUsage` (the floor applied when the origin has little
staked energy left) and the `percent`/split arithmetic are exactly the values a
node-under-test must reproduce byte-for-byte to match `energy_fee`.
