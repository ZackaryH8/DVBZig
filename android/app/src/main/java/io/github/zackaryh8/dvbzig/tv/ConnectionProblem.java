package io.github.zackaryh8.dvbzig.tv;

import java.net.ConnectException;
import java.net.NoRouteToHostException;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.util.Locale;

import javax.net.ssl.SSLException;

/**
 * Why DVBZig could not be reached or would not play, in words for whoever
 * is holding the remote. Plain Java with no Android types, so it can be
 * checked on a desktop JVM.
 */
final class ConnectionProblem extends Exception {
    ConnectionProblem(String message) {
        super(message);
    }

    static final String OFFLINE = "This TV is not connected to a network. Check the network cable or Wi-Fi.";

    /** A failed connection to {@code host} on {@code port}. */
    static String describe(Throwable error, String host, int port) {
        Throwable at = error;
        for (int depth = 0; at != null && depth < 8; depth++, at = at.getCause()) {
            if (at instanceof ConnectionProblem) return at.getMessage();
            if (at instanceof UnknownHostException) {
                return "This TV cannot find a server called " + host + ". Check the name, or use the server's IP address.";
            }
            if (at instanceof NoRouteToHostException) return unreachable(host);
            if (at instanceof SocketTimeoutException) return silent(host);
            if (at instanceof SSLException) {
                return "The secure connection to " + host + " failed. Use the plain http:// address instead.";
            }
            if (at instanceof ConnectException) {
                String text = String.valueOf(at.getMessage()).toLowerCase(Locale.ROOT);
                if (text.contains("econnrefused") || text.contains("connection refused")) {
                    return host + " is there, but nothing is accepting connections on port " + port
                            + ". Check that DVBZig is running and that the port is right.";
                }
                if (text.contains("ehostunreach") || text.contains("enetunreach") || text.contains("unreachable")) {
                    return unreachable(host);
                }
                if (text.contains("etimedout") || text.contains("timed out")) return silent(host);
            }
        }
        String detail = error.getMessage();
        return "Could not connect to " + host + " (" + (detail == null ? error.getClass().getSimpleName() : detail) + ").";
    }

    private static String unreachable(String host) {
        return "This TV cannot reach " + host + ". Check that the server is switched on and on the same network as this TV.";
    }

    private static String silent(String host) {
        return "Nothing answered at " + host + ". Check that the server is switched on and that the address is right.";
    }

    /** Something answered the setup check with {@code code}, but not as DVBZig. */
    static String forStatus(int code, String host) {
        switch (code) {
            case 421:
                return "DVBZig does not answer to the name " + host
                        + ". Use the server's IP address, or add the name to DVBZIG_ALLOWED_HOSTS.";
            case 502:
            case 503:
            case 504:
                return "The web server at " + host + " answered, but DVBZig behind it did not (HTTP " + code
                        + "). Check that DVBZig is running.";
            default:
                if (code >= 500) {
                    return "The server at " + host + " answered with an error (HTTP " + code + "). If it is DVBZig, check its log.";
                }
                return "Something answered at " + host + ", but it is not DVBZig (HTTP " + code
                        + "). Check the port: DVBZig uses " + Server.DEFAULT_PORT + " unless it was changed.";
        }
    }

    /**
     * DVBZig, or something in front of it, answered a stream request with
     * HTTP {@code code}. {@code hdhr} is HDHomeRun's error code header, empty
     * when absent, and {@code said} the {@code error} sentence of DVBZig's
     * JSON body, or null.
     */
    static String forStream(int code, String hdhr, String said) {
        if (said != null) {
            said = said.trim();
            while (said.endsWith(".")) said = said.substring(0, said.length() - 1);
            if (said.isEmpty()) said = null;
        }
        if (hdhr.startsWith("805")) return "Every tuner is busy right now. Try again when something else stops watching.";
        if (hdhr.startsWith("806")) return "The tuner could not pick up this channel. Check the aerial and the signal.";
        if (hdhr.startsWith("801")) {
            return said != null && said.contains("transmitter plan")
                    ? "This channel is not on the transmitters DVBZig is set up for. Rescan in the DVBZig console."
                    : "This channel is no longer broadcast. Rescan in the DVBZig console.";
        }
        switch (code) {
            case 401:
                return "DVBZig refused the stream. Try signing in again.";
            case 403:
                if (said != null && said.contains("TRUSTED_NETWORKS")) {
                    return "DVBZig only streams to its trusted networks, and this TV is not on one."
                            + " Add the TV's address to DVBZIG_TRUSTED_NETWORKS.";
                }
                break;
            case 404:
                return "DVBZig no longer has this channel. Rescan in the DVBZig console.";
            case 421:
                return "DVBZig does not answer to this server name. Use its IP address, or add the name to DVBZIG_ALLOWED_HOSTS.";
            case 502:
            case 503:
            case 504:
                if (said == null) {
                    return "The web server in front of DVBZig answered, but DVBZig did not (HTTP " + code + ").";
                }
                break;
            default:
                break;
        }
        if (said != null) return "DVBZig could not play this channel: " + said + ".";
        return "DVBZig answered HTTP " + code + " for this channel.";
    }
}
