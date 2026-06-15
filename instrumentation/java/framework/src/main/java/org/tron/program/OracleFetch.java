package org.tron.program;

import io.grpc.ManagedChannel;
import io.grpc.ManagedChannelBuilder;
import java.io.BufferedOutputStream;
import java.io.DataOutputStream;
import java.io.FileOutputStream;
import java.util.concurrent.TimeUnit;
import org.tron.api.GrpcAPI.NumberMessage;
import org.tron.api.WalletGrpc;
import org.tron.protos.Protocol.Block;

/**
 * OracleFetch: a tiny standalone block pre-fetcher for the java-tron-oracle
 * offline replay flow. It pulls a contiguous range of blocks from a reference java-tron
 * full node's gRPC endpoint and writes them, byte-exact (the wire protobuf), to
 * a local length-prefixed block file. The offline replay harness
 * ({@link OracleReplay}) then applies that file with NO p2p, so a replay is
 * deterministic, contention-proof, and re-runnable.
 *
 * <p>This is a DEVELOPER TOOL; it is a separate {@code main} and never runs as
 * part of normal node operation.
 *
 * <p>File format (".blocks"): repeated [ int32 big-endian length ][ length bytes
 * of {@code Block.toByteArray()} ]. A trailing length of 0 is not written; EOF
 * terminates. Blocks are stored in ascending order.
 *
 * <p>Usage:
 * <pre>
 *   java -cp FullNode.jar org.tron.program.OracleFetch &lt;host&gt; &lt;port&gt; &lt;from&gt; &lt;to&gt; &lt;outFile&gt;
 *   # e.g. (point host:port at any reference java-tron node's gRPC endpoint
 *   #       that is already PAST the target block)
 *   java -cp FullNode.jar org.tron.program.OracleFetch REF_HOST 50051 \
 *        83316753 83318000 /path/to/blocks_83316753-83318000.blocks
 * </pre>
 */
public final class OracleFetch {

  private OracleFetch() {
  }

  public static void main(String[] args) throws Exception {
    if (args.length < 5) {
      System.err.println("usage: OracleFetch <host> <port> <fromBlock> <toBlock> <outFile>");
      System.exit(2);
    }
    String host = args[0];
    int port = Integer.parseInt(args[1]);
    long from = Long.parseLong(args[2]);
    long to = Long.parseLong(args[3]);
    String outFile = args[4];

    if (to < from) {
      System.err.println("toBlock < fromBlock");
      System.exit(2);
    }

    ManagedChannel channel = ManagedChannelBuilder.forAddress(host, port)
        .usePlaintext()
        .maxInboundMessageSize(64 * 1024 * 1024)
        .build();
    WalletGrpc.WalletBlockingStub stub = WalletGrpc.newBlockingStub(channel);

    System.err.println("[OracleFetch] fetching blocks [" + from + ", " + to + "] from "
        + host + ":" + port + " -> " + outFile);
    long count = 0;
    long bytes = 0;
    long t0 = System.currentTimeMillis();
    try (DataOutputStream out = new DataOutputStream(
        new BufferedOutputStream(new FileOutputStream(outFile), 1 << 20))) {
      for (long n = from; n <= to; n++) {
        Block blk = null;
        int attempts = 0;
        while (blk == null) {
          try {
            attempts++;
            blk = stub.getBlockByNum(
                NumberMessage.newBuilder().setNum(n).build());
          } catch (Exception e) {
            if (attempts >= 5) {
              throw new RuntimeException("failed to fetch block " + n
                  + " after " + attempts + " attempts", e);
            }
            Thread.sleep(500L * attempts);
          }
        }
        if (!blk.hasBlockHeader() || blk.getBlockHeader().getRawData().getNumber() != n) {
          throw new RuntimeException("reference node returned wrong/empty block for num " + n
              + " (got "
              + (blk.hasBlockHeader() ? blk.getBlockHeader().getRawData().getNumber() : "EMPTY")
              + ") -- is the reference node past " + to + "?");
        }
        byte[] raw = blk.toByteArray();
        out.writeInt(raw.length);
        out.write(raw);
        count++;
        bytes += raw.length;
        if (count % 200 == 0) {
          System.err.println("[OracleFetch] ...fetched to " + n + " (" + count + " blocks, "
              + (bytes / 1024) + " KiB)");
        }
      }
    }
    channel.shutdown().awaitTermination(10, TimeUnit.SECONDS);
    System.err.println("[OracleFetch] DONE: " + count + " blocks, " + (bytes / 1024)
        + " KiB, " + ((System.currentTimeMillis() - t0) / 1000) + "s -> " + outFile);
  }
}
