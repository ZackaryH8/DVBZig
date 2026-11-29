package io.github.zackaryh8.dvbzig.tv;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;

import java.net.HttpURLConnection;
import java.net.URL;
import java.util.Locale;

/** The paired DVBZig server: one origin such as {@code http://192.168.0.10:6565}. */
final class Server {
    static final int DEFAULT_PORT = 6565;
    private static final String PREFS = "dvbzig-tv";
    private static final String KEY_ORIGIN = "server-origin";

    private Server() {}

    static String saved(Context context) {
        return prefs(context).getString(KEY_ORIGIN, null);
    }

    static void save(Context context, String origin) {
        prefs(context).edit().putString(KEY_ORIGIN, origin).apply();
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /**
     * Turns what someone typed ("192.168.0.10", "dvbzig.lan:6565",
     * "http://host:6565/tv/") into a bare origin, or null if it is not one.
     */
    static String normalise(String typed) {
        if (typed == null) return null;
        String text = typed.trim();
        if (text.isEmpty()) return null;
        if (!text.contains("://")) text = "http://" + text;
        Uri uri = Uri.parse(text);
        String scheme = uri.getScheme() == null ? "" : uri.getScheme().toLowerCase(Locale.ROOT);
        String host = uri.getHost();
        if (!(scheme.equals("http") || scheme.equals("https")) || host == null || host.isEmpty()) return null;
        int port = uri.getPort();
        if (port < 0 && scheme.equals("http")) port = DEFAULT_PORT;
        String hostPart = host.contains(":") ? "[" + host + "]" : host;
        return scheme + "://" + hostPart + (port < 0 ? "" : ":" + port);
    }

    static String uiUrl(String origin) {
        return origin + "/tv/";
    }

    static boolean sameOrigin(Uri uri, String origin) {
        if (uri == null || origin == null) return false;
        String scheme = uri.getScheme();
        String host = uri.getHost();
        if (scheme == null || host == null) return false;
        Uri base = Uri.parse(origin);
        return scheme.equalsIgnoreCase(base.getScheme())
                && host.equalsIgnoreCase(base.getHost())
                && effectivePort(uri) == effectivePort(base);
    }

    private static int effectivePort(Uri uri) {
        if (uri.getPort() >= 0) return uri.getPort();
        return "https".equalsIgnoreCase(uri.getScheme()) ? 443 : 80;
    }

    /** Blocking: true when {@code /healthz} answers 200. Throws with a readable reason otherwise. */
    static void check(String origin) throws Exception {
        HttpURLConnection connection = (HttpURLConnection) new URL(origin + "/healthz").openConnection();
        connection.setConnectTimeout(4000);
        connection.setReadTimeout(4000);
        connection.setInstanceFollowRedirects(false);
        try {
            int code = connection.getResponseCode();
            if (code != 200) throw new Exception("HTTP " + code);
        } finally {
            connection.disconnect();
        }
    }
}
