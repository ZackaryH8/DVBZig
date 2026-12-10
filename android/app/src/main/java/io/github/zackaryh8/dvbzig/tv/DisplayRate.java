package io.github.zackaryh8.dvbzig.tv;

/**
 * Picks the display mode whose refresh rate suits the broadcast: a whole
 * multiple of its frame rate, so every picture is shown for the same time and
 * pans do not judder. Freeview is 25 or 50 frames a second, so a TV left at
 * 59.94 Hz needs 50 Hz.
 *
 * Only the refresh rate changes. The resolution stays as it is, so the UI
 * keeps its sharpness and the TV does not have to resize the picture.
 *
 * No Android types, so it can be checked on a plain JVM.
 */
final class DisplayRate {
    private DisplayRate() {}

    /** A display mode: its id, physical size and refresh rate. */
    static final class Mode {
        final int id;
        final int width;
        final int height;
        final float refreshRate;

        Mode(int id, int width, int height, float refreshRate) {
            this.id = id;
            this.width = width;
            this.height = height;
            this.refreshRate = refreshRate;
        }
    }

    /** Broadcast and film frame rates, exactly. */
    private static final double[] RATES = {
        24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60,
    };
    /** Below this a mode flickers in the menus and halves interlaced motion. */
    private static final float MIN_REFRESH = 47f;
    /** 59.94 against 60 is 0.1%: a mode must be much closer than that. */
    private static final double TOLERANCE = 0.0005;

    /** The broadcast frame rate whose frames are {@code intervalUs} apart, or 0 if none is. */
    static double frameRate(double intervalUs) {
        if (intervalUs <= 0) return 0;
        double measured = 1_000_000.0 / intervalUs;
        for (double rate : RATES) {
            if (Math.abs(measured - rate) <= rate * 0.005) return rate;
        }
        return 0;
    }

    /**
     * The id of the mode to ask for, or -1 to leave the display as it is:
     * because the current mode already suits {@code frameRate}, or because no
     * mode at the current resolution does.
     */
    static int choose(Mode current, Mode[] modes, double frameRate) {
        if (current == null || modes == null || frameRate <= 0) return -1;
        if (suits(current.refreshRate, frameRate)) return -1;
        Mode best = null;
        for (Mode mode : modes) {
            if (mode.width != current.width || mode.height != current.height) continue;
            if (!suits(mode.refreshRate, frameRate)) continue;
            // The lowest that suits: 50 Hz rather than 100 Hz for 25 fps.
            if (best == null || mode.refreshRate < best.refreshRate) best = mode;
        }
        return best == null ? -1 : best.id;
    }

    private static boolean suits(float refreshRate, double frameRate) {
        if (refreshRate < MIN_REFRESH) return false;
        long multiple = Math.round(refreshRate / frameRate);
        return multiple >= 1 && Math.abs(refreshRate - multiple * frameRate) <= refreshRate * TOLERANCE;
    }
}
