package io.github.zackaryh8.dvbzig.tv;

import android.net.Uri;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/**
 * Finds DVBZig servers with one SSDP M-SEARCH. DVBZig answers as a UPnP
 * basic device with {@code SERVER: … DVBZig/x.y.z} and a LOCATION on its
 * HTTP port, which is the origin the TV UI is served from.
 */
final class Discovery {
    private Discovery() {}

    /** Blocking; returns origin → version (empty when not given), in the order they answered. */
    static Map<String, String> search(int timeoutMs) {
        Map<String, String> found = new LinkedHashMap<>();
        byte[] request = ("M-SEARCH * HTTP/1.1\r\n"
                + "HOST: 239.255.255.250:1900\r\n"
                + "MAN: \"ssdp:discover\"\r\n"
                + "MX: 1\r\n"
                + "ST: upnp:rootdevice\r\n\r\n").getBytes(StandardCharsets.US_ASCII);
        try (DatagramSocket socket = new DatagramSocket()) {
            InetAddress group = InetAddress.getByName("239.255.255.250");
            DatagramPacket packet = new DatagramPacket(request, request.length, group, 1900);
            socket.send(packet);
            socket.send(packet); // UDP: say it twice.
            long deadline = System.currentTimeMillis() + timeoutMs;
            byte[] buffer = new byte[2048];
            while (true) {
                long left = deadline - System.currentTimeMillis();
                if (left <= 0) break;
                socket.setSoTimeout((int) left);
                DatagramPacket reply = new DatagramPacket(buffer, buffer.length);
                try {
                    socket.receive(reply);
                } catch (SocketTimeoutException timeout) {
                    break;
                }
                String[] server = parse(new String(reply.getData(), 0, reply.getLength(), StandardCharsets.US_ASCII));
                if (server != null) found.putIfAbsent(server[0], server[1]);
            }
        } catch (Exception ignored) {
            // No network, or multicast is blocked: the person types the address.
        }
        return found;
    }

    /** {origin, version} from one SSDP reply, or null when it is not DVBZig. */
    static String[] parse(String reply) {
        String server = null;
        String location = null;
        for (String line : reply.split("\r\n")) {
            int colon = line.indexOf(':');
            if (colon <= 0) continue;
            String name = line.substring(0, colon).trim().toUpperCase(Locale.ROOT);
            String value = line.substring(colon + 1).trim();
            if (name.equals("SERVER")) server = value;
            else if (name.equals("LOCATION")) location = value;
        }
        int product = server == null ? -1 : server.toLowerCase(Locale.ROOT).indexOf("dvbzig/");
        if (product < 0 || location == null) return null;
        Uri uri = Uri.parse(location);
        if (uri.getHost() == null) return null;
        String origin = Server.normalise(uri.getScheme() + "://" + uri.getHost() + (uri.getPort() >= 0 ? ":" + uri.getPort() : ""));
        if (origin == null) return null;
        String version = server.substring(product + "dvbzig/".length()).split("[\\s,;]", 2)[0];
        return new String[] {origin, version};
    }
}
