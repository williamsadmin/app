package uk.co.williamsadmin.app;

import android.appwidget.AppWidgetManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

/**
 * Lets the web pages hand the home screen widgets what they need to fetch
 * data on their own: the Supabase address, its public key and this phone's
 * widget key (the same as on iPhone). Kept in the app's private settings.
 */
@CapacitorPlugin(name = "WidgetBridge")
public class WidgetBridgePlugin extends Plugin {

    static final String PREFS = "homestead_widgets";

    static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    @PluginMethod
    public void setKey(PluginCall call) {
        String key = call.getString("key"), url = call.getString("url"), anonKey = call.getString("anonKey");
        if (key == null || url == null || anonKey == null) {
            call.reject("key, url and anonKey are needed");
            return;
        }
        SharedPreferences p = prefs(getContext());
        boolean changed = !key.equals(p.getString("widgetKey", null));
        SharedPreferences.Editor e = p.edit()
            .putString("widgetKey", key)
            .putString("supabaseUrl", url)
            .putString("supabaseAnonKey", anonKey);
        if (changed) e.remove("lastData");
        e.apply();
        refreshWidgets(getContext());
        call.resolve();
    }

    @PluginMethod
    public void clear(PluginCall call) {
        prefs(getContext()).edit().clear().apply();
        refreshWidgets(getContext());
        call.resolve();
    }

    @PluginMethod
    public void reload(PluginCall call) {
        refreshWidgets(getContext());
        call.resolve();
    }

    /**
     * Whether notifications can work in this build: they need the Firebase
     * settings (google-services.json) built in. Without them, asking Android
     * for a notification address would stop the app.
     */
    @PluginMethod
    public void canPush(PluginCall call) {
        Context c = getContext();
        int id = c.getResources().getIdentifier("google_app_id", "string", c.getPackageName());
        JSObject r = new JSObject();
        r.put("ok", id != 0);
        call.resolve(r);
    }

    /** Asks every Homestead widget on the home screen to fetch again. */
    static void refreshWidgets(Context context) {
        AppWidgetManager manager = AppWidgetManager.getInstance(context);
        if (manager == null) return;
        for (Class<?> widget : Widgets.ALL) {
            int[] ids = manager.getAppWidgetIds(new ComponentName(context, widget));
            if (ids.length == 0) continue;
            Intent i = new Intent(context, widget);
            i.setAction(AppWidgetManager.ACTION_APPWIDGET_UPDATE);
            i.putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids);
            context.sendBroadcast(i);
        }
    }
}
