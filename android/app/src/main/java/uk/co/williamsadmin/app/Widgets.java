package uk.co.williamsadmin.app;

import android.app.PendingIntent;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Bundle;
import android.view.View;
import android.widget.RemoteViews;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Locale;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * What the four home screen widgets share: fetching your data from Supabase
 * (homestead_widget_data, as on iPhone), keeping the last good copy for
 * when the phone is offline, and the common looks.
 */
public final class Widgets {

    static final Class<?>[] ALL = { WeekWidget.class, TodoWidget.class, GiftWidget.class, FuelWidget.class, KeeperWidget.class };

    static final int DIM = 0x99FFFFFF;
    static final int LATE = 0xFFFF6B6B;
    static final int GOOD = 0xFF3DDC97;

    private Widgets() {}

    /** What a widget shows: nothing until the app is logged in on this phone. */
    static final class State {
        final boolean loggedIn;
        final JSONObject data;

        State(boolean loggedIn, JSONObject data) {
            this.loggedIn = loggedIn;
            this.data = data;
        }

        boolean off(String app) {
            JSONArray off = data == null ? null : data.optJSONArray("off");
            if (off == null) return false;
            for (int i = 0; i < off.length(); i++) if (app.equals(off.optString(i))) return true;
            return false;
        }

        JSONObject part(String app) {
            return data == null ? null : data.optJSONObject(app);
        }
    }

    /** The last data fetched, without going online. */
    static State cached(Context context) {
        SharedPreferences p = WidgetBridgePlugin.prefs(context);
        if (p.getString("widgetKey", null) == null) return new State(false, null);
        return new State(true, parse(p.getString("lastData", null)));
    }

    /** Fresh data from Supabase, or the last good copy if that fails. */
    static synchronized State fetch(Context context) {
        SharedPreferences p = WidgetBridgePlugin.prefs(context);
        String key = p.getString("widgetKey", null), base = p.getString("supabaseUrl", null), anon = p.getString("supabaseAnonKey", null);
        if (key == null || base == null || anon == null) return new State(false, null);
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(base + "/rest/v1/rpc/homestead_widget_data").openConnection();
            c.setRequestMethod("POST");
            c.setConnectTimeout(8000);
            c.setReadTimeout(8000);
            c.setDoOutput(true);
            c.setRequestProperty("apikey", anon);
            c.setRequestProperty("Content-Type", "application/json");
            byte[] body = new JSONObject().put("p_key", key).toString().getBytes(StandardCharsets.UTF_8);
            try (OutputStream out = c.getOutputStream()) {
                out.write(body);
            }
            if (c.getResponseCode() == 200) {
                String text = read(c.getInputStream());
                JSONObject data = parse(text);
                if (data != null) {
                    // Logged out (or this phone's key removed) since the last look.
                    if (key.equals(p.getString("widgetKey", null))) p.edit().putString("lastData", text).apply();
                    return new State(true, data);
                }
            }
        } catch (Exception e) {
            // Offline or the server didn't answer: the last good data below.
        } finally {
            if (c != null) c.disconnect();
        }
        return cached(context);
    }

    private static String read(InputStream in) throws java.io.IOException {
        try (InputStream s = in) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = s.read(buf)) > 0; ) out.write(buf, 0, n);
            return out.toString("UTF-8");
        }
    }

    private static JSONObject parse(String text) {
        if (text == null) return null;
        try {
            return new JSONObject(text);
        } catch (Exception e) {
            return null;
        }
    }

    /** Tapping a widget opens the app it's about. */
    static PendingIntent open(Context context, String path, int request) {
        Intent i = new Intent(context, MainActivity.class);
        i.setAction(Intent.ACTION_VIEW);
        i.putExtra(MainActivity.EXTRA_PATH, path);
        i.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        return PendingIntent.getActivity(context, request, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    /** The header every widget has: its icon and name in its colour. */
    static void header(RemoteViews v, int icon, String title, int accent) {
        v.setImageViewResource(R.id.hs_icon, icon);
        v.setTextViewText(R.id.hs_title, title);
        v.setTextColor(R.id.hs_title, accent);
    }

    /** A widget with just a message: log in, turned off, nothing yet. */
    static RemoteViews message(Context context, int bg, int icon, String title, int accent, String text) {
        RemoteViews v = new RemoteViews(context.getPackageName(), R.layout.widget_message);
        v.setInt(R.id.hs_root, "setBackgroundResource", bg);
        header(v, icon, title, accent);
        v.setTextViewText(R.id.hs_message, text);
        return v;
    }

    /** The common states before there's anything to show; null when there is. */
    static RemoteViews notReady(Context context, State s, String app, int bg, int icon, String title, int accent, String none, String failed) {
        if (!s.loggedIn) return message(context, bg, icon, title, accent, "Open Homestead and log in to see this.");
        if (s.off(app)) return message(context, bg, icon, title, accent, "Turned off in Home \u2192 Account.");
        if (s.part(app) != null) return null;
        return message(context, bg, icon, title, accent, s.data != null && none != null ? none : failed);
    }

    /** The big-number layout: a number, its label and two lines under it. */
    static RemoteViews big(Context context, int bg, int icon, String title, int accent, String number, String unit) {
        RemoteViews v = new RemoteViews(context.getPackageName(), R.layout.widget_big);
        v.setInt(R.id.hs_root, "setBackgroundResource", bg);
        header(v, icon, title, accent);
        v.setTextViewText(R.id.hs_big, number);
        v.setTextViewText(R.id.hs_unit, unit);
        v.setViewVisibility(R.id.hs_unit, unit == null || unit.isEmpty() ? View.GONE : View.VISIBLE);
        line(v, R.id.hs_line1, null, 0);
        line(v, R.id.hs_line2, null, 0);
        return v;
    }

    static void line(RemoteViews v, int id, String text, int colour) {
        v.setViewVisibility(id, text == null ? View.GONE : View.VISIBLE);
        if (text != null) {
            v.setTextViewText(id, text);
            v.setTextColor(id, colour);
        }
    }

    /** How big the widget is on the home screen, in dp. */
    static int width(Bundle options) {
        return options == null ? 0 : options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0);
    }

    static int height(Bundle options) {
        return options == null ? 0 : options.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 0);
    }

    static String money(double v) {
        double a = Math.abs(v);
        String s = a == Math.rint(a) ? "\u00a3" + (long) a : String.format(Locale.UK, "\u00a3%.2f", a);
        return v < 0 ? "-" + s : s;
    }

    static int colour(String hex, int fallback) {
        try {
            return hex == null || hex.isEmpty() ? fallback : Color.parseColor(hex.startsWith("#") ? hex : "#" + hex);
        } catch (Exception e) {
            return fallback;
        }
    }

    /** A number from the data that may be missing (JSON null). */
    static Double number(JSONObject o, String key) {
        return o == null || o.isNull(key) || !o.has(key) ? null : o.optDouble(key);
    }

    /** One widget kind: fetches in the background, then draws every copy of it. */
    abstract static class Provider extends AppWidgetProvider {

        abstract RemoteViews build(Context context, State state, Bundle options);

        @Override
        public void onUpdate(Context context, AppWidgetManager manager, int[] ids) {
            final PendingResult result = goAsync();
            final Context app = context.getApplicationContext();
            new Thread(() -> {
                try {
                    // Something to look at straight away, then the fresh data.
                    draw(app, manager, ids, cached(app));
                    draw(app, manager, ids, fetch(app));
                } finally {
                    result.finish();
                }
            }).start();
        }

        @Override
        public void onAppWidgetOptionsChanged(Context context, AppWidgetManager manager, int id, Bundle options) {
            draw(context, manager, new int[] { id }, cached(context));
        }

        private void draw(Context context, AppWidgetManager manager, int[] ids, State state) {
            for (int id : ids) {
                try {
                    manager.updateAppWidget(id, build(context, state, manager.getAppWidgetOptions(id)));
                } catch (Exception e) {
                    // One widget going wrong mustn't stop the others.
                }
            }
        }
    }
}
