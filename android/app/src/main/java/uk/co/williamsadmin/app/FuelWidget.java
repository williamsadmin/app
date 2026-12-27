package uk.co.williamsadmin.app;

import android.content.Context;
import android.os.Bundle;
import android.widget.RemoteViews;
import java.util.Locale;
import org.json.JSONObject;

/** Fuel: average MPG and cost per mile for the car you filled up last. */
public class FuelWidget extends Widgets.Provider {

    static final int ACCENT = 0xFFFF8A3D;

    @Override
    RemoteViews build(Context context, Widgets.State s, Bundle options) {
        RemoteViews v = Widgets.notReady(context, s, "fuel", R.drawable.widget_bg_fuel, R.drawable.widget_icon_fuel, "Fuel", ACCENT,
            "No fill-ups yet.", "Couldn't load your fill-ups yet.");
        if (v == null) {
            JSONObject f = s.part("fuel");
            String vehicle = f.isNull("vehicle") ? "Fuel" : f.optString("vehicle", "Fuel");
            Double mpg = Widgets.number(f, "mpg"), ppm = Widgets.number(f, "ppm"), days = Widgets.number(f, "last_days");
            v = mpg != null
                ? Widgets.big(context, R.drawable.widget_bg_fuel, R.drawable.widget_icon_fuel, vehicle, ACCENT, String.format(Locale.UK, "%.1f", mpg), "mpg")
                : Widgets.big(context, R.drawable.widget_bg_fuel, R.drawable.widget_icon_fuel, vehicle, ACCENT, "No MPG yet", null);
            if (mpg == null) v.setFloat(R.id.hs_big, "setTextSize", 18);
            Widgets.line(v, R.id.hs_line1, ppm == null ? null : String.format(Locale.UK, "%.1fp a mile", ppm), ACCENT);
            String last = null;
            if (days != null) {
                int d = (int) Math.round(days);
                last = d == 0 ? "Filled up today" : d == 1 ? "Filled up yesterday" : "Filled up " + d + " days ago";
            }
            Widgets.line(v, R.id.hs_line2, last, Widgets.DIM);
        }
        v.setOnClickPendingIntent(R.id.hs_root, Widgets.open(context, "/fuel/index.html", 3));
        return v;
    }
}
