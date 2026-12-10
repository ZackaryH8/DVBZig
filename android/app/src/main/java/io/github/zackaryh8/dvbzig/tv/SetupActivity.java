package io.github.zackaryh8.dvbzig.tv;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.SpannableStringBuilder;
import android.text.Spanned;
import android.text.TextUtils;
import android.text.style.RelativeSizeSpan;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Step 1 of setting up: choosing the DVBZig server, shown on first run, when
 * the page cannot load, or from the TV UI (Settings → DVBZig server, sign-in,
 * or the "Cannot connect" screen). Lists the servers SSDP finds as cards, or
 * takes an address typed with the on-screen keyboard, and checks that it
 * really is DVBZig. Step 2 is the TV UI's sign-in; MainActivity keeps the
 * server as its default only once someone has signed in.
 */
public final class SetupActivity extends Activity {
    static final String EXTRA_CURRENT = "current";
    static final String EXTRA_ERROR = "error";
    private static final int SEARCH_MS = 2500;
    private static final int CARDS_PER_ROW = 3;

    private final Handler main = new Handler(Looper.getMainLooper());
    /** A search and a check can run side by side. */
    private final ExecutorService work = Executors.newFixedThreadPool(2);

    private TextView status;
    private ProgressBar progress;
    private LinearLayout servers;
    private EditText address;
    private Button connect;
    private Button rescan;
    /** The server the app is paired with, if any. */
    private String current;
    private boolean searching;
    private boolean checking;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(R.layout.activity_setup);
        status = findViewById(R.id.status);
        progress = findViewById(R.id.progress);
        servers = findViewById(R.id.servers);
        address = findViewById(R.id.address);
        connect = findViewById(R.id.connect);
        rescan = findViewById(R.id.rescan);

        current = getIntent().getStringExtra(EXTRA_CURRENT);
        if (current != null) address.setText(shown(current));
        TextView title = findViewById(R.id.title);
        title.setText(current == null ? R.string.setup_title_first : R.string.setup_title_change);

        connect.setOnClickListener(v -> tryAddress(address.getText().toString()));
        rescan.setOnClickListener(v -> search());
        address.setOnEditorActionListener((v, action, event) -> {
            boolean enter = event != null && event.getKeyCode() == KeyEvent.KEYCODE_ENTER && event.getAction() == KeyEvent.ACTION_DOWN;
            if (action == EditorInfo.IME_ACTION_GO || action == EditorInfo.IME_ACTION_DONE || enter) {
                tryAddress(address.getText().toString());
                return true;
            }
            return false;
        });

        String error = getIntent().getStringExtra(EXTRA_ERROR);
        if (error != null) {
            showProblem(error);
            connect.requestFocus();
        }
        search();
    }

    private static String shown(String origin) {
        return origin.replaceFirst("^http://", "");
    }

    // ---- the status line ---------------------------------------------------

    private void say(String text) {
        status.setActivated(false);
        status.setText(text);
    }

    /** Stays up through a search, so the reason is not wiped by "servers found". */
    private void showProblem(String text) {
        status.setActivated(true);
        status.setText(text);
    }

    private boolean showingProblem() {
        return status.isActivated();
    }

    private void updateProgress() {
        progress.setVisibility(searching || checking ? View.VISIBLE : View.GONE);
    }

    // ---- finding servers ---------------------------------------------------

    private void search() {
        if (searching) return;
        searching = true;
        rescan.setText(R.string.setup_searching_button);
        if (!showingProblem()) say(getString(R.string.setup_searching));
        servers.removeAllViews();
        updateProgress();
        work.execute(() -> {
            boolean online = Server.online(this);
            Map<String, String> found = online ? Discovery.search(SEARCH_MS) : Collections.emptyMap();
            main.post(() -> showServers(found, online));
        });
    }

    private void showServers(Map<String, String> found, boolean online) {
        if (isFinishing() || isDestroyed()) return;
        searching = false;
        rescan.setText(R.string.setup_search_again);
        updateProgress();
        servers.removeAllViews();
        TextView label = findViewById(R.id.address_label);
        label.setText(online && !found.isEmpty() ? R.string.setup_address_label : R.string.setup_address_label_alone);
        if (!online) {
            showProblem(ConnectionProblem.OFFLINE);
            return;
        }
        if (found.isEmpty()) {
            if (!showingProblem()) {
                say(getString(R.string.setup_none));
                if (!checking) address.requestFocus();
            }
            return;
        }
        if (!showingProblem()) say(getString(R.string.setup_found));
        Button focus = null;
        LinearLayout row = null;
        int placed = 0;
        for (Map.Entry<String, String> server : found.entrySet()) {
            if (placed % CARDS_PER_ROW == 0) {
                row = new LinearLayout(this);
                row.setOrientation(LinearLayout.HORIZONTAL);
                // Cards with a third line must not sink to line up text.
                row.setBaselineAligned(false);
                servers.addView(row, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));
            }
            Button card = serverCard(server.getKey(), server.getValue());
            row.addView(card, cardParams());
            placed++;
            if (focus == null || server.getKey().equals(current)) focus = card;
        }
        // Keep a short last row's cards the same width as the rest.
        for (; placed % CARDS_PER_ROW != 0; placed++) {
            View gap = new View(this);
            gap.setVisibility(View.INVISIBLE);
            row.addView(gap, cardParams());
        }
        if (!showingProblem() && !checking) focus.requestFocus();
    }

    private LinearLayout.LayoutParams cardParams() {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(0, dp(100), 1f);
        params.setMargins(dp(6), dp(6), dp(6), dp(6));
        return params;
    }

    /** A found server: its address large, then its port and DVBZig version. */
    private Button serverCard(String origin, String version) {
        Uri uri = Uri.parse(origin);
        String host = uri.getHost() == null ? shown(origin) : uri.getHost();
        SpannableStringBuilder text = new SpannableStringBuilder(host);
        List<String> notes = new ArrayList<>();
        if (uri.getPort() > 0) notes.add(getString(R.string.setup_server_port, uri.getPort()));
        if (version != null && !version.isEmpty()) notes.add(getString(R.string.setup_server_version, version));
        int from = text.length();
        if (!notes.isEmpty()) text.append("\n").append(TextUtils.join(" · ", notes));
        if (origin.equals(current)) text.append("\n").append(getString(R.string.setup_server_current));
        text.setSpan(new RelativeSizeSpan(0.7f), from, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        Button card = new Button(this);
        card.setText(text);
        card.setAllCaps(false);
        card.setTextSize(22);
        card.setLineSpacing(dp(2), 1f);
        card.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        card.setPadding(dp(22), dp(10), dp(22), dp(10));
        card.setTextColor(getColorStateList(R.color.setup_button_text));
        card.setBackgroundResource(R.drawable.setup_card);
        card.setOnClickListener(v -> tryAddress(origin));
        return card;
    }

    private int dp(int value) {
        return (int) (value * getResources().getDisplayMetrics().density);
    }

    // ---- checking one ------------------------------------------------------

    private void tryAddress(String typed) {
        if (checking) return;
        String origin = Server.normalise(typed);
        if (origin == null) {
            String text = typed == null ? "" : typed.trim();
            showProblem(text.isEmpty() ? getString(R.string.setup_empty) : getString(R.string.setup_not_address, text));
            address.requestFocus();
            return;
        }
        checking = true;
        connect.setText(R.string.setup_connecting);
        say(getString(R.string.setup_checking, shown(origin)));
        updateProgress();
        work.execute(() -> {
            String problem = null;
            try {
                if (!Server.online(this)) throw new ConnectionProblem(ConnectionProblem.OFFLINE);
                Server.check(origin);
            } catch (ConnectionProblem failed) {
                problem = failed.getMessage();
            }
            String failure = problem;
            main.post(() -> {
                if (isFinishing() || isDestroyed()) return;
                checking = false;
                connect.setText(R.string.setup_connect);
                updateProgress();
                if (failure != null) {
                    showProblem(failure);
                    return;
                }
                setResult(RESULT_OK, new Intent().putExtra(MainActivity.EXTRA_SERVER, origin));
                finish();
            });
        });
    }

    @Override
    protected void onDestroy() {
        work.shutdownNow();
        super.onDestroy();
    }
}
