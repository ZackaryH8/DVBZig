package io.github.zackaryh8.dvbzig.tv;

import android.annotation.SuppressLint;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Keeps the app up to date from its GitHub releases.
 *
 * A release carries {@code dvbzig-tv.json}, naming the APK, its version code
 * and its SHA-256. A newer APK is downloaded, checked (hash, package, version,
 * and the same signing key as this app) and given to Android's installer,
 * which checks the signature again itself.
 *
 * Android 12 and later install an app's own update without asking, once the
 * app has installed itself before; that waits until the app is off screen.
 * Older versions always ask, so there the TV UI offers it.
 *
 * All state belongs to the main thread; network and disk work runs on one
 * background thread.
 */
final class Updater {
    interface Listener {
        void onUpdateState(JSONObject state);

        /** Show Android's own "update this app?" screen. */
        void onInstallPrompt(Intent prompt);
    }

    private static final String TAG = "DVBZigUpdate";
    static final String ACTION_STATUS = "io.github.zackaryh8.dvbzig.tv.UPDATE_STATUS";
    private static final String PREFS = "dvbzig-tv-update";
    private static final String KEY_AUTOMATIC = "automatic";
    private static final String KEY_CHECKED_AT = "checked-at";
    private static final long CHECK_EVERY_MS = 24 * 60 * 60 * 1000L;
    /** Let the first channel tune before using the network. */
    private static final long START_DELAY_MS = 20_000;
    /** How long the app must be off screen before a silent install closes it. */
    private static final long BACKGROUND_DELAY_MS = 5_000;
    private static final long PROMPT_RESULT_MS = 60_000;
    private static final int MAX_MANIFEST_BYTES = 64 * 1024;
    private static final long MAX_APK_BYTES = 256L * 1024 * 1024;

    @SuppressLint("StaticFieldLeak") // Holds the application context only.
    private static Updater instance;

    static Updater get(Context context) {
        if (instance == null) instance = new Updater(context.getApplicationContext());
        return instance;
    }

    /** What a release offers. */
    private static final class Offer {
        int versionCode;
        String versionName;
        String apk;
        String sha256;
        long size;
    }

    private final Context context;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService work = Executors.newSingleThreadExecutor();
    private final Runnable periodic = this::periodicCheck;
    private final Runnable silentInstall = this::installQuietly;

    private Listener listener;
    private boolean foreground;
    private String status = "idle";
    private String message;
    private int progress;
    private Offer ready;
    /** The installer session in progress, or -1. */
    private int session = -1;
    private boolean sessionQuiet;
    /** Android wanted to ask, so stop trying to install quietly this run. */
    private boolean quietRefused;

    private Updater(Context context) {
        this.context = context;
        if (!enabled()) return;
        // Left by an install the app did not live to see the end of.
        PackageInstaller installer = context.getPackageManager().getPackageInstaller();
        for (PackageInstaller.SessionInfo old : installer.getMySessions()) abandon(old.getSessionId());
    }

    /** False in a build that could not install what is published. */
    static boolean enabled() {
        return !BuildConfig.UPDATE_MANIFEST.isEmpty();
    }

    // ---- what the activity and the page drive ----------------------------

    void start(Listener owner) {
        listener = owner;
        foreground = true;
        main.removeCallbacks(silentInstall);
        main.removeCallbacks(periodic);
        if (enabled()) main.postDelayed(periodic, START_DELAY_MS);
        publish();
    }

    /** The app has left the screen. {@code quietly} is false while another screen of ours is up. */
    void stop(boolean quietly) {
        foreground = false;
        main.removeCallbacks(periodic);
        if (quietly && canInstallQuietly()) main.postDelayed(silentInstall, BACKGROUND_DELAY_MS);
    }

    void detach(Listener owner) {
        if (listener == owner) listener = null;
    }

    boolean automatic() {
        return prefs().getBoolean(KEY_AUTOMATIC, true);
    }

    void setAutomatic(boolean automatic) {
        prefs().edit().putBoolean(KEY_AUTOMATIC, automatic).apply();
        if (automatic && foreground) {
            main.removeCallbacks(periodic);
            main.post(periodic);
        }
        publish();
    }

    void check() {
        if (!enabled() || busy()) return;
        set("checking", null);
        work.execute(this::checkAndDownload);
    }

    /** The viewer chose to install; Android may still ask them to confirm. */
    void install() {
        if (ready == null || busy()) return;
        beginInstall(false);
    }

    void publish() {
        if (listener == null) return;
        JSONObject state = new JSONObject();
        try {
            state.put("enabled", enabled());
            state.put("version", BuildConfig.VERSION_NAME);
            state.put("automatic", automatic());
            state.put("status", status);
            state.put("progress", progress);
            state.put("installsQuietly", canInstallQuietly());
            if (ready != null) state.put("available", ready.versionName);
            if (message != null) state.put("message", message);
        } catch (JSONException impossible) {
            return;
        }
        listener.onUpdateState(state);
    }

    private SharedPreferences prefs() {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    private boolean busy() {
        return status.equals("checking") || status.equals("downloading") || status.equals("installing");
    }

    private void set(String next, String detail) {
        status = next;
        message = detail;
        publish();
    }

    private void periodicCheck() {
        main.removeCallbacks(periodic);
        if (!foreground || !automatic()) return;
        long now = System.currentTimeMillis();
        long since = now - prefs().getLong(KEY_CHECKED_AT, 0);
        // A clock that went backwards must not stop checks.
        boolean due = since < 0 || since >= CHECK_EVERY_MS;
        // A downloaded update is remembered only as a file, so a fresh process
        // looks again straight away; that costs one small request.
        if (ready == null && (due || apkFile().exists())) check();
        main.postDelayed(periodic, 60 * 60 * 1000L);
    }

    // ---- background thread: check, download, verify ------------------------

    private void checkAndDownload() {
        try {
            Offer offer = fetchOffer();
            prefs().edit().putLong(KEY_CHECKED_AT, System.currentTimeMillis()).apply();
            if (offer == null || offer.versionCode <= BuildConfig.VERSION_CODE) {
                apkFile().delete();
                main.post(() -> {
                    ready = null;
                    set("current", null);
                });
                return;
            }
            main.post(() -> {
                progress = 0;
                set("downloading", null);
            });
            File apk = apkFile();
            if (!apk.exists() || !sha256(apk).equals(offer.sha256)) download(offer, apk);
            String problem = problemWith(apk, offer);
            if (problem != null) {
                apk.delete();
                throw new IOException(problem);
            }
            Log.i(TAG, "Update " + offer.versionName + " is ready");
            main.post(() -> {
                ready = offer;
                set("ready", null);
                if (!foreground && canInstallQuietly()) main.postDelayed(silentInstall, BACKGROUND_DELAY_MS);
            });
        } catch (Exception failed) {
            Log.w(TAG, "Update check failed", failed);
            String detail = failed instanceof IOException && failed.getMessage() != null ? failed.getMessage() : failed.toString();
            main.post(() -> {
                ready = null;
                set("error", detail);
            });
        }
    }

    /** The newest release, or null when there is no release with an app in it. */
    private Offer fetchOffer() throws IOException, JSONException {
        HttpURLConnection connection = open(BuildConfig.UPDATE_MANIFEST);
        try {
            int code = connection.getResponseCode();
            if (code == 404) return null;
            if (code != 200) throw new IOException("The update site answered HTTP " + code + ".");
            ByteArrayOutputStream body = new ByteArrayOutputStream();
            try (InputStream in = connection.getInputStream()) {
                byte[] buffer = new byte[4096];
                int read;
                while ((read = in.read(buffer)) > 0) {
                    body.write(buffer, 0, read);
                    if (body.size() > MAX_MANIFEST_BYTES) throw new IOException("The update information is too large.");
                }
            }
            JSONObject json = new JSONObject(new String(body.toByteArray(), StandardCharsets.UTF_8));
            Offer offer = new Offer();
            offer.versionCode = json.getInt("versionCode");
            offer.versionName = json.getString("versionName");
            offer.sha256 = json.getString("sha256").toLowerCase(Locale.ROOT);
            offer.size = json.getLong("size");
            // Relative to the manifest, or absolute; a release names its own
            // tag so a release published mid-download cannot swap the file.
            offer.apk = new URL(new URL(BuildConfig.UPDATE_MANIFEST), json.getString("apk")).toString();
            if (json.optInt("minSdk", 0) > Build.VERSION.SDK_INT) return null;
            if (offer.size <= 0 || offer.size > MAX_APK_BYTES) throw new IOException("The update has an impossible size.");
            return offer;
        } finally {
            connection.disconnect();
        }
    }

    private void download(Offer offer, File apk) throws Exception {
        File dir = apk.getParentFile();
        if (dir != null && !dir.isDirectory() && !dir.mkdirs()) throw new IOException("No room to download the update.");
        apk.delete();
        if (dir != null && dir.getUsableSpace() < offer.size * 2) throw new IOException("Not enough free space to download the update.");
        File partial = new File(dir, "update.part");
        HttpURLConnection connection = open(offer.apk);
        try {
            int code = connection.getResponseCode();
            if (code != 200) throw new IOException("Downloading the update failed: HTTP " + code + ".");
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            long done = 0;
            int shown = 0;
            try (InputStream in = connection.getInputStream(); OutputStream out = new FileOutputStream(partial)) {
                byte[] buffer = new byte[65536];
                int read;
                while ((read = in.read(buffer)) > 0) {
                    done += read;
                    if (done > offer.size) throw new IOException("The update is larger than it should be.");
                    digest.update(buffer, 0, read);
                    out.write(buffer, 0, read);
                    int percent = (int) (done * 100 / offer.size);
                    if (percent >= shown + 5) {
                        shown = percent;
                        main.post(() -> {
                            progress = percent;
                            publish();
                        });
                    }
                }
            }
            if (done != offer.size || !hex(digest.digest()).equals(offer.sha256)) {
                throw new IOException("The update was damaged while downloading.");
            }
            if (!partial.renameTo(apk)) throw new IOException("The update could not be saved.");
        } finally {
            connection.disconnect();
            partial.delete();
        }
    }

    /** Why this file must not be installed, or null when it is good. */
    @SuppressLint("PackageManagerGetSignatures")
    @SuppressWarnings("deprecation") // GET_SIGNING_CERTIFICATES ignores APK files on Android 9.
    private String problemWith(File apk, Offer offer) throws PackageManager.NameNotFoundException {
        PackageManager packages = context.getPackageManager();
        PackageInfo info = packages.getPackageArchiveInfo(apk.getPath(), PackageManager.GET_SIGNATURES);
        if (info == null) return "The update is not a valid app.";
        if (!context.getPackageName().equals(info.packageName)) return "The update is for a different app.";
        if (info.versionCode != offer.versionCode || info.versionCode <= BuildConfig.VERSION_CODE) return "The update is not the version it claims to be.";
        PackageInfo self = packages.getPackageInfo(context.getPackageName(), PackageManager.GET_SIGNATURES);
        if (info.signatures == null || info.signatures.length == 0
                || !new HashSet<Signature>(Arrays.asList(info.signatures)).equals(new HashSet<Signature>(Arrays.asList(self.signatures)))) {
            return "The update is signed with a different key. Remove DVBZig TV and install the new version by hand.";
        }
        return null;
    }

    private static HttpURLConnection open(String address) throws IOException {
        // Plain HTTP is for trying updates out in a debug build only.
        if (!BuildConfig.DEBUG && !"https".equals(Uri.parse(address).getScheme())) throw new IOException("Updates must come over HTTPS.");
        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setConnectTimeout(15_000);
        connection.setReadTimeout(30_000);
        connection.setUseCaches(false);
        connection.setRequestProperty("User-Agent", "DVBZigTV-Android/" + BuildConfig.VERSION_NAME);
        return connection;
    }

    private File apkFile() {
        return new File(new File(context.getCacheDir(), "update"), "update.apk");
    }

    private static String sha256(File file) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        try (InputStream in = new FileInputStream(file)) {
            byte[] buffer = new byte[65536];
            int read;
            while ((read = in.read(buffer)) > 0) digest.update(buffer, 0, read);
        }
        return hex(digest.digest());
    }

    private static String hex(byte[] bytes) {
        StringBuilder text = new StringBuilder();
        for (byte b : bytes) text.append(String.format(Locale.ROOT, "%02x", b));
        return text.toString();
    }

    // ---- installing --------------------------------------------------------

    /** Android will replace the app without asking: it last installed itself, on Android 12 or later. */
    private boolean canInstallQuietly() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || quietRefused || !automatic()) return false;
        try {
            return context.getPackageName().equals(
                    context.getPackageManager().getInstallSourceInfo(context.getPackageName()).getInstallingPackageName());
        } catch (PackageManager.NameNotFoundException impossible) {
            return false;
        }
    }

    private void installQuietly() {
        if (foreground || ready == null || busy() || !canInstallQuietly()) return;
        beginInstall(true);
    }

    private void beginInstall(boolean quiet) {
        sessionQuiet = quiet;
        set("installing", null);
        Offer offer = ready;
        work.execute(() -> {
            int id = -1;
            try {
                File apk = apkFile();
                // Cache files can be cleared, and this is the last look before installing.
                if (!apk.exists() || !sha256(apk).equals(offer.sha256)) throw new IOException("The downloaded update has gone. Check again.");
                PackageInstaller installer = context.getPackageManager().getPackageInstaller();
                PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL);
                params.setAppPackageName(context.getPackageName());
                params.setSize(apk.length());
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED);
                }
                id = installer.createSession(params);
                int created = id;
                try (PackageInstaller.Session open = installer.openSession(id)) {
                    try (InputStream in = new FileInputStream(apk); OutputStream out = open.openWrite("dvbzig-tv.apk", 0, apk.length())) {
                        byte[] buffer = new byte[65536];
                        int read;
                        while ((read = in.read(buffer)) > 0) out.write(buffer, 0, read);
                        open.fsync(out);
                    }
                    Intent status = new Intent(context, UpdateReceiver.class).setAction(ACTION_STATUS);
                    int flags = PendingIntent.FLAG_UPDATE_CURRENT;
                    // The installer fills in the result, so it must be mutable.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) flags |= PendingIntent.FLAG_MUTABLE;
                    PendingIntent callback = PendingIntent.getBroadcast(context, created, status, flags);
                    main.post(() -> session = created);
                    open.commit(callback.getIntentSender());
                }
            } catch (Exception failed) {
                Log.w(TAG, "Installing the update failed", failed);
                if (id >= 0) abandon(id);
                String detail = failed instanceof IOException && failed.getMessage() != null ? failed.getMessage() : failed.toString();
                main.post(() -> {
                    session = -1;
                    ready = null;
                    set("error", detail);
                });
            }
        });
    }

    /** From {@link UpdateReceiver}, on the main thread. A success never gets here: Android stops the app first. */
    void onInstallStatus(Intent result) {
        int id = result.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1);
        if (session < 0 || id != session) return;
        int code = result.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
        if (code == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            Intent prompt = promptFrom(result);
            if (sessionQuiet || listener == null || prompt == null) {
                // Off screen there is nobody to ask: offer it next time instead.
                if (sessionQuiet) quietRefused = true;
                session = -1;
                abandon(id);
                set("ready", null);
                return;
            }
            listener.onInstallPrompt(prompt);
            return;
        }
        session = -1;
        if (code == PackageInstaller.STATUS_SUCCESS) {
            set("current", null);
        } else if (code == PackageInstaller.STATUS_FAILURE_ABORTED) {
            set("ready", null); // Cancelled on Android's own screen; still there to try again.
        } else {
            String detail = result.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
            Log.w(TAG, "Android refused the update: " + code + " " + detail);
            ready = null;
            set("error", "Android could not install the update" + (detail == null ? "." : ": " + detail));
        }
    }

    /**
     * Android's prompt has closed. Normally a result follows; some devices
     * send none when the prompt is dismissed, so give up waiting eventually.
     */
    void promptClosed() {
        int waiting = session;
        if (waiting < 0) return;
        main.postDelayed(() -> {
            if (session != waiting) return;
            session = -1;
            abandon(waiting);
            set("ready", null);
        }, PROMPT_RESULT_MS);
    }

    /** Android's prompt could not be shown. */
    void promptFailed() {
        if (session >= 0) abandon(session);
        session = -1;
        set("error", "Android's install screen could not be opened.");
    }

    @SuppressWarnings("deprecation") // The typed getter is new in Android 13.
    private static Intent promptFrom(Intent result) {
        return (Intent) result.getParcelableExtra(Intent.EXTRA_INTENT);
    }

    private void abandon(int id) {
        try {
            context.getPackageManager().getPackageInstaller().abandonSession(id);
        } catch (RuntimeException gone) {
            // Already finished.
        }
    }
}
