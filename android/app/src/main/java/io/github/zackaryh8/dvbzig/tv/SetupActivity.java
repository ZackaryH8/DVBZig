package io.github.zackaryh8.dvbzig.tv;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.KeyEvent;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * First run, a failed connection, or holding BACK: find DVBZig with SSDP,
 * or take an address typed with the on-screen keyboard.
 */
public final class SetupActivity extends Activity {
    static final String EXTRA_CURRENT = "current";
    static final String EXTRA_ERROR = "error";

    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService work = Executors.newSingleThreadExecutor();

    private TextView status;
    private LinearLayout servers;
    private EditText address;
    private Button connect;
    private Button rescan;
    private boolean busy;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(R.layout.activity_setup);
        status = findViewById(R.id.status);
        servers = findViewById(R.id.servers);
        address = findViewById(R.id.address);
        connect = findViewById(R.id.connect);
        rescan = findViewById(R.id.rescan);

        String current = getIntent().getStringExtra(EXTRA_CURRENT);
        if (current != null) address.setText(current.replaceFirst("^http://", ""));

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
        if (error != null && current != null) {
            status.setText(getString(R.string.setup_failed, current, error));
            connect.requestFocus();
            searchQuietly();
        } else {
            search();
        }
    }

    private void search() {
        status.setText(R.string.setup_searching);
        searchQuietly();
    }

    /** Lists servers without overwriting a connection error already shown. */
    private void searchQuietly() {
        servers.removeAllViews();
        work.execute(() -> {
            Set<String> found = Discovery.search(2500);
            main.post(() -> showServers(found));
        });
    }

    private void showServers(Set<String> found) {
        if (isFinishing()) return;
        servers.removeAllViews();
        CharSequence shown = status.getText();
        boolean showingError = shown != null && !shown.toString().equals(getString(R.string.setup_searching));
        if (found.isEmpty()) {
            if (!showingError) status.setText(R.string.setup_none);
            address.requestFocus();
            return;
        }
        if (!showingError) status.setText(R.string.setup_found);
        Button first = null;
        for (String origin : found) {
            Button button = new Button(this);
            button.setText(origin.replaceFirst("^http://", ""));
            button.setAllCaps(false);
            button.setTextSize(20);
            button.setTextColor(getColorStateList(R.color.setup_button_text));
            button.setBackgroundResource(R.drawable.setup_button);
            button.setOnClickListener(v -> tryAddress(origin));
            LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT,
                    (int) (52 * getResources().getDisplayMetrics().density));
            params.bottomMargin = (int) (8 * getResources().getDisplayMetrics().density);
            servers.addView(button, params);
            if (first == null) first = button;
        }
        if (!showingError) first.requestFocus();
    }

    private void tryAddress(String typed) {
        if (busy) return;
        String origin = Server.normalise(typed);
        if (origin == null) {
            status.setText(getString(R.string.setup_failed, typed, "not an address"));
            address.requestFocus();
            return;
        }
        busy = true;
        status.setText(getString(R.string.setup_checking, origin));
        work.execute(() -> {
            String problem = null;
            try {
                Server.check(origin);
            } catch (Exception error) {
                problem = error.getMessage() == null ? error.getClass().getSimpleName() : error.getMessage();
            }
            String failure = problem;
            main.post(() -> {
                busy = false;
                if (isFinishing()) return;
                if (failure != null) {
                    status.setText(getString(R.string.setup_failed, origin, failure));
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
