package org.tron.common.utils;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * JtDump: an env-gated, per-transaction internal-accounting dump for the
 * "oracle" build of java-tron used to drive byte-exactness work against an
 * alternative TRON node implementation (the node under test).
 *
 * <p>This is a DEVELOPER TOOL. It is completely inert unless the environment
 * variable {@code JT_DUMP=1} is set. When enabled, instrumented consensus
 * choke points (ReceiptCapsule.payEnergyBill, VMActuator energy budget,
 * BandwidthProcessor.consume, ResourceProcessor windowed-average internals,
 * the universal per-tx STATE-DELTA: account fields, contract SSTOREs, dynamic
 * properties, and the receipt/contractRet/revert) emit lines of the form:
 *
 * <pre>
 *   JT blk=&lt;num&gt; tx=&lt;txid&gt; phase=&lt;name&gt; key1=v1 key2=v2 ...
 * </pre>
 *
 * which align 1:1 with the node-under-test's per-transaction trace
 * ({@code FEE_TRACE blk= tx=} or any compatible format) so a field-level diff
 * tool can read java's internal value for any diverging tx instead of
 * reverse-engineering it from receipts + source.
 *
 * <p>Env gating:
 * <ul>
 *   <li>{@code JT_DUMP=1}    enable the whole facility (default: off).</li>
 *   <li>{@code JT_FROM=<n>}  only dump for block num &gt;= n (default: 0).</li>
 *   <li>{@code JT_TO=<n>}    only dump for block num &lt;= n (default: MAX).</li>
 *   <li>{@code JT_ADDR=<hex>}optional 41-prefixed hex account filter; the
 *       high-volume windowed-average dumps ({@link #onAddr}) only fire when the
 *       account hex starts with this prefix. If unset, those dumps are off
 *       (to avoid flooding); coarse per-tx dumps ({@link #on}) still fire.</li>
 *   <li>{@code JT_CONTRACT=<hex>} optional 41-prefixed hex contract filter for
 *       the {@code phase=sstore} dumps. If set, only SSTOREs to that contract
 *       are dumped (use to focus on one contract's storage); if unset, ALL
 *       SSTOREs in range are dumped (the universal storage-cascade finder).</li>
 *   <li>{@code JT_STATEDELTA=1} (default on when JT_DUMP=1) emit the universal
 *       per-tx state delta (account fields / sstore / dynprop / receipt). Set
 *       {@code JT_STATEDELTA=0} to suppress it and keep only the fee/energy/net
 *       phase lines (smaller logs when only chasing a fee divergence).</li>
 * </ul>
 *
 * <p>All output goes to {@code System.err} so it lands in the run log. Every
 * check is a couple of cheap field reads guarded by a single boolean, so the
 * jar's hot path is unaffected when {@code JT_DUMP} is not set.
 */
public final class JtDump {

  /** Master switch: true only if JT_DUMP=1. */
  public static final boolean ENABLED;
  /** Emit the universal per-tx state-delta (acct/sstore/dynprop/receipt). */
  public static final boolean STATEDELTA;

  private static final long FROM;
  private static final long TO;
  /** Lower-cased hex prefix from JT_ADDR, or null if unset. */
  private static final String ADDR;
  /** Lower-cased hex prefix from JT_CONTRACT, or null if unset. */
  private static final String CONTRACT;

  // Per-thread current (blockNum, txid). Set at block/tx entry in Manager.
  private static final ThreadLocal<Long> CUR_BLOCK = ThreadLocal.withInitial(() -> -1L);
  private static final ThreadLocal<String> CUR_TX = ThreadLocal.withInitial(() -> "?");

  // Per-tx account-snapshot map (hex -> serialized field snapshot string), set
  // up at tx entry and torn down + diffed at tx exit. Drives the universal
  // phase=acct delta for EVERY account a tx touches (not just the owner).
  private static final ThreadLocal<Map<String, String>> ACCT_BEFORE =
      new ThreadLocal<>();

  static {
    boolean en = false;
    boolean sd = true;
    long from = 0L;
    long to = Long.MAX_VALUE;
    String addr = null;
    String contract = null;
    try {
      en = "1".equals(System.getenv("JT_DUMP"))
          || "true".equalsIgnoreCase(System.getenv("JT_DUMP"));
      String f = System.getenv("JT_FROM");
      if (f != null && !f.isEmpty()) {
        from = Long.parseLong(f.trim());
      }
      String t = System.getenv("JT_TO");
      if (t != null && !t.isEmpty()) {
        to = Long.parseLong(t.trim());
      }
      String a = System.getenv("JT_ADDR");
      if (a != null && !a.isEmpty()) {
        addr = a.trim().toLowerCase();
        if (addr.startsWith("0x")) {
          addr = addr.substring(2);
        }
      }
      String c = System.getenv("JT_CONTRACT");
      if (c != null && !c.isEmpty()) {
        contract = c.trim().toLowerCase();
        if (contract.startsWith("0x")) {
          contract = contract.substring(2);
        }
      }
      String s = System.getenv("JT_STATEDELTA");
      if (s != null && !s.isEmpty()) {
        sd = "1".equals(s.trim()) || "true".equalsIgnoreCase(s.trim());
      }
    } catch (Throwable ignore) {
      // never let instrumentation setup break the node
    }
    ENABLED = en;
    STATEDELTA = en && sd;
    FROM = from;
    TO = to;
    ADDR = addr;
    CONTRACT = contract;
    if (en) {
      System.err.println("JT_DUMP ENABLED from=" + from + " to="
          + (to == Long.MAX_VALUE ? "MAX" : to)
          + " addr=" + (addr == null ? "(none)" : addr)
          + " contract=" + (contract == null ? "(none)" : contract)
          + " statedelta=" + STATEDELTA);
    }
  }

  private JtDump() {
  }

  /** Set the current block number (call once per block in Manager). */
  public static void setBlock(long blockNum) {
    if (ENABLED) {
      CUR_BLOCK.set(blockNum);
      CUR_TX.set("?");
    }
  }

  /** Set the current transaction id (call once per tx in Manager). */
  public static void setTx(String txid) {
    if (ENABLED) {
      CUR_TX.set(txid);
    }
  }

  public static long block() {
    return CUR_BLOCK.get();
  }

  public static String tx() {
    return CUR_TX.get();
  }

  /**
   * True when dumping is enabled AND the current block is within
   * [JT_FROM, JT_TO]. Use this to guard coarse per-tx dumps.
   */
  public static boolean on() {
    if (!ENABLED) {
      return false;
    }
    long b = CUR_BLOCK.get();
    return b >= FROM && b <= TO;
  }

  /**
   * True when {@link #on()} AND the given account hex matches the JT_ADDR
   * prefix. Use this to gate the high-volume windowed-average dumps so they
   * only fire for one account of interest. If JT_ADDR is unset, returns false.
   *
   * @param hexAddr 41-prefixed hex address (case-insensitive); may be null.
   */
  public static boolean onAddr(String hexAddr) {
    if (!on() || ADDR == null || hexAddr == null) {
      return false;
    }
    return hexAddr.toLowerCase().startsWith(ADDR);
  }

  /** True if a JT_ADDR account filter is configured. */
  public static boolean hasAddrFilter() {
    return ADDR != null;
  }

  /** True if the given hex address matches the JT_ADDR prefix (ignores range). */
  public static boolean addrMatches(String hexAddr) {
    return ADDR != null && hexAddr != null && hexAddr.toLowerCase().startsWith(ADDR);
  }

  // -------------------------------------------------------------------------
  // Universal per-tx STATE-DELTA support
  // -------------------------------------------------------------------------

  /** True when the universal state-delta dump should fire for the current block. */
  public static boolean stateDelta() {
    if (!STATEDELTA) {
      return false;
    }
    long b = CUR_BLOCK.get();
    return b >= FROM && b <= TO;
  }

  /**
   * True when an SSTORE to the given contract should be dumped: state-delta on,
   * in range, and either no JT_CONTRACT filter (dump all) or the contract hex
   * matches the JT_CONTRACT prefix.
   *
   * @param hexContract 41-prefixed hex contract address (case-insensitive).
   */
  public static boolean onContract(String hexContract) {
    if (!stateDelta()) {
      return false;
    }
    if (CONTRACT == null) {
      return true;
    }
    return hexContract != null && hexContract.toLowerCase().startsWith(CONTRACT);
  }

  /**
   * Begin per-tx account-delta tracking. Clears the per-thread before-snapshot
   * map. Call once at the start of processing a tx (in Manager).
   */
  public static void beginTxAccounts() {
    if (STATEDELTA) {
      ACCT_BEFORE.set(new LinkedHashMap<String, String>());
    }
  }

  /**
   * Record the "before" account snapshot for {@code hex} the first time it is
   * seen this tx. Subsequent calls for the same account are ignored (we keep the
   * earliest pre-state). The {@code snapshot} string is the canonical field line
   * built by {@link #acctSnapshot}. Safe to call from any account put path.
   */
  public static void noteAccountBefore(String hex, String snapshot) {
    if (!STATEDELTA || hex == null) {
      return;
    }
    Map<String, String> m = ACCT_BEFORE.get();
    if (m != null && !m.containsKey(hex)) {
      m.put(hex, snapshot == null ? "" : snapshot);
    }
  }

  /** True if a per-tx account snapshot map is active (tracking is on). */
  public static boolean trackingAccounts() {
    return STATEDELTA && ACCT_BEFORE.get() != null;
  }

  /** The "before" snapshot recorded for an account this tx, or null. */
  public static String accountBefore(String hex) {
    Map<String, String> m = ACCT_BEFORE.get();
    return m == null ? null : m.get(hex);
  }

  /** The per-tx before-snapshot map (hex -> snapshot), or null. */
  public static Map<String, String> accountsBefore() {
    return ACCT_BEFORE.get();
  }

  /** Tear down per-tx account tracking. */
  public static void endTxAccounts() {
    ACCT_BEFORE.remove();
  }

  /**
   * Emit a dump line: {@code JT blk=<n> tx=<txid> phase=<phase> <fields>}.
   * Caller is responsible for gating (on()/onAddr()/stateDelta()) before calling.
   */
  public static void emit(String phase, String fields) {
    System.err.println("JT blk=" + CUR_BLOCK.get() + " tx=" + CUR_TX.get()
        + " phase=" + phase + (fields == null || fields.isEmpty() ? "" : " " + fields));
  }
}
