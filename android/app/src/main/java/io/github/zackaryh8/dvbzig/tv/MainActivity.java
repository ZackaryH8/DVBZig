package io.github.zackaryh8.dvbzig.tv;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Display;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.ServiceWorkerClient;
import android.webkit.ServiceWorkerController;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;

import androidx.annotation.OptIn;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.ui.AspectRatioFrameLayout;
import androidx.media3.ui.PlayerView;
import androidx.webkit.ScriptHandler;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.Collections;

/**
 * DVBZig TV for Android TV: the {@code /tv/} web UI in a transparent WebView
 * over a native ExoPlayer surface, joined by the {@code window.dvbzigTV}
 * bridge (protocol 1, see desktop/linux/README.md and docs/TV_APP.md).
 */
@OptIn(markerClass = UnstableApi.class)
public final class MainActivity extends Activity implements TvPlayer.Listener, Updater.Listener {
    private static final String TAG = "DVBZigTV";
    static final String EXTRA_SERVER = "server";
    private static final int REQUEST_SETUP = 1;
    private static final int REQUEST_INSTALL = 2;
    /** How long OK or BACK must be held to count as a hold rather than a press. */
    private static final long HOLD_MS = 600;
    /** The last channel's frame rate, so the display can be set as the app opens. */
    private static final String DISPLAY_PREFS = "display";
    private static final String FRAME_RATE = "frameRate";

    private static final String BRIDGE_SCRIPT = "(() => {\n"
            + "  if (window.dvbzigTV || !window.DVBZigAndroid) return;\n"
            + "  const host = window.DVBZigAndroid;\n"
            + "  const listeners = new Set();\n"
            + "  const updateListeners = new Set();\n"
            + "  const post = (message) => host.post(JSON.stringify(message));\n"
            + "  const markNative = () => document.documentElement.classList.add('dvbzig-native-video');\n"
            + "  if (document.documentElement) markNative();\n"
            + "  else document.addEventListener('DOMContentLoaded', markNative, { once: true });\n"
            + "  window.__dvbzigTVEvent = (event) => { for (const listener of listeners) listener(event); };\n"
            + "  window.__dvbzigTVUpdate = (state) => { for (const listener of updateListeners) listener(state); };\n"
            + "  window.__dvbzigTVRemote = (command) => {\n"
            + "    window.dispatchEvent(new CustomEvent('dvbzig-tv-remote', { detail: command }));\n"
            + "  };\n"
            + "  window.dvbzigTV = {\n"
            + "    protocolVersion: 1,\n"
            + "    capabilities: {\n"
            + "      platform: 'android-tv',\n"
            + "      videoPlane: { present: true, positionable: true, background: true },\n"
            + "      pip: true,\n"
            + "      audioTracks: true,\n"
            + "      subtitles: true,\n"
            + "      remote: { guide: 'Hold OK', home: 'Hold BACK', colourKeys: false, infoKey: false, keyboard: 'Press OK to type' },\n"
            + "    },\n"
            + "    play: (request) => { post({ type: 'play', request }); return Promise.resolve(); },\n"
            + "    stop: () => { post({ type: 'stop' }); return Promise.resolve(); },\n"
            + "    setVideoRect: (rect) => { post({ type: 'video-rect', rect }); return Promise.resolve(); },\n"
            + "    setSubtitles: (enabled) => { post({ type: 'subtitles', enabled: Boolean(enabled) }); return Promise.resolve(); },\n"
            + "    setAudioDescription: (enabled) => { post({ type: 'audio-description', enabled: Boolean(enabled) }); return Promise.resolve(); },\n"
            + "    openHostSettings: () => { post({ type: 'host-settings' }); return Promise.resolve(); },\n"
            + "    signedIn: () => { post({ type: 'signed-in' }); return Promise.resolve(); },\n"
            + "    appUpdates: {\n"
            + "      check: () => post({ type: 'update-check' }),\n"
            + "      install: () => post({ type: 'update-install' }),\n"
            + "      setAutomatic: (enabled) => post({ type: 'update-automatic', enabled: Boolean(enabled) }),\n"
            + "      subscribe: (listener) => {\n"
            + "        updateListeners.add(listener);\n"
            + "        post({ type: 'update-state' });\n"
            + "        return () => updateListeners.delete(listener);\n"
            + "      },\n"
            + "    },\n"
            + "    subscribe: (listener) => { listeners.add(listener); return () => listeners.delete(listener); },\n"
            + "  };\n"
            + "})();\n";

    private final Handler main = new Handler(Looper.getMainLooper());

    private FrameLayout root;
    private PlayerView video;
    private WebView web;
    private TvPlayer player;
    private Updater updater;
    /** Our own or Android's screen is over the app, so it has not been left. */
    private boolean subScreen;
    private BundledUi bundled;
    private String origin;
    /**
     * {@link #origin} was just picked in setup and is not the default yet:
     * it becomes the default when someone signs in (setup's step 2, the TV
     * UI's own sign-in page). Until then BACK there returns to step 1.
     */
    private boolean pairing;
    private ScriptHandler bridgeScript;

    /** The last channel asked for, replayed when the app comes back to the front. */
    private JSONObject currentRequest;
    private boolean resumeOnStart;
    private boolean pageFailed;

    private boolean backPressed;
    private boolean backHeld;
    /** OK's key-down, held back until we know it is a press and not a hold. */
    private KeyEvent okDown;
    private boolean okHeld;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        WebView.setWebContentsDebuggingEnabled((getApplicationInfo().flags & android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0);
        buildViews();
        player = new TvPlayer(this, video, this);
        updater = Updater.get(this);
        // Switch the refresh rate now, while the app is opening, rather than
        // blanking the screen a moment after the first channel starts.
        float lastRate = getSharedPreferences(DISPLAY_PREFS, Context.MODE_PRIVATE).getFloat(FRAME_RATE, 0f);
        if (lastRate > 0) matchDisplay(lastRate);

        String requested = Server.normalise(getIntent().getStringExtra(EXTRA_SERVER));
        if (requested != null) Server.save(this, requested);
        origin = Server.saved(this);
        if (origin == null) openSetup(null);
        else load();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        String requested = Server.normalise(intent.getStringExtra(EXTRA_SERVER));
        if (requested != null && !requested.equals(origin)) {
            Server.save(this, requested);
            origin = requested;
            pairing = false;
            load();
        }
    }

    private void buildViews() {
        root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);

        video = new PlayerView(this);
        video.setUseController(false);
        video.setResizeMode(AspectRatioFrameLayout.RESIZE_MODE_FIT);
        video.setShutterBackgroundColor(Color.BLACK);
        video.setFocusable(false);
        video.setDescendantFocusability(ViewGroup.FOCUS_BLOCK_DESCENDANTS);
        video.setVisibility(View.INVISIBLE);
        root.addView(video, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        addWebView();
        setContentView(root);
    }

    private void addWebView() {
        web = new WebView(this);
        web.setBackgroundColor(Color.TRANSPARENT);
        web.setFocusable(true);
        web.setFocusableInTouchMode(true);
        // The page draws its own focus; without this Android TV outlines the
        // whole focused WebView, a thin grey frame round the picture.
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
            web.setDefaultFocusHighlightEnabled(false);
        }
        root.addView(web, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
    }

    /**
     * Android stopped the page's renderer, usually to free memory on a small
     * TV box. That WebView can never draw again, so swap in a new one and
     * load the UI afresh rather than let the app crash.
     */
    private void replaceWebView() {
        if (isFinishing() || isDestroyed()) return;
        Log.w(TAG, "The web renderer stopped; loading the TV UI again");
        root.removeView(web);
        web.destroy();
        bridgeScript = null; // Belonged to the old WebView.
        addWebView();
        if (origin != null) load();
    }

    @SuppressLint({"SetJavaScriptEnabled", "JavascriptInterface"})
    private void load() {
        player.stop();
        currentRequest = null;
        hideVideo();
        pageFailed = false;

        boolean documentStart = WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT);
        bundled = new BundledUi(getAssets(), origin, documentStart ? null : BRIDGE_SCRIPT);

        WebSettings settings = web.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setMediaPlaybackRequiresUserGesture(false);
        // The UI sizes itself in container units; a system font scale would break it.
        settings.setTextZoom(100);
        settings.setSupportZoom(false);
        settings.setUserAgentString(settings.getUserAgentString() + " DVBZigTV-Android/" + BuildConfigInfo.VERSION);
        CookieManager.getInstance().setAcceptCookie(true);

        web.removeJavascriptInterface("DVBZigAndroid");
        web.addJavascriptInterface(new Bridge(), "DVBZigAndroid");
        if (documentStart) {
            // Scoped to the paired server; replaced when the server changes.
            if (bridgeScript != null) bridgeScript.remove();
            bridgeScript = WebViewCompat.addDocumentStartJavaScript(web, BRIDGE_SCRIPT, Collections.singleton(origin));
        }

        web.setWebViewClient(new WebViewClient() {
            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                return bundled.intercept(request.getUrl(), request.getMethod());
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                // The bridge must never be offered to another site.
                return !Server.sameOrigin(request.getUrl(), origin);
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (!request.isForMainFrame()) return;
                pageFailed = true;
                openSetup(pageError(error));
            }

            @Override
            public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                // Straight away: the old WebView must not be used again.
                if (view == web) replaceWebView();
                return true;
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                web.requestFocus();
            }
        });
        if (android.os.Build.VERSION.SDK_INT >= 24) {
            ServiceWorkerController.getInstance().setServiceWorkerClient(new ServiceWorkerClient() {
                @Override
                public WebResourceResponse shouldInterceptRequest(WebResourceRequest request) {
                    return bundled.intercept(request.getUrl(), request.getMethod());
                }
            });
        }
        String url = Server.uiUrl(origin) + (pairing ? "?pairing=1" : "");
        Log.i(TAG, "Loading " + url);
        web.loadUrl(url);
        web.requestFocus();
    }

    /** The TV UI is bundled, so this is rare: something it needs from the server failed. */
    private String pageError(WebResourceError error) {
        Uri server = Uri.parse(origin);
        String host = server.getHost() == null ? origin : server.getHost();
        switch (error.getErrorCode()) {
            case WebViewClient.ERROR_HOST_LOOKUP:
                return "This TV cannot find a server called " + host + ". Check the name, or use the server's IP address.";
            case WebViewClient.ERROR_CONNECT:
                return "DVBZig is not answering at " + host + ". Check that the server is switched on and on the same network as this TV.";
            case WebViewClient.ERROR_TIMEOUT:
                return "Nothing answered at " + host + ". Check that the server is switched on and that the address is right.";
            case WebViewClient.ERROR_FAILED_SSL_HANDSHAKE:
                return "The secure connection to " + host + " failed. Use the plain http:// address instead.";
            default:
                CharSequence description = error.getDescription();
                return "The TV app could not load from " + host + (description == null ? "." : " (" + description + ").");
        }
    }

    private void openSetup(String error) {
        Intent intent = new Intent(this, SetupActivity.class);
        // The default server, not one still being set up.
        String saved = Server.saved(this);
        if (saved != null) intent.putExtra(SetupActivity.EXTRA_CURRENT, saved);
        if (error != null) intent.putExtra(SetupActivity.EXTRA_ERROR, error);
        subScreen = true;
        startActivityForResult(intent, REQUEST_SETUP);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        subScreen = false;
        if (requestCode == REQUEST_INSTALL) updater.promptClosed();
        if (requestCode != REQUEST_SETUP) return;
        String chosen = resultCode == RESULT_OK && data != null ? data.getStringExtra(EXTRA_SERVER) : null;
        String saved = Server.saved(this);
        if (chosen != null) {
            // Step 2 is signing in; the default server stays as it is until then.
            pairing = !chosen.equals(saved);
            origin = chosen;
            load();
        } else if (pairing) {
            // Backed out of setting up: back to the default server, if there is one.
            pairing = false;
            origin = saved;
            if (origin == null) finish();
            else load();
        } else if (origin == null || pageFailed) {
            finish();
        }
    }

    // ---- bridge: JavaScript → host ------------------------------------

    private final class Bridge {
        @JavascriptInterface
        public void post(String json) {
            main.post(() -> handle(json));
        }
    }

    private void handle(String json) {
        // Only the paired server's page may drive the player.
        if (!Server.sameOrigin(Uri.parse(String.valueOf(web.getUrl())), origin)) return;
        JSONObject message;
        try {
            message = new JSONObject(json);
        } catch (JSONException invalid) {
            emit("error", "The TV host received an invalid web-player command.");
            return;
        }
        switch (message.optString("type")) {
            case "play": {
                JSONObject request = message.optJSONObject("request");
                String url = request == null ? null : request.optString("streamUrl", null);
                Uri uri = url == null ? null : Uri.parse(url);
                if (uri == null || !Server.sameOrigin(uri, origin) || uri.getPath() == null
                        || !uri.getPath().startsWith("/api/v1/channels/")) {
                    emit("error", "The TV app refused a stream outside its paired DVBZig server.");
                    return;
                }
                currentRequest = new JSONObject();
                try {
                    currentRequest.put("channelId", request.optString("channelId"));
                    currentRequest.put("channelName", request.optString("channelName"));
                    currentRequest.put("streamUrl", url);
                } catch (JSONException ignored) {
                    // Strings into a fresh object cannot fail.
                }
                startPlayback();
                return;
            }
            case "stop":
                currentRequest = null;
                player.stop();
                hideVideo();
                getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                return;
            case "video-rect":
                applyRect(message.optJSONObject("rect"));
                return;
            case "subtitles":
                player.setSubtitles(message.optBoolean("enabled"));
                return;
            case "audio-description":
                player.setAudioDescription(message.optBoolean("enabled"));
                return;
            case "host-settings":
                openSetup(null);
                return;
            case "signed-in":
                if (pairing) {
                    pairing = false;
                    Server.save(this, origin);
                    Log.i(TAG, "Signed in: " + origin + " is now the default server");
                }
                return;
            case "update-state":
                updater.publish();
                return;
            case "update-check":
                updater.check();
                return;
            case "update-install":
                updater.install();
                return;
            case "update-automatic":
                updater.setAutomatic(message.optBoolean("enabled"));
                return;
            default:
                emit("error", "The TV app received an unknown player command.");
        }
    }

    private void startPlayback() {
        String url = currentRequest.optString("streamUrl");
        // ExoPlayer has its own HTTP stack, so hand it the WebView's session.
        String cookie = CookieManager.getInstance().getCookie(url);
        player.play(url, cookie);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }

    private void applyRect(JSONObject rect) {
        if (rect == null) {
            hideVideo();
            emit("error", "The TV app received an invalid video rectangle.");
            return;
        }
        double x = rect.optDouble("x", Double.NaN);
        double y = rect.optDouble("y", Double.NaN);
        double w = rect.optDouble("width", Double.NaN);
        double h = rect.optDouble("height", Double.NaN);
        if (Double.isNaN(x) || Double.isNaN(y) || Double.isNaN(w) || Double.isNaN(h)
                || Double.isInfinite(x + y + w + h) || w < 0 || h < 0) {
            hideVideo();
            emit("error", "The TV app received an invalid video rectangle.");
            return;
        }
        if (!rect.optBoolean("visible", false)) {
            hideVideo();
            return;
        }
        // CSS pixels → device pixels; the page uses width=device-width at scale 1.
        float density = getResources().getDisplayMetrics().density;
        int stageW = root.getWidth();
        int stageH = root.getHeight();
        int left = clamp((int) Math.floor(x * density), 0, stageW);
        int top = clamp((int) Math.floor(y * density), 0, stageH);
        int right = clamp((int) Math.ceil((x + w) * density), 0, stageW);
        int bottom = clamp((int) Math.ceil((y + h) * density), 0, stageH);
        if (stageW > 0 && (right - left <= 0 || bottom - top <= 0)) {
            hideVideo();
            return;
        }
        FrameLayout.LayoutParams params;
        if (stageW == 0 || (left == 0 && top == 0 && right >= stageW && bottom >= stageH)) {
            params = new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
        } else {
            params = new FrameLayout.LayoutParams(right - left, bottom - top);
            params.leftMargin = left;
            params.topMargin = top;
        }
        video.setLayoutParams(params);
        video.setVisibility(View.VISIBLE);
    }

    private static int clamp(int value, int low, int high) {
        return Math.max(low, Math.min(high, value));
    }

    private void hideVideo() {
        video.setVisibility(View.INVISIBLE);
    }

    // ---- bridge: host → JavaScript ------------------------------------

    @Override
    public void onState(String state, String error) {
        if ("error".equals(state) || "ended".equals(state)) {
            hideVideo();
            getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        }
        emit(state, error);
    }

    @Override
    public void onFrameRate(double framesPerSecond) {
        SharedPreferences prefs = getSharedPreferences(DISPLAY_PREFS, Context.MODE_PRIVATE);
        if (prefs.getFloat(FRAME_RATE, 0f) != (float) framesPerSecond) {
            prefs.edit().putFloat(FRAME_RATE, (float) framesPerSecond).apply();
        }
        matchDisplay(framesPerSecond);
    }

    /**
     * Ask for the refresh rate that suits the broadcast, at the resolution the
     * TV is already using. Android puts the display back when the app leaves
     * the screen.
     */
    private void matchDisplay(double framesPerSecond) {
        Display display = getWindowManager().getDefaultDisplay();
        if (display == null) return;
        Display.Mode current = display.getMode();
        Display.Mode[] supported = display.getSupportedModes();
        DisplayRate.Mode[] modes = new DisplayRate.Mode[supported.length];
        for (int i = 0; i < supported.length; i++) modes[i] = mode(supported[i]);
        int id = DisplayRate.choose(mode(current), modes, framesPerSecond);
        if (id < 0) return;
        WindowManager.LayoutParams params = getWindow().getAttributes();
        if (params.preferredDisplayModeId == id) return;
        Log.i(TAG, String.format(java.util.Locale.ROOT, "%.3f fps: asking for display mode %d instead of %d (%.3f Hz)",
                framesPerSecond, id, current.getModeId(), current.getRefreshRate()));
        params.preferredDisplayModeId = id;
        getWindow().setAttributes(params);
    }

    private static DisplayRate.Mode mode(Display.Mode mode) {
        return new DisplayRate.Mode(mode.getModeId(), mode.getPhysicalWidth(), mode.getPhysicalHeight(), mode.getRefreshRate());
    }

    private void emit(String state, String error) {
        JSONObject payload = new JSONObject();
        try {
            payload.put("state", state);
            if (currentRequest != null) payload.put("request", currentRequest);
            if (error != null) payload.put("error", new JSONObject().put("message", error));
        } catch (JSONException ignored) {
            return;
        }
        web.evaluateJavascript("window.__dvbzigTVEvent?.(" + payload + ");", null);
    }

    @Override
    public void onUpdateState(JSONObject state) {
        web.evaluateJavascript("window.__dvbzigTVUpdate?.(" + state + ");", null);
    }

    @Override
    public void onInstallPrompt(Intent prompt) {
        try {
            subScreen = true;
            startActivityForResult(prompt, REQUEST_INSTALL);
        } catch (RuntimeException unavailable) {
            subScreen = false;
            updater.promptFailed();
        }
    }

    private void remote(String type, String value) {
        JSONObject command = new JSONObject();
        try {
            command.put("type", type);
            if (value != null) command.put("value", value);
        } catch (JSONException ignored) {
            return;
        }
        web.evaluateJavascript("window.__dvbzigTVRemote?.(" + command + ");", null);
    }

    // ---- the remote ----------------------------------------------------

    /**
     * Keys with no keyboard equivalent become remote commands. The D-pad,
     * OK and digits stay ordinary key events, so text boxes (sign-in)
     * still work and the UI's own keyboard handling sees arrows and Enter.
     */
    private static String commandFor(int keyCode) {
        switch (keyCode) {
            case KeyEvent.KEYCODE_GUIDE:
            // The Shield remote has no GUIDE key: play/pause opens the guide.
            case KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE:
            case KeyEvent.KEYCODE_MEDIA_PLAY:
            case KeyEvent.KEYCODE_TV_INPUT:
                return "guide";
            case KeyEvent.KEYCODE_INFO:
            case KeyEvent.KEYCODE_MEDIA_PAUSE:
                return "info";
            case KeyEvent.KEYCODE_MENU:
            case KeyEvent.KEYCODE_SETTINGS:
                return "home";
            case KeyEvent.KEYCODE_CHANNEL_UP:
            case KeyEvent.KEYCODE_PAGE_UP:
            case KeyEvent.KEYCODE_MEDIA_FAST_FORWARD:
            case KeyEvent.KEYCODE_MEDIA_NEXT:
                return "channel-up";
            case KeyEvent.KEYCODE_CHANNEL_DOWN:
            case KeyEvent.KEYCODE_PAGE_DOWN:
            case KeyEvent.KEYCODE_MEDIA_REWIND:
            case KeyEvent.KEYCODE_MEDIA_PREVIOUS:
                return "channel-down";
            case KeyEvent.KEYCODE_CAPTIONS:
                return "subtitles";
            case KeyEvent.KEYCODE_PROG_RED:
                return "red";
            case KeyEvent.KEYCODE_PROG_GREEN:
                return "green";
            case KeyEvent.KEYCODE_PROG_YELLOW:
                return "yellow";
            case KeyEvent.KEYCODE_PROG_BLUE:
                return "blue";
            default:
                return null;
        }
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        int code = event.getKeyCode();
        boolean down = event.getAction() == KeyEvent.ACTION_DOWN;

        if (code == KeyEvent.KEYCODE_BACK || code == KeyEvent.KEYCODE_ESCAPE) {
            if (origin == null || pageFailed) return super.dispatchKeyEvent(event);
            // Press: the UI's BACK. Hold: Home (the Shield remote has no HOME
            // key the app can see).
            if (down) {
                if (event.getRepeatCount() == 0) {
                    backPressed = true;
                    backHeld = false;
                } else if (backPressed && !backHeld && held(event)) {
                    backHeld = true;
                    remote("home", null);
                }
            } else if (event.getAction() == KeyEvent.ACTION_UP) {
                if (backPressed && !backHeld) remote("back", null);
                backPressed = false;
            }
            return true;
        }

        if (code == KeyEvent.KEYCODE_DPAD_CENTER || code == KeyEvent.KEYCODE_ENTER || code == KeyEvent.KEYCODE_NUMPAD_ENTER) {
            if (origin == null || pageFailed) return super.dispatchKeyEvent(event);
            // Press: an ordinary Enter for the page (forms included).
            // Hold: the TV Guide, since the Shield remote has no GUIDE key.
            if (down) {
                if (event.getRepeatCount() == 0) {
                    okDown = new KeyEvent(event);
                    okHeld = false;
                } else if (okDown != null && !okHeld && held(event)) {
                    okHeld = true;
                    remote("guide", null);
                }
                return true;
            }
            if (event.getAction() == KeyEvent.ACTION_UP) {
                KeyEvent pressed = okDown;
                okDown = null;
                if (okHeld || pressed == null) return true;
                if (!web.hasFocus()) web.requestFocus();
                // In a text box OK opens the on-screen keyboard, as it does
                // everywhere else on Android TV. Focusing a box from script
                // never shows it, and an Enter would only move on.
                if (web.onCheckIsTextEditor() && showKeyboard()) return true;
                super.dispatchKeyEvent(pressed);
                return super.dispatchKeyEvent(event);
            }
            return true;
        }

        if (code >= KeyEvent.KEYCODE_NUMPAD_0 && code <= KeyEvent.KEYCODE_NUMPAD_9) {
            if (down && event.getRepeatCount() == 0) remote("digit", String.valueOf(code - KeyEvent.KEYCODE_NUMPAD_0));
            return true;
        }

        String command = commandFor(code);
        if (command != null) {
            if (down && event.getRepeatCount() == 0) remote(command, null);
            return true;
        }
        if (!web.hasFocus()) web.requestFocus();
        return super.dispatchKeyEvent(event);
    }

    private boolean showKeyboard() {
        InputMethodManager keyboards = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        return keyboards != null && keyboards.showSoftInput(web, 0);
    }

    private static boolean held(KeyEvent event) {
        return event.isLongPress() || event.getEventTime() - event.getDownTime() >= HOLD_MS;
    }

    // ---- lifecycle -----------------------------------------------------

    @Override
    protected void onStart() {
        super.onStart();
        web.onResume();
        if (resumeOnStart && currentRequest != null) startPlayback();
        resumeOnStart = false;
        updater.start(this);
    }

    @Override
    protected void onStop() {
        // Give the tuner back while the app is not on screen.
        resumeOnStart = currentRequest != null && player.isActive();
        if (resumeOnStart) player.stop();
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        web.onPause();
        CookieManager.getInstance().flush();
        updater.stop(!subScreen);
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        updater.detach(this);
        player.release();
        web.destroy();
        super.onDestroy();
    }
}
