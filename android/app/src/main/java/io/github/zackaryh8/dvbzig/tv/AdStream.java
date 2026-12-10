package io.github.zackaryh8.dvbzig.tv;

/**
 * Audio description as UK broadcasters send it: which audio streams are
 * descriptions (EN 300 468), and the fade level each description packet sets
 * for the main sound (TS 101 154 annex E). The browser player reads the same
 * fields in src/wasm/ts.zig.
 *
 * No Android or Media3 types, so it can be checked on a plain JVM.
 */
final class AdStream {
    private AdStream() {}

    static final int NONE = 0;
    /** A description for the receiver to mix over the main sound. */
    static final int RECEIVER_MIX = 1;
    /** A complete mix, description included, to play instead of the main sound. */
    static final int COMPLETE_MIX = 2;

    /** ISO 639 audio_type 3: visually impaired commentary. */
    static final int VISUAL_IMPAIRED_COMMENTARY = 3;

    /**
     * What kind of description an elementary stream is, from the audio_type of
     * its ISO 639 descriptor and its other PMT descriptors.
     */
    static int kind(int iso639AudioType, byte[] descriptors) {
        boolean described = iso639AudioType == VISUAL_IMPAIRED_COMMENTARY;
        boolean complete = false;
        if (descriptors != null) {
            int at = 0;
            while (at + 2 <= descriptors.length) {
                int tag = descriptors[at] & 0xff;
                int body = at + 2;
                int end = Math.min(body + (descriptors[at + 1] & 0xff), descriptors.length);
                // supplementary_audio_descriptor: an extension descriptor (0x7f, 0x06)
                // whose first byte holds mix_type and editorial_classification.
                if (tag == 0x7f && end - body >= 2 && (descriptors[body] & 0xff) == 0x06) {
                    int flags = descriptors[body + 1] & 0xff;
                    if (((flags >> 2) & 0x1f) == 1) described = true;
                    complete = (flags & 0x80) != 0;
                }
                at = end;
            }
        }
        if (!described) return NONE;
        return complete ? COMPLETE_MIX : RECEIVER_MIX;
    }

    /** The PTS (90 kHz) of the PES packet that starts at {@code at}, or -1. */
    static long pts(byte[] data, int at, int limit) {
        if (!pesStart(data, at, limit) || limit - at < 14) return -1;
        if ((data[at + 7] & 0x80) == 0 || (data[at + 8] & 0xff) < 5) return -1;
        int p = at + 9;
        return ((long) ((data[p] >> 1) & 0x07) << 30)
                | ((data[p + 1] & 0xffL) << 22)
                | ((long) ((data[p + 2] & 0xff) >> 1) << 15)
                | ((data[p + 3] & 0xffL) << 7)
                | ((data[p + 4] & 0xff) >> 1);
    }

    /**
     * The AD_fade_byte in the "DTGAD" descriptor of a PES header's private
     * data, or -1 when the packet has none: 0 leaves the main sound alone,
     * 0xff silences it.
     */
    static int fade(byte[] data, int at, int limit) {
        if (!pesStart(data, at, limit)) return -1;
        int flags = data[at + 7] & 0xff;
        int end = Math.min(limit, at + 9 + (data[at + 8] & 0xff));
        int o = at + 9;
        if ((flags & 0x80) != 0) o += 5; // PTS
        if ((flags & 0x40) != 0) o += 5; // DTS
        if ((flags & 0x20) != 0) o += 6; // ESCR
        if ((flags & 0x10) != 0) o += 3; // ES rate
        if ((flags & 0x08) != 0) o += 1; // DSM trick mode
        if ((flags & 0x04) != 0) o += 1; // additional copy info
        if ((flags & 0x02) != 0) o += 2; // previous PES CRC
        if ((flags & 0x01) == 0 || o >= end) return -1;
        int extension = data[o++] & 0xff;
        if ((extension & 0x80) == 0 || o + 16 > end) return -1; // PES_private_data
        if (data[o + 1] != 'D' || data[o + 2] != 'T' || data[o + 3] != 'G' || data[o + 4] != 'A' || data[o + 5] != 'D') return -1;
        return data[o + 7] & 0xff;
    }

    /** How loud the main sound plays under a description with this fade: about 0.3 dB a step. */
    static float gain(int fade) {
        if (fade <= 0) return 1f;
        if (fade >= 0xff) return 0f;
        return (float) Math.pow(10, -0.3 * fade / 20);
    }

    private static boolean pesStart(byte[] data, int at, int limit) {
        return data != null && at >= 0 && limit <= data.length && limit - at >= 9
                && data[at] == 0 && data[at + 1] == 0 && data[at + 2] == 1;
    }

    /**
     * Fade levels against stream time, as description packets arrive. Written
     * by the loading thread, read by the playback thread.
     */
    static final class Fades {
        private static final int SIZE = 256;
        /** Packets are dated by their first sample; allow for rounding. */
        private static final long SLACK_US = 1000;

        final boolean completeMix;
        private final long[] times = new long[SIZE];
        private final int[] values = new int[SIZE];
        private int count;
        private int next;

        Fades(boolean completeMix) {
            this.completeMix = completeMix;
        }

        synchronized void add(long timeUs, int fade) {
            times[next] = timeUs;
            values[next] = fade;
            next = (next + 1) % SIZE;
            if (count < SIZE) count++;
        }

        /** The fade in force at {@code timeUs}: the latest one at or before it, otherwise none. */
        synchronized int at(long timeUs) {
            if (completeMix) return 0xff;
            long best = Long.MIN_VALUE;
            int fade = 0;
            for (int i = 0; i < count; i++) {
                if (times[i] <= timeUs + SLACK_US && times[i] > best) {
                    best = times[i];
                    fade = values[i];
                }
            }
            return fade;
        }
    }
}
