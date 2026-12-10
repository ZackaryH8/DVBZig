package io.github.zackaryh8.dvbzig.tv;

import android.content.Context;
import android.os.Handler;
import android.util.Log;
import android.util.SparseArray;

import androidx.annotation.OptIn;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.AuxEffectInfo;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.TrackGroup;
import androidx.media3.common.util.ParsableByteArray;
import androidx.media3.common.util.TimestampAdjuster;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.common.ParserException;
import androidx.media3.decoder.ffmpeg.FfmpegAudioRenderer;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.ExoPlaybackException;
import androidx.media3.exoplayer.ForwardingRenderer;
import androidx.media3.exoplayer.MediaClock;
import androidx.media3.exoplayer.Renderer;
import androidx.media3.exoplayer.RendererCapabilities;
import androidx.media3.exoplayer.RendererConfiguration;
import androidx.media3.exoplayer.audio.AudioRendererEventListener;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer;
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector;
import androidx.media3.exoplayer.metadata.MetadataOutput;
import androidx.media3.exoplayer.source.MediaSource;
import androidx.media3.exoplayer.source.SampleStream;
import androidx.media3.exoplayer.source.TrackGroupArray;
import androidx.media3.exoplayer.text.TextOutput;
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector;
import androidx.media3.exoplayer.trackselection.ExoTrackSelection;
import androidx.media3.exoplayer.video.VideoRendererEventListener;
import androidx.media3.extractor.Extractor;
import androidx.media3.extractor.ExtractorOutput;
import androidx.media3.extractor.ExtractorsFactory;
import androidx.media3.extractor.text.DefaultSubtitleParserFactory;
import androidx.media3.extractor.text.SubtitleParser;
import androidx.media3.extractor.ts.DefaultTsPayloadReaderFactory;
import androidx.media3.extractor.ts.TsExtractor;
import androidx.media3.extractor.ts.TsPayloadReader;

import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Audio description for ExoPlayer, the way a receiver does it: the described
 * track is decoded by a renderer of its own and mixed over the main sound,
 * which dips by the fade level the broadcaster sends with each description
 * packet. ExoPlayer plays one audio track at a time, so:
 *
 * <ul>
 *   <li>the TS extractor marks description tracks (ISO 639 audio_type 3 or a
 *       supplementary_audio_descriptor) and notes their fade levels;</li>
 *   <li>two extra renderers (platform decoders, then FFmpeg for MP2) decode
 *       the description into {@link AdMixer} instead of a speaker, and are
 *       never the playback clock;</li>
 *   <li>the main audio sink mixes it in by timestamp;</li>
 *   <li>the track selector hands the description track to those renderers
 *       only while description is switched on.</li>
 * </ul>
 *
 * A track sent as a complete mix is mixed the same way with the main sound
 * fully lowered, so switching never re-selects the main track.
 */
@OptIn(markerClass = UnstableApi.class)
final class AudioDescription {
    private static final String TAG = "DVBZigAD";

    private final Context context;
    private final AdMixer mixer = new AdMixer();
    private final Selector selector;
    /** Fade levels of each description track, by Media3 format id ("program/pid"). */
    private final Map<String, AdStream.Fades> fades = new ConcurrentHashMap<>();
    /** Main thread writes; the playback thread reads. */
    private volatile boolean enabled;
    /** The fades of the description track being decoded. Playback thread. */
    private volatile AdStream.Fades selected;
    /** Where the description renderers sit in the renderer list. */
    private int firstRenderer = -1;
    private int rendererCount;

    AudioDescription(Context context) {
        this.context = context.getApplicationContext();
        selector = new Selector(this.context);
    }

    DefaultTrackSelector trackSelector() {
        return selector;
    }

    /** Switch description on or off; takes effect at once. */
    void setEnabled(boolean on) {
        if (enabled == on) return;
        enabled = on;
        selector.refresh();
    }

    /** A new stream: forget the last one's tracks. */
    void newStream() {
        fades.clear();
        selected = null;
    }

    // ---- extraction ----------------------------------------------------

    /** TS only (DVBZig sends nothing else), with description tracks marked. */
    ExtractorsFactory extractors(int tsFlags) {
        return new ExtractorsFactory() {
            private SubtitleParser.Factory subtitles = new DefaultSubtitleParserFactory();
            private boolean parseSubtitles = true;

            @Override
            public ExtractorsFactory experimentalSetTextTrackTranscodingEnabled(boolean enabled) {
                parseSubtitles = enabled;
                return this;
            }

            @Override
            public ExtractorsFactory setSubtitleParserFactory(SubtitleParser.Factory factory) {
                subtitles = factory;
                return this;
            }

            @Override
            public Extractor[] createExtractors() {
                return new Extractor[] {new TsExtractor(TsExtractor.MODE_SINGLE_PMT,
                        parseSubtitles ? 0 : TsExtractor.FLAG_EMIT_RAW_SUBTITLE_DATA, subtitles,
                        new TimestampAdjuster(0), new Readers(tsFlags), TsExtractor.DEFAULT_TIMESTAMP_SEARCH_BYTES)};
            }
        };
    }

    private final class Readers implements TsPayloadReader.Factory {
        private final DefaultTsPayloadReaderFactory standard;

        Readers(int flags) {
            standard = new DefaultTsPayloadReaderFactory(flags);
        }

        @Override
        public SparseArray<TsPayloadReader> createInitialPayloadReaders() {
            return standard.createInitialPayloadReaders();
        }

        @Override
        public TsPayloadReader createPayloadReader(int streamType, TsPayloadReader.EsInfo info) {
            int kind = AdStream.kind(info.audioType, info.descriptorBytes);
            if (kind == AdStream.NONE) return standard.createPayloadReader(streamType, info);
            // Marked as visually impaired commentary, the track's format carries
            // ROLE_FLAG_DESCRIBES_VIDEO, which is how the rest of the player knows it.
            TsPayloadReader.EsInfo marked = info.audioType == TsPayloadReader.EsInfo.AUDIO_TYPE_VISUAL_IMPAIRED_COMMENTARY
                    ? info
                    : new TsPayloadReader.EsInfo(info.streamType, info.language,
                            TsPayloadReader.EsInfo.AUDIO_TYPE_VISUAL_IMPAIRED_COMMENTARY, info.dvbSubtitleInfos, info.descriptorBytes);
            TsPayloadReader reader = standard.createPayloadReader(streamType, marked);
            return reader == null ? null : new FadeReader(reader, new AdStream.Fades(kind == AdStream.COMPLETE_MIX));
        }
    }

    /** Passes a description track through untouched, noting each packet's fade level. */
    private final class FadeReader implements TsPayloadReader {
        private final TsPayloadReader reader;
        private final AdStream.Fades levels;
        private TimestampAdjuster timestamps;

        FadeReader(TsPayloadReader reader, AdStream.Fades levels) {
            this.reader = reader;
            this.levels = levels;
        }

        @Override
        public void init(TimestampAdjuster adjuster, ExtractorOutput output, TrackIdGenerator ids) {
            reader.init(adjuster, output, ids);
            timestamps = adjuster;
            // The reader has just taken its id, so this is the track's format id.
            fades.put(ids.getFormatId(), levels);
        }

        @Override
        public void seek() {
            reader.seek();
        }

        @Override
        public void consume(ParsableByteArray data, int flags) throws ParserException {
            if ((flags & FLAG_PAYLOAD_UNIT_START_INDICATOR) != 0) note(data.getData(), data.getPosition(), data.limit());
            reader.consume(data, flags);
        }

        private void note(byte[] bytes, int at, int limit) {
            long pts = AdStream.pts(bytes, at, limit);
            if (pts < 0 || timestamps == null) return;
            int fade = AdStream.fade(bytes, at, limit);
            if (fade < 0 && !levels.completeMix) return;
            // The same conversion the PES reader makes for this packet's samples.
            levels.add(timestamps.adjustTsTimestamp(pts), Math.max(fade, 0));
        }
    }

    // ---- rendering -----------------------------------------------------

    DefaultRenderersFactory renderers() {
        return new DefaultRenderersFactory(context) {
            @Override
            protected AudioSink buildAudioSink(Context context, boolean enableFloatOutput, boolean enableAudioTrackPlaybackParams) {
                AudioSink sink = super.buildAudioSink(context, enableFloatOutput, enableAudioTrackPlaybackParams);
                return sink == null ? null : new MixingSink(sink);
            }

            @Override
            public Renderer[] createRenderers(Handler handler, VideoRendererEventListener video, AudioRendererEventListener audio,
                    TextOutput text, MetadataOutput metadata) {
                Renderer[] standard = super.createRenderers(handler, video, audio, text, metadata);
                Renderer[] all = Arrays.copyOf(standard, standard.length + 2);
                all[standard.length] = new DescriptionRenderer(new MediaCodecAudioRenderer(context,
                        MediaCodecSelector.DEFAULT, null, null, new DescriptionSink()));
                all[standard.length + 1] = new DescriptionRenderer(new FfmpegAudioRenderer(null, null, new DescriptionSink()));
                firstRenderer = standard.length;
                rendererCount = 2;
                return all;
            }
        };
    }

    /**
     * Decodes the description track and is never the clock, and never holds
     * up playback: a description that stalls or fails leaves the programme
     * playing without it.
     */
    private static final class DescriptionRenderer extends ForwardingRenderer {
        private final RendererCapabilities capabilities;
        private boolean failed;

        DescriptionRenderer(Renderer renderer) {
            super(renderer);
            RendererCapabilities own = renderer.getCapabilities();
            capabilities = new RendererCapabilities() {
                @Override
                public String getName() {
                    return "Description" + own.getName();
                }

                @Override
                public int getTrackType() {
                    return own.getTrackType();
                }

                @Override
                public int supportsFormat(Format format) throws ExoPlaybackException {
                    // Only description tracks, so the main sound always goes to a speaker.
                    if ((format.roleFlags & C.ROLE_FLAG_DESCRIBES_VIDEO) == 0) {
                        return RendererCapabilities.create(C.FORMAT_UNSUPPORTED_TYPE);
                    }
                    return own.supportsFormat(format);
                }

                @Override
                public int supportsMixedMimeTypeAdaptation() throws ExoPlaybackException {
                    return own.supportsMixedMimeTypeAdaptation();
                }
            };
        }

        @Override
        public RendererCapabilities getCapabilities() {
            return capabilities;
        }

        @Override
        public MediaClock getMediaClock() {
            return null;
        }

        @Override
        public void enable(RendererConfiguration configuration, Format[] formats, SampleStream stream, long positionUs,
                boolean joining, boolean mayRenderStartOfStream, long startPositionUs, long offsetUs,
                MediaSource.MediaPeriodId mediaPeriodId) throws ExoPlaybackException {
            failed = false;
            super.enable(configuration, formats, stream, positionUs, joining, mayRenderStartOfStream, startPositionUs, offsetUs, mediaPeriodId);
        }

        @Override
        public void render(long positionUs, long elapsedRealtimeUs) {
            if (failed) return;
            try {
                super.render(positionUs, elapsedRealtimeUs);
            } catch (ExoPlaybackException | RuntimeException error) {
                failed = true;
                Log.w(TAG, "Audio description stopped; the programme carries on without it", error);
            }
        }

        @Override
        public boolean isReady() {
            return true;
        }

        @Override
        public boolean isEnded() {
            return failed || super.isEnded();
        }
    }

    /** Where a description renderer's sound goes: into the mixer, not to a speaker. */
    private final class DescriptionSink implements AudioSink {
        private int rate;
        private int channels;
        private boolean float32;
        private long offsetUs;
        private boolean ended;
        private AudioAttributes attributes = AudioAttributes.DEFAULT;
        private PlaybackParameters parameters = PlaybackParameters.DEFAULT;
        private boolean skipSilence;

        @Override
        public void setListener(Listener listener) {}

        @Override
        public boolean supportsFormat(Format format) {
            return getFormatSupport(format) != SINK_FORMAT_UNSUPPORTED;
        }

        @Override
        public int getFormatSupport(Format format) {
            boolean pcm = MimeTypes.AUDIO_RAW.equals(format.sampleMimeType)
                    && (format.pcmEncoding == C.ENCODING_PCM_16BIT || format.pcmEncoding == C.ENCODING_PCM_FLOAT);
            return pcm ? SINK_FORMAT_SUPPORTED_DIRECTLY : SINK_FORMAT_UNSUPPORTED;
        }

        @Override
        public long getCurrentPositionUs(boolean sourceEnded) {
            return CURRENT_POSITION_NOT_SET;
        }

        @Override
        public void configure(Format format, int specifiedBufferSize, int[] outputChannels) throws ConfigurationException {
            if (!supportsFormat(format) || format.channelCount <= 0 || format.sampleRate <= 0) {
                throw new ConfigurationException("Audio description needs 16-bit or float PCM", format);
            }
            rate = format.sampleRate;
            channels = format.channelCount;
            float32 = format.pcmEncoding == C.ENCODING_PCM_FLOAT;
        }

        @Override
        public void setOutputStreamOffsetUs(long outputStreamOffsetUs) {
            offsetUs = outputStreamOffsetUs == C.TIME_UNSET ? 0 : outputStreamOffsetUs;
        }

        @Override
        public boolean handleBuffer(ByteBuffer buffer, long presentationTimeUs, int encodedAccessUnitCount) {
            if (!enabled) {
                buffer.position(buffer.limit());
                return true;
            }
            if (mixer.full()) return false;
            AdStream.Fades levels = selected;
            // Fades are in stream time; buffers carry the renderer's offset on top.
            int fade = levels == null ? 0 : levels.at(presentationTimeUs - offsetUs);
            mixer.addDescription(buffer, presentationTimeUs, rate, channels, float32, AdStream.gain(fade));
            return true;
        }

        @Override
        public void play() {}

        @Override
        public void handleDiscontinuity() {}

        @Override
        public void playToEndOfStream() {
            ended = true;
        }

        @Override
        public boolean isEnded() {
            return ended;
        }

        @Override
        public boolean hasPendingData() {
            return false;
        }

        @Override
        public void setPlaybackParameters(PlaybackParameters playbackParameters) {
            parameters = playbackParameters;
        }

        @Override
        public PlaybackParameters getPlaybackParameters() {
            return parameters;
        }

        @Override
        public void setSkipSilenceEnabled(boolean skipSilenceEnabled) {
            skipSilence = skipSilenceEnabled;
        }

        @Override
        public boolean getSkipSilenceEnabled() {
            return skipSilence;
        }

        @Override
        public void setAudioAttributes(AudioAttributes audioAttributes) {
            attributes = audioAttributes;
        }

        @Override
        public AudioAttributes getAudioAttributes() {
            return attributes;
        }

        @Override
        public void setAudioSessionId(int audioSessionId) {}

        @Override
        public void setAuxEffectInfo(AuxEffectInfo auxEffectInfo) {}

        @Override
        public long getAudioTrackBufferSizeUs() {
            return C.TIME_UNSET;
        }

        @Override
        public void enableTunnelingV21() {}

        @Override
        public void disableTunneling() {}

        @Override
        public void setVolume(float volume) {}

        @Override
        public void pause() {}

        @Override
        public void flush() {
            ended = false;
            mixer.clear();
        }

        @Override
        public void reset() {
            flush();
        }
    }

    /** The main sound's sink, which mixes the description in before playing it. */
    private final class MixingSink extends ForwardingAudioSink {
        private boolean pcm;
        private boolean float32;
        private int rate;
        private int channels;
        /** The renderer's buffer whose mixed copy the sink has not finished with. */
        private ByteBuffer source;
        private ByteBuffer mixed;

        MixingSink(AudioSink sink) {
            super(sink);
        }

        @Override
        public void configure(Format format, int specifiedBufferSize, int[] outputChannels) throws ConfigurationException {
            pcm = MimeTypes.AUDIO_RAW.equals(format.sampleMimeType) && format.channelCount > 0 && format.sampleRate > 0
                    && (format.pcmEncoding == C.ENCODING_PCM_16BIT || format.pcmEncoding == C.ENCODING_PCM_FLOAT);
            float32 = format.pcmEncoding == C.ENCODING_PCM_FLOAT;
            rate = format.sampleRate;
            channels = format.channelCount;
            super.configure(format, specifiedBufferSize, outputChannels);
        }

        @Override
        public boolean handleBuffer(ByteBuffer buffer, long presentationTimeUs, int encodedAccessUnitCount)
                throws InitializationException, WriteException {
            // The renderer offers the same buffer again until the sink takes it
            // all, and the sink must then be offered the same mixed copy.
            if (source != null && buffer == source) return offer(mixed, presentationTimeUs, encodedAccessUnitCount);
            source = null;

            int frames = pcm ? buffer.remaining() / (channels * (float32 ? 4 : 2)) : 0;
            if (!enabled) {
                mixer.clear();
            } else if (frames > 0 && mixer.active()) {
                mixed = mixer.mix(buffer, presentationTimeUs, frames, rate, channels, float32);
                source = buffer;
                return offer(mixed, presentationTimeUs, encodedAccessUnitCount);
            } else if (frames > 0) {
                mixer.passed(presentationTimeUs, frames, rate);
            }
            return super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount);
        }

        private boolean offer(ByteBuffer copy, long presentationTimeUs, int encodedAccessUnitCount)
                throws InitializationException, WriteException {
            boolean taken = super.handleBuffer(copy, presentationTimeUs, encodedAccessUnitCount);
            if (taken) source = null;
            return taken;
        }

        @Override
        public void flush() {
            source = null;
            mixer.clear();
            super.flush();
        }

        @Override
        public void reset() {
            source = null;
            mixer.clear();
            super.reset();
        }
    }

    // ---- track selection -----------------------------------------------

    /** The standard choice, plus the description track for its renderers while switched on. */
    private final class Selector extends DefaultTrackSelector {
        Selector(Context context) {
            super(context);
        }

        void refresh() {
            invalidate();
        }

        @Override
        protected ExoTrackSelection.Definition[] selectAllTracks(MappedTrackInfo info, int[][][] support,
                int[] mixedMimeTypeSupport, Parameters parameters) throws ExoPlaybackException {
            ExoTrackSelection.Definition[] chosen = super.selectAllTracks(info, support, mixedMimeTypeSupport, parameters);
            AdStream.Fades picked = null;
            int end = Math.min(firstRenderer + rendererCount, chosen.length);
            if (firstRenderer >= 0) {
                for (int r = firstRenderer; r < end; r++) chosen[r] = null;
                if (enabled) picked = pick(info, support, chosen, end);
            }
            selected = picked;
            return chosen;
        }

        private AdStream.Fades pick(MappedTrackInfo info, int[][][] support, ExoTrackSelection.Definition[] chosen, int end) {
            for (int r = firstRenderer; r < end; r++) {
                TrackGroupArray groups = info.getTrackGroups(r);
                for (int g = 0; g < groups.length; g++) {
                    TrackGroup group = groups.get(g);
                    // A programme whose only sound is described plays it as the main sound.
                    if (inUse(chosen, group)) continue;
                    for (int t = 0; t < group.length; t++) {
                        Format format = group.getFormat(t);
                        if ((format.roleFlags & C.ROLE_FLAG_DESCRIBES_VIDEO) == 0) continue;
                        if (RendererCapabilities.getFormatSupport(support[r][g][t]) != C.FORMAT_HANDLED) continue;
                        chosen[r] = new ExoTrackSelection.Definition(group, t);
                        AdStream.Fades levels = format.id == null ? null : fades.get(format.id);
                        Log.i(TAG, "Audio description: " + format.sampleMimeType + " on " + info.getRendererName(r)
                                + (levels != null && levels.completeMix ? " (complete mix)" : ""));
                        return levels;
                    }
                }
            }
            return null;
        }

        private boolean inUse(ExoTrackSelection.Definition[] chosen, TrackGroup group) {
            for (ExoTrackSelection.Definition definition : chosen) {
                if (definition != null && definition.group.equals(group)) return true;
            }
            return false;
        }
    }
}
