package io.github.zackaryh8.dvbzig.tv;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.Iterator;

/**
 * Mixes decoded audio description over the main sound by timestamp, as a
 * receiver does: the main sound dips by the broadcaster's fade level while a
 * description plays, and comes back up after (web/tv's AudioOut does the same
 * in the browser).
 *
 * Both sides call it from ExoPlayer's playback thread. Times are in the
 * renderers' microseconds, which both audio renderers share. No Android or
 * Media3 types, so it can be checked on a plain JVM.
 */
final class AdMixer {
    /** Seconds for the main sound to dip, and to come back. */
    private static final double DIP_SECONDS = 0.04;
    private static final double RISE_SECONDS = 0.08;
    /** Decoded description kept ahead of the main sound, at most. */
    static final long MAX_AHEAD_US = 2_000_000;
    /** And in all, when the main sound has not started. */
    private static final int MAX_CHUNKS = 400;

    private static final class Chunk {
        final long startUs;
        final long endUs;
        final int rate;
        /** 1 or 2, interleaved. */
        final int channels;
        final float[] samples;
        final int frames;
        final float gain;

        Chunk(long startUs, int rate, int channels, float[] samples, int frames, float gain) {
            this.startUs = startUs;
            this.endUs = startUs + frames * 1_000_000L / rate;
            this.rate = rate;
            this.channels = channels;
            this.samples = samples;
            this.frames = frames;
            this.gain = gain;
        }
    }

    private final ArrayDeque<Chunk> chunks = new ArrayDeque<>();
    /** Where the main sound handed to the output has reached, or Long.MIN_VALUE. */
    private long mainEndUs = Long.MIN_VALUE;
    /** The main sound's current level, eased toward each chunk's. */
    private float level = 1f;
    private final ByteBuffer[] spare = new ByteBuffer[2];
    private int spareIndex;

    /** Too much description is waiting: the decoder should hold back. */
    boolean full() {
        if (chunks.isEmpty()) return false;
        if (mainEndUs == Long.MIN_VALUE) return chunks.size() >= MAX_CHUNKS;
        return chunks.peekLast().endUs - mainEndUs > MAX_AHEAD_US;
    }

    /**
     * Queue decoded description: {@code frames} of {@code channels} at
     * {@code rate} from {@code startUs}, 16-bit or float in native order.
     * Consumes {@code pcm}.
     */
    void addDescription(ByteBuffer pcm, long startUs, int rate, int channels, boolean float32, float gain) {
        int sampleBytes = float32 ? 4 : 2;
        int frames = pcm.remaining() / (channels * sampleBytes);
        if (frames <= 0 || rate <= 0) {
            pcm.position(pcm.limit());
            return;
        }
        ByteBuffer in = pcm.slice().order(ByteOrder.nativeOrder());
        int out = Math.min(channels, 2);
        float[] samples = new float[frames * out];
        for (int f = 0; f < frames; f++) {
            int base = f * channels * sampleBytes;
            samples[f * out] = read(in, base, float32);
            if (out == 2) samples[f * out + 1] = read(in, base + sampleBytes, float32);
        }
        pcm.position(pcm.limit());
        while (chunks.size() >= MAX_CHUNKS) chunks.pollFirst();
        chunks.addLast(new Chunk(startUs, rate, out, samples, frames, gain));
    }

    /** Whether {@link #mix} would change the main sound now. */
    boolean active() {
        return !chunks.isEmpty() || level < 0.999f;
    }

    /** Note main sound that goes out unmixed, so description stays in step. */
    void passed(long startUs, int frames, int rate) {
        if (rate > 0) mainEndUs = startUs + frames * 1_000_000L / rate;
        while (!chunks.isEmpty() && chunks.peekFirst().endUs <= mainEndUs) chunks.pollFirst();
        level = 1f;
    }

    /**
     * The main sound from {@code startUs}, {@code frames} of {@code channels}
     * at {@code rate}, with the description mixed in. Reads {@code main}
     * without moving it; the result is one of two buffers that take turns.
     */
    ByteBuffer mix(ByteBuffer main, long startUs, int frames, int rate, int channels, boolean float32) {
        int sampleBytes = float32 ? 4 : 2;
        int bytes = frames * channels * sampleBytes;
        ByteBuffer out = spareBuffer(bytes);
        ByteBuffer in = main.slice().order(ByteOrder.nativeOrder());

        while (!chunks.isEmpty() && chunks.peekFirst().endUs <= startUs) chunks.pollFirst();
        Iterator<Chunk> next = chunks.iterator();
        Chunk chunk = next.hasNext() ? next.next() : null;

        double framesUs = 1_000_000.0 / rate;
        float dip = (float) (1 - Math.exp(-1 / (rate * DIP_SECONDS)));
        float rise = (float) (1 - Math.exp(-1 / (rate * RISE_SECONDS)));
        int at = 0;
        for (int f = 0; f < frames; f++) {
            double now = startUs + f * framesUs;
            while (chunk != null && chunk.endUs <= now) chunk = next.hasNext() ? next.next() : null;
            float left = 0;
            float right = 0;
            float target = 1f;
            if (chunk != null && now >= chunk.startUs) {
                double position = (now - chunk.startUs) * chunk.rate / 1_000_000.0;
                int i = Math.min((int) position, chunk.frames - 1);
                int j = Math.min(i + 1, chunk.frames - 1);
                float t = (float) (position - i);
                if (chunk.channels == 1) {
                    left = right = lerp(chunk.samples[i], chunk.samples[j], t);
                } else {
                    left = lerp(chunk.samples[2 * i], chunk.samples[2 * j], t);
                    right = lerp(chunk.samples[2 * i + 1], chunk.samples[2 * j + 1], t);
                }
                target = chunk.gain;
            }
            level += (target - level) * (target < level ? dip : rise);
            for (int c = 0; c < channels; c++) {
                float value = read(in, at, float32) * level;
                if (channels == 1) value += (left + right) * 0.5f;
                else if (c == 0) value += left;
                else if (c == 1) value += right;
                write(out, value, float32);
                at += sampleBytes;
            }
        }
        out.flip();
        mainEndUs = startUs + frames * 1_000_000L / rate;
        return out;
    }

    /** Forget everything: a new channel, a flush, or description switched off. */
    void clear() {
        chunks.clear();
        mainEndUs = Long.MIN_VALUE;
        level = 1f;
    }

    private ByteBuffer spareBuffer(int bytes) {
        spareIndex ^= 1;
        ByteBuffer buffer = spare[spareIndex];
        if (buffer == null || buffer.capacity() < bytes) {
            buffer = ByteBuffer.allocateDirect(Math.max(bytes, 16 * 1024)).order(ByteOrder.nativeOrder());
            spare[spareIndex] = buffer;
        }
        buffer.clear();
        return buffer;
    }

    private static float lerp(float a, float b, float t) {
        return a + (b - a) * t;
    }

    private static float read(ByteBuffer in, int at, boolean float32) {
        return float32 ? in.getFloat(at) : in.getShort(at) / 32768f;
    }

    private static void write(ByteBuffer out, float value, boolean float32) {
        if (float32) {
            out.putFloat(Math.max(-1f, Math.min(1f, value)));
        } else {
            out.putShort((short) Math.max(-32768, Math.min(32767, Math.round(value * 32768f))));
        }
    }
}
