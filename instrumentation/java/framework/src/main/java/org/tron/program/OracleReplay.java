package org.tron.program;

import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.EOFException;
import java.io.FileInputStream;
import org.springframework.beans.factory.support.DefaultListableBeanFactory;
import org.tron.common.application.TronApplicationContext;
import org.tron.common.parameter.CommonParameter;
import org.tron.core.Constant;
import org.tron.core.capsule.BlockCapsule;
import org.tron.core.config.DefaultConfig;
import org.tron.core.config.args.Args;
import org.tron.core.consensus.ConsensusService;
import org.tron.core.db.Manager;

/**
 * OracleReplay: an OFFLINE, contention-proof, re-runnable block replay harness
 * for the java-tron-oracle. It boots the same Spring context java-tron uses (so
 * the Manager, stores, VM and consensus accounting are byte-identical to the
 * real node) against a writable snapshot copy, but starts NO peer-to-peer
 * network.
 * Instead it reads a local block file (produced by {@link OracleFetch}) and
 * applies each block with {@link Manager#pushBlock} in order.
 *
 * <p>Because there is no p2p, the replay never loses a peer to keepalive
 * timeouts under CPU contention (the failure mode that stalled the live-sync
 * oracle replay). It is fully deterministic and re-runnable from a clean DB
 * copy. The JtDump instrumentation (env-gated by JT_DUMP / JT_FROM / JT_TO /
 * JT_ADDR / JT_CONTRACT) fires exactly as in a live run.
 *
 * <p>This is a DEVELOPER TOOL; it is a separate {@code main} and never runs as
 * part of normal node operation.
 *
 * <p>Usage:
 * <pre>
 *   java -jar FullNode.jar  ... is the normal node. For the replay:
 *   java -cp FullNode.jar org.tron.program.OracleReplay -c &lt;conf&gt; -d &lt;dataDir&gt; \
 *        --blocks &lt;blockFile&gt; [--stop-at &lt;blockNum&gt;]
 * </pre>
 * Standard java-tron args (-c / -d) select the conf + snapshot data dir. The
 * harness forces {@code p2pDisable=true}. {@code --blocks} is the file from
 * OracleFetch. {@code --stop-at} (optional) stops after applying that block.
 */
public final class OracleReplay {

  private OracleReplay() {
  }

  public static void main(String[] args) throws Exception {
    String blockFile = null;
    long stopAt = Long.MAX_VALUE;

    // Pull out our own flags; leave the rest for Args.setParam (handles -c/-d).
    java.util.List<String> passthrough = new java.util.ArrayList<>();
    for (int i = 0; i < args.length; i++) {
      if ("--blocks".equals(args[i]) && i + 1 < args.length) {
        blockFile = args[++i];
      } else if ("--stop-at".equals(args[i]) && i + 1 < args.length) {
        stopAt = Long.parseLong(args[++i]);
      } else {
        passthrough.add(args[i]);
      }
    }
    if (blockFile == null) {
      System.err.println("usage: OracleReplay -c <conf> -d <dataDir> --blocks <file> "
          + "[--stop-at <blockNum>]");
      System.exit(2);
    }

    Args.setParam(passthrough.toArray(new String[0]), Constant.TESTNET_CONF);
    CommonParameter parameter = CommonParameter.getInstance();
    // The whole point: no peers, ever.
    parameter.p2pDisable = true;

    System.err.println("[OracleReplay] booting context (p2pDisable=true) data-dir="
        + parameter.getOutputDirectory());

    DefaultListableBeanFactory beanFactory = new DefaultListableBeanFactory();
    beanFactory.setAllowCircularReferences(false);
    TronApplicationContext context = new TronApplicationContext(beanFactory);
    context.register(DefaultConfig.class);
    context.refresh();

    Manager manager = context.getBean(Manager.class);
    // Start consensus so pushBlock's consensus.receiveBlock path is wired. With
    // no localwitness configured, the DposTask produce loop early-returns (no
    // block production), so this is purely the receive/validate machinery.
    ConsensusService consensusService = context.getBean(ConsensusService.class);
    consensusService.start();

    long head = manager.getDynamicPropertiesStore().getLatestBlockHeaderNumber();
    System.err.println("[OracleReplay] snapshot head=" + head + "  block-file=" + blockFile
        + "  stop-at=" + (stopAt == Long.MAX_VALUE ? "EOF" : stopAt));

    long applied = 0;
    long skipped = 0;
    long t0 = System.currentTimeMillis();
    long lastReport = t0;
    long lastNum = head;
    int exitCode = 0;

    try {
      try (DataInputStream in = new DataInputStream(
          new BufferedInputStream(new FileInputStream(blockFile), 1 << 20))) {
        while (true) {
          int len;
          try {
            len = in.readInt();
          } catch (EOFException eof) {
            break;
          }
          if (len <= 0 || len > 64 * 1024 * 1024) {
            System.err.println("[OracleReplay] bad frame length " + len + " -- stopping");
            break;
          }
          byte[] raw = new byte[len];
          in.readFully(raw);
          BlockCapsule block = new BlockCapsule(raw);
          long num = block.getNum();
          lastNum = num;

          if (num <= head) {
            skipped++;
            continue;
          }
          if (num > stopAt) {
            System.err.println("[OracleReplay] reached stop-at " + stopAt + " (next would be "
                + num + ") -- stopping");
            break;
          }

          try {
            manager.pushBlock(block);
            applied++;
            head = num;
          } catch (Exception e) {
            System.err.println("[OracleReplay] FAILED to push block " + num + ": "
                + e.getClass().getSimpleName() + ": " + e.getMessage()
                + " (DB head=" + head + "; if 'UnLinkedBlock', the block file does not start at "
                + "head+1 -- run with --reset or pass a file beginning at " + (head + 1) + ")");
            exitCode = 1;
            break;
          }

          long nowMs = System.currentTimeMillis();
          if (nowMs - lastReport >= 5000) {
            double rate = applied / Math.max(1.0, (nowMs - t0) / 1000.0);
            System.err.println("[OracleReplay] head=" + head + " applied=" + applied
                + String.format(" (%.1f blk/s)", rate));
            lastReport = nowMs;
          }
          if (num >= stopAt) {
            System.err.println("[OracleReplay] applied stop-at block " + stopAt + " -- stopping");
            break;
          }
        }
      }
      System.err.println("[OracleReplay] DONE: applied=" + applied + " skipped=" + skipped
          + " head=" + head + " lastSeen=" + lastNum
          + " in " + ((System.currentTimeMillis() - t0) / 1000) + "s");
    } catch (Throwable t) {
      System.err.println("[OracleReplay] fatal: " + t.getClass().getSimpleName()
          + ": " + t.getMessage());
      exitCode = 1;
    } finally {
      // Clean shutdown so RocksDB flushes and the LOCK is released. A daemon
      // watchdog guarantees the JVM dies even if close() hangs (RocksDB close on
      // 50 column families after heavy writes can be slow): every block was
      // already committed durably via pushBlock (WAL/checkpoint), so a force-halt
      // here is safe and the DB recovers cleanly on next open. This finally runs
      // on EVERY exit path (success, push failure, fatal) so the JVM never hangs
      // on Spring's non-daemon threads.
      final int rc = exitCode;
      Thread watchdog = new Thread(() -> {
        try {
          Thread.sleep(45000);
        } catch (InterruptedException ignore) {
          return;
        }
        System.err.println("[OracleReplay] shutdown watchdog fired (close() slow) -- halting.");
        Runtime.getRuntime().halt(rc);
      });
      watchdog.setDaemon(true);
      watchdog.start();

      try {
        consensusService.stop();
      } catch (Throwable ignore) {
        // best effort
      }
      try {
        manager.close();
      } catch (Throwable ignore) {
        // best effort
      }
      System.err.flush();
      System.out.flush();
      System.err.println("[OracleReplay] shutdown complete.");
      // halt() terminates the JVM immediately without running shutdown hooks or
      // finalizers (System.exit can deadlock on Spring's non-daemon threads/the
      // registered context shutdown hook). Safe: manager.close() already flushed.
      Runtime.getRuntime().halt(rc);
    }
  }
}
