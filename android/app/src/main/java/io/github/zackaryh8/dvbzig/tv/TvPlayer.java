package io.github.zackaryh8.dvbzig.tv;

import android.content.Context;
import android.graphics.Color;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;

import androidx.annotation.OptIn;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.datasource.HttpDataSource;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory;
import androidx.media3.exoplayer.video.VideoFrameMetadataListener;
import androidx.media3.extractor.ts.DefaultTsPayloadReaderFactory;
import androidx.media3.ui.PlayerView;

import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.List;
import java.util.Map;

/**
 * One ExoPlayer for DVBZig's raw broadcast MPEG-TS. No remuxing, no
 * transcoding: the stream is read straight from {@code /api/v1/channels/…/stream}.
 */
@OptIn(markerClass = UnstableApi.class)
final class TvPlayer {
    interface Listener {
        /** One of the bridge states: tuning, playing, buffering, paused, ended, idle, error. */
        void onState(String state, String error);

        /** The channel's pictures come at this many a second (25 or 50 on Freeview). Main thread. */
        void onFrameRate(double framesPerSecond);
    }

    private static final String USER_AGENT = "DVBZigTV-Android/" + BuildConfigInfo.VERSION;

    private final ExoPlayer player;
    private final AudioDescription description;
    private final DefaultHttpDataSource.Factory http;
    private final Listener listener;
    private boolean started;

    /*
     * After a channel change the picture is blocky, then freezes for a few
     * frames while the decoder settles. A black cover hides that, with sound
     * playing underneath, until frames are arriving at a steady rate.
     */
    /** Consecutive evenly spaced frames needed to lift the cover (~0.5 s at 25 fps). */
    private static final int STEADY_FRAMES = 12;
    /** A gap between frames longer than this is a stall, and the count restarts. */
    private static final long MAX_FRAME_GAP_NS = 100_000_000L;
    /** Lift the cover after this long whatever happens, so it is never stuck. */
    private static final long MAX_COVER_MS = 5000;

    private final Handler main = new Handler(Looper.getMainLooper());
    private final View cover;
    private final Runnable reveal = () -> setCovered(false);

    // Written on the main thread, read on the playback thread.
    private volatile boolean covering;
    private volatile boolean playing;
    private volatile boolean resetCadence;
    // Playback thread only.
    private long lastReleaseNs;
    private int steadyFrames;

    /*
     * The frame rate, measured from the pictures' timestamps: TS streams do not
     * state it in a way Media3 reads. Once per channel.
     */
    /** Evenly spaced frames needed to call the rate (~1 s at 25 fps). */
    private static final int RATE_FRAMES = 24;
    /** How far apart two frame intervals may be and still count as even. */
    private static final long RATE_JITTER_US = 2000;
    private volatile boolean measureRate;
    private volatile boolean resetRate;
    // Playback thread only.
    private long lastFrameUs = C.TIME_UNSET;
    private long intervalSumUs;
    private int intervals;

    TvPlayer(Context context, PlayerView view, Listener listener) {
        this.listener = listener;
        http = new DefaultHttpDataSource.Factory()
                .setUserAgent(USER_AGENT)
                .setConnectTimeoutMs(8000)
                // A tune can take a few seconds before the first packet.
                .setReadTimeoutMs(20000)
                .setAllowCrossProtocolRedirects(false);

        // Audio description needs its own decoding and mixing; see AudioDescription.
        description = new AudioDescription(context);

        // Start on the keyframe DVBZig primes the stream with, even when the
        // broadcaster does not mark it as an IDR picture. Waiting for a true
        // IDR did not stop the start-up blockiness, so the cover below hides
        // it instead and the channel change stays quick.
        int tsFlags = DefaultTsPayloadReaderFactory.FLAG_ALLOW_NON_IDR_KEYFRAMES
                | DefaultTsPayloadReaderFactory.FLAG_DETECT_ACCESS_UNITS;

        // Platform decoders first; FFmpeg covers MPEG-1 Layer II (SD channels)
        // and anything else the device cannot decode itself.
        DefaultRenderersFactory renderers = description.renderers()
                .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
                .setEnableDecoderFallback(true);

        // Short buffers: channel changes matter more than riding out a stall
        // on a wired home network.
        DefaultLoadControl load = new DefaultLoadControl.Builder()
                .setBufferDurationsMs(2500, 15000, 500, 1500)
                .setPrioritizeTimeOverSizeThresholds(true)
                .build();

        player = new ExoPlayer.Builder(context, renderers)
                .setMediaSourceFactory(new DefaultMediaSourceFactory(http, description.extractors(tsFlags)))
                .setTrackSelector(description.trackSelector())
                .setLoadControl(load)
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(C.USAGE_MEDIA)
                        .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                        .build(), true)
                .build();
        player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                .setPreferredAudioLanguage("en")
                .setPreferredTextLanguage("en")
                .build());
        player.addListener(new Player.Listener() {
            @Override
            public void onPlaybackStateChanged(int state) {
                report();
            }

            @Override
            public void onPlayWhenReadyChanged(boolean playWhenReady, int reason) {
                report();
            }

            @Override
            public void onIsPlayingChanged(boolean isPlaying) {
                playing = isPlaying;
            }

            @Override
            public void onPlayerError(PlaybackException error) {
                boolean wasPlaying = started;
                started = false;
                Log.e("DVBZig", "Playback error " + error.getErrorCodeName(), error);
                listener.onState("error", describe(error, wasPlaying));
            }
        });
        player.setVideoFrameMetadataListener(cadence);
        view.setPlayer(player);

        // Sits in the PlayerView's overlay, above the video surface, so it
        // follows the view whether it is full screen or the mini TV.
        cover = new View(context);
        cover.setBackgroundColor(Color.BLACK);
        cover.setVisibility(View.GONE);
        FrameLayout overlay = view.getOverlayFrameLayout();
        if (overlay != null) {
            overlay.addView(cover, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        }
    }

    private void setCovered(boolean covered) {
        main.removeCallbacks(reveal);
        covering = covered;
        if (covered) {
            resetCadence = true;
            main.postDelayed(reveal, MAX_COVER_MS);
        }
        cover.setVisibility(covered ? View.VISIBLE : View.GONE);
    }

    /** Runs on the playback thread for every frame sent to the screen. */
    private final VideoFrameMetadataListener cadence = (presentationTimeUs, releaseTimeNs, format, mediaFormat) -> {
        if (measureRate) measureRate(presentationTimeUs);
        if (!covering) return;
        if (resetCadence) {
            resetCadence = false;
            lastReleaseNs = 0;
            steadyFrames = 0;
        }
        long gap = releaseTimeNs - lastReleaseNs;
        lastReleaseNs = releaseTimeNs;
        // Frames drawn before playback starts, or after a stall, do not count.
        if (!playing || gap <= 0 || gap > MAX_FRAME_GAP_NS) {
            steadyFrames = 0;
            return;
        }
        if (++steadyFrames == STEADY_FRAMES) main.post(reveal);
    };

    /** Runs on the playback thread for every frame sent to the screen. */
    private void measureRate(long frameUs) {
        if (resetRate) {
            resetRate = false;
            lastFrameUs = C.TIME_UNSET;
            intervals = 0;
            intervalSumUs = 0;
        }
        long interval = lastFrameUs == C.TIME_UNSET ? 0 : frameUs - lastFrameUs;
        lastFrameUs = frameUs;
        // Above 200 fps or below 10 fps is a jump in the stream, not a rate.
        boolean even = interval > 5000 && interval < 100_000
                && (intervals == 0 || Math.abs(interval - intervalSumUs / intervals) <= RATE_JITTER_US);
        if (!even) {
            intervals = 0;
            intervalSumUs = 0;
            if (interval <= 5000 || interval >= 100_000) return;
        }
        intervalSumUs += interval;
        if (++intervals < RATE_FRAMES) return;
        measureRate = false;
        double rate = DisplayRate.frameRate((double) intervalSumUs / intervals);
        if (rate > 0) main.post(() -> listener.onFrameRate(rate));
    }

    void play(String url, String cookie) {
        http.setDefaultRequestProperties(cookie == null || cookie.isEmpty()
                ? Collections.emptyMap()
                : Collections.singletonMap("Cookie", cookie));
        started = false;
        description.newStream();
        resetRate = true;
        measureRate = true;
        setCovered(true);
        listener.onState("tuning", null);
        // Replacing the item goes straight from the old channel to buffering
        // the new one, with no idle in between for the UI to show.
        player.setMediaItem(MediaItem.fromUri(url));
        player.prepare();
        player.setPlayWhenReady(true);
    }

    void stop() {
        started = false;
        setCovered(false);
        player.stop();
        player.clearMediaItems();
    }

    /** Mix in the audio description track when the programme has one. */
    void setAudioDescription(boolean enabled) {
        description.setEnabled(enabled);
    }

    void setSubtitles(boolean enabled) {
        player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, !enabled)
                .build());
    }

    boolean isActive() {
        int state = player.getPlaybackState();
        return state == Player.STATE_BUFFERING || state == Player.STATE_READY;
    }

    void release() {
        main.removeCallbacks(reveal);
        player.release();
    }

    private void report() {
        switch (player.getPlaybackState()) {
            case Player.STATE_BUFFERING:
                // Before the first picture this is still the tune.
                listener.onState(started ? "buffering" : "tuning", null);
                break;
            case Player.STATE_READY:
                started = true;
                listener.onState(player.getPlayWhenReady() ? "playing" : "paused", null);
                break;
            case Player.STATE_ENDED:
                started = false;
                listener.onState("ended", null);
                break;
            case Player.STATE_IDLE:
            default:
                // Errors are reported by onPlayerError; a plain stop is idle.
                if (player.getPlayerError() == null) listener.onState("idle", null);
                break;
        }
    }

    /** The innermost cause, so a generic code such as FAILED_RUNTIME_CHECK says what failed. */
    private static String cause(Throwable error) {
        Throwable root = error.getCause();
        if (root == null) return "";
        while (root.getCause() != null && root.getCause() != root) root = root.getCause();
        String text = root.getClass().getSimpleName();
        if (root.getMessage() != null) text += ": " + root.getMessage();
        StackTraceElement[] trace = root.getStackTrace();
        if (trace.length > 0) text += " (" + trace[0].getFileName() + ":" + trace[0].getLineNumber() + ")";
        return "\n" + text;
    }

    private static String describe(PlaybackException error, boolean wasPlaying) {
        switch (error.errorCode) {
            case PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED:
                return wasPlaying ? "Lost the connection to the DVBZig server." : "Cannot reach the DVBZig server.";
            case PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT:
                return wasPlaying ? "The DVBZig server stopped sending this channel." : "The DVBZig server did not answer.";
            case PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS: {
                Throwable cause = error.getCause();
                if (cause instanceof HttpDataSource.InvalidResponseCodeException) {
                    HttpDataSource.InvalidResponseCodeException refused = (HttpDataSource.InvalidResponseCodeException) cause;
                    return ConnectionProblem.forStream(refused.responseCode,
                            header(refused.headerFields, "X-HDHomeRun-Error"), serverError(refused.responseBody));
                }
                return "DVBZig refused this channel.";
            }
            case PlaybackException.ERROR_CODE_IO_INVALID_HTTP_CONTENT_TYPE:
                return "The server sent something other than a TV stream. Check the DVBZig address.";
            case PlaybackException.ERROR_CODE_DECODER_INIT_FAILED:
            case PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED:
            case PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES:
                return "This TV cannot decode this channel.";
            case PlaybackException.ERROR_CODE_PARSING_CONTAINER_MALFORMED:
                return "The broadcast stream was damaged. Check the signal.";
            default:
                return "Playback stopped: " + error.getErrorCodeName() + cause(error);
        }
    }

    private static String header(Map<String, List<String>> headers, String name) {
        if (headers == null) return "";
        for (Map.Entry<String, List<String>> entry : headers.entrySet()) {
            if (entry.getKey() == null || !entry.getKey().equalsIgnoreCase(name)) continue;
            List<String> values = entry.getValue();
            return values == null || values.isEmpty() || values.get(0) == null ? "" : values.get(0).trim();
        }
        return "";
    }

    /** The sentence in DVBZig's JSON error body, or null when there is none. */
    private static String serverError(byte[] body) {
        if (body == null || body.length == 0 || body.length > 16 * 1024) return null;
        try {
            String said = new JSONObject(new String(body, StandardCharsets.UTF_8)).optString("error", "");
            return said.isEmpty() ? null : said;
        } catch (Exception notJson) {
            return null;
        }
    }
}
