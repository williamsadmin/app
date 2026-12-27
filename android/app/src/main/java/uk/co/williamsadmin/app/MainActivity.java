package uk.co.williamsadmin.app;

import android.content.Intent;
import android.os.Bundle;
import com.getcapacitor.BridgeActivity;

/** The app's screen: the web pages, plus the widget link (WidgetBridge). */
public class MainActivity extends BridgeActivity {

    /** Which page a widget asks for, e.g. "/todo/index.html". */
    static final String EXTRA_PATH = "uk.co.williamsadmin.app.PATH";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        registerPlugin(WidgetBridgePlugin.class);
        super.onCreate(savedInstanceState);
        openFrom(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        openFrom(intent);
    }

    private void openFrom(Intent intent) {
        String path = intent == null ? null : intent.getStringExtra(EXTRA_PATH);
        if (path == null || !path.matches("/[a-z]*/?(index\\.html)?(#[a-z0-9=-]*)?")) return;
        intent.removeExtra(EXTRA_PATH);
        if (getBridge() == null || getBridge().getWebView() == null) return;
        String url = getBridge().getLocalUrl() + path;
        getBridge().getWebView().post(() -> getBridge().getWebView().loadUrl(url));
    }
}
