// Adapter for the SDK's JInterface 1.13.2. OtpNode.deliver is package-private.
package com.ericsson.otp.erlang;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ConcurrentHashMap;

public final class KylixNode extends OtpNode {
    private static final DataOutputStream output = new DataOutputStream(System.out);
    private static final int LIMIT = 32 * 1024 * 1024;
    private final ConcurrentHashMap<Integer, OtpErlangPid> exported = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<OtpErlangPid, Integer> local = new ConcurrentHashMap<>();
    private final OtpMbox sender = createMbox();

    // Only accept peers inside this host/pod. Keep EPMD and the distribution
    // handshake in OTP, including its cookie authentication and tick handling.
    static final class Loopback extends OtpSocketTransportFactory {
        public OtpServerTransport createServerTransport(int port) throws IOException {
            ServerSocket socket = new ServerSocket(port, 128, InetAddress.getByName("127.0.0.1"));
            return new OtpServerTransport() {
                public int getLocalPort() { return socket.getLocalPort(); }
                public OtpTransport accept() throws IOException { return new OtpSocketTransport(socket.accept()); }
                public void close() throws IOException { socket.close(); }
            };
        }
    }

    private KylixNode(String name, String cookie) throws IOException {
        super(name, cookie, new Loopback());
        registerStatusHandler(new OtpNodeStatus() {
            public void remoteStatus(String peer, boolean up, Object info) {
                frame(up ? 'U' : 'D', 0, peer.getBytes(StandardCharsets.UTF_8));
            }
        });
    }

    private static synchronized void frame(int tag, int id, byte[] bytes) {
        try {
            if (bytes.length > LIMIT) return;
            output.writeByte(tag);
            output.writeInt(id);
            output.writeInt(bytes.length);
            output.write(bytes);
            output.flush();
        } catch (IOException e) {
            System.exit(1);
        }
    }

    // JInterface allocates its own PIDs, including the node creation number.
    // Keep ping/system mailboxes under OtpNode's normal dispatch.
    @Override boolean deliver(OtpMsg msg) {
        OtpErlangPid to = msg.getRecipientPid();
        Integer pid = to == null || local == null ? null : local.get(to);
        if (pid == null) return super.deliver(msg);
        try {
            OtpOutputStream reply = new OtpOutputStream();
            reply.write(131);
            reply.write_any(msg.getMsg());
            frame('M', pid, reply.toByteArray());
            return true;
        } catch (OtpErlangDecodeException e) {
            return false;
        }
    }

    private OtpErlangObject decode(byte[] bytes) throws OtpErlangDecodeException {
        return new OtpInputStream(bytes) {
            @Override public OtpErlangPid read_pid() throws OtpErlangDecodeException {
                int id = super.read_pid().id();
                return exported.computeIfAbsent(id, key -> {
                    OtpErlangPid wire = createPid();
                    local.put(wire, key);
                    return wire;
                });
            }
        }.read_any();
    }

    private static byte[] field(DataInputStream in) throws IOException {
        int size = in.readInt();
        if (size < 0 || size > LIMIT) throw new IOException("Invalid frame size");
        byte[] data = new byte[size];
        in.readFully(data);
        return data;
    }

    private static String text(DataInputStream in) throws IOException {
        return new String(field(in), StandardCharsets.UTF_8);
    }

    private void run(DataInputStream in) throws Exception {
        frame('R', 0, new byte[0]);
        for (int op; (op = in.read()) != -1;) {
            if (op == 'C') {
                OtpErlangPid pid = exported.remove(in.readInt());
                if (pid != null) local.remove(pid);
                continue;
            }
            String peer = text(in);
            if (!peer.matches("[^@]+@(127[.]0[.]0[.]1|localhost)")) throw new IOException("Non-local peer");
            if (op == 'K') {
                // Look in the EPMD first: a connection attempt to a node that
                // is not there may take long during catalog sweeps.
                boolean up = false;
                try {
                    up = OtpEpmd.lookupPort(new OtpPeer(peer)) > 0 && getConnection(peer) != null;
                } catch (IOException unavailable) {
                    // Without a local EPMD there are no peers.
                }
                if (!up) frame('D', 0, peer.getBytes(StandardCharsets.UTF_8));
            } else if (op == 'S') {
                sender.send(text(in), peer, decode(field(in)));
            } else {
                throw new IOException("Invalid operation");
            }
        }
    }

    public static void main(String[] args) throws Exception {
        DataInputStream in = new DataInputStream(new BufferedInputStream(System.in));
        KylixNode node = new KylixNode(args[0], text(in));
        try { node.run(in); } finally { node.close(); }
    }
}
