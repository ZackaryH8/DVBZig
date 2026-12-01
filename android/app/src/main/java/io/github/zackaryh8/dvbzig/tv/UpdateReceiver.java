package io.github.zackaryh8.dvbzig.tv;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Hears from Android's package installer how an update is going. */
public final class UpdateReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        Updater.get(context).onInstallStatus(intent);
    }
}
