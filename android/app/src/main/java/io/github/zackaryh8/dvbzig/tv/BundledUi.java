package io.github.zackaryh8.dvbzig.tv;

import android.content.res.AssetManager;
import android.net.Uri;
import android.webkit.WebResourceResponse;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;

/**
 * Serves {@code <server>/tv/*} from the copy of the TV UI inside the APK.
 *
 * The page keeps the server's origin, so its relative {@code /api} calls,
 * session cookie and stream URLs work unchanged; only the static files come
 * from the app. That keeps the UI in step with this host's bridge whatever
 * build the server has. Anything not bundled (for example a locally supplied
 * font) falls through to the server.
 */
final class BundledUi {
    private static final Map<String, String> TYPES = new HashMap<>();

    static {
        TYPES.put("html", "text/html");
        TYPES.put("js", "text/javascript");
        TYPES.put("css", "text/css");
        TYPES.put("svg", "image/svg+xml");
        TYPES.put("png", "image/png");
        TYPES.put("json", "application/json");
        TYPES.put("webmanifest", "application/manifest+json");
        TYPES.put("woff2", "font/woff2");
        TYPES.put("woff", "font/woff");
        TYPES.put("ttf", "font/ttf");
        TYPES.put("otf", "font/otf");
    }

    /**
     * The installed shell has no offline mode, and a service worker would sit
     * between the page and these bundled files, so replace it with one that
     * removes itself.
     */
    private static final String RETIRING_SERVICE_WORKER =
            "self.addEventListener('install', () => self.skipWaiting());\n"
                    + "self.addEventListener('activate', (event) => event.waitUntil(self.registration.unregister()));\n";

    private final AssetManager assets;
    private final String origin;
    /** Inline bridge for WebViews without document-start scripts; null when not needed. */
    private final String inlineBridge;

    BundledUi(AssetManager assets, String origin, String inlineBridge) {
        this.assets = assets;
        this.origin = origin;
        this.inlineBridge = inlineBridge;
    }

    WebResourceResponse intercept(Uri url, String method) {
        if (!"GET".equalsIgnoreCase(method) || !Server.sameOrigin(url, origin)) return null;
        String path = url.getPath();
        if (path == null || !(path.equals("/tv") || path.startsWith("/tv/"))) return null;
        String relative = path.length() <= 4 ? "" : path.substring(4);
        if (relative.isEmpty()) relative = "index.html";
        if (relative.contains("..") || relative.startsWith("/")) return null;

        if (relative.equals("sw.js")) return response("text/javascript", RETIRING_SERVICE_WORKER.getBytes(StandardCharsets.UTF_8));

        byte[] body;
        try (InputStream in = assets.open("tv/" + relative)) {
            body = readAll(in);
        } catch (IOException missing) {
            return null;
        }
        String type = typeOf(relative);
        if (relative.equals("index.html") && inlineBridge != null) {
            String html = new String(body, StandardCharsets.UTF_8);
            html = html.replaceFirst("(?i)<head>", "<head><script>" + java.util.regex.Matcher.quoteReplacement(inlineBridge) + "</script>");
            body = html.getBytes(StandardCharsets.UTF_8);
        }
        return response(type, body);
    }

    private static WebResourceResponse response(String type, byte[] body) {
        boolean text = type.startsWith("text/") || type.contains("json") || type.contains("svg");
        WebResourceResponse response = new WebResourceResponse(type, text ? "utf-8" : null, new ByteArrayInputStream(body));
        Map<String, String> headers = new HashMap<>();
        headers.put("Cache-Control", "no-cache");
        response.setResponseHeaders(headers);
        return response;
    }

    private static String typeOf(String path) {
        int dot = path.lastIndexOf('.');
        String ext = dot < 0 ? "" : path.substring(dot + 1).toLowerCase(Locale.ROOT);
        String type = TYPES.get(ext);
        return type == null ? "application/octet-stream" : type;
    }

    private static byte[] readAll(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buffer = new byte[16384];
        int read;
        while ((read = in.read(buffer)) > 0) out.write(buffer, 0, read);
        return out.toByteArray();
    }
}
