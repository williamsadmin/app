package uk.co.williamsadmin.app;

import android.content.Context;
import android.os.Bundle;
import android.view.View;
import android.widget.RemoteViews;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;
import org.json.JSONArray;
import org.json.JSONObject;

/** Next 7 days, as on Home: To Do deadlines, occasions and withdrawal end dates. */
public class WeekWidget extends Widgets.Provider {

    static final int ACCENT = 0xFFA78BFA;
    static final String NAME = "Next 7 days";
    static final int[][] ROWS = {
        { R.id.wk1_day, R.id.wk1, R.id.wk1_bar, R.id.wk1_title, R.id.wk1_sub, R.id.wk1_badge },
        { R.id.wk2_day, R.id.wk2, R.id.wk2_bar, R.id.wk2_title, R.id.wk2_sub, R.id.wk2_badge },
        { R.id.wk3_day, R.id.wk3, R.id.wk3_bar, R.id.wk3_title, R.id.wk3_sub, R.id.wk3_badge },
        { R.id.wk4_day, R.id.wk4, R.id.wk4_bar, R.id.wk4_title, R.id.wk4_sub, R.id.wk4_badge },
        { R.id.wk5_day, R.id.wk5, R.id.wk5_bar, R.id.wk5_title, R.id.wk5_sub, R.id.wk5_badge },
        { R.id.wk6_day, R.id.wk6, R.id.wk6_bar, R.id.wk6_title, R.id.wk6_sub, R.id.wk6_badge },
        { R.id.wk7_day, R.id.wk7, R.id.wk7_bar, R.id.wk7_title, R.id.wk7_sub, R.id.wk7_badge },
        { R.id.wk8_day, R.id.wk8, R.id.wk8_bar, R.id.wk8_title, R.id.wk8_sub, R.id.wk8_badge }
    };

    @Override
    RemoteViews build(Context context, Widgets.State s, Bundle options) {
        RemoteViews v = Widgets.notReady(context, s, "week", R.drawable.widget_bg_todo, R.drawable.widget_icon_week, NAME, ACCENT,
            null, "Couldn't load what's coming up yet.");
        if (v == null) {
            JSONObject week = s.part("week");
            int count = week.optInt("count");
            JSONArray items = week.optJSONArray("items");
            JSONObject next = items != null && items.length() > 0 ? items.optJSONObject(0) : null;
            if (Widgets.width(options) < 200) {
                v = Widgets.big(context, R.drawable.widget_bg_todo, R.drawable.widget_icon_week, NAME, ACCENT, String.valueOf(count), null);
                Widgets.line(v, R.id.hs_line1, count == 1 ? "thing coming up" : "things coming up", Widgets.DIM);
                Widgets.line(v, R.id.hs_line2, next == null ? null : when(next) + ": " + next.optString("title"), 0xFFFFFFFF);
            } else {
                boolean large = Widgets.height(options) >= 250;
                v = list(context, count, items, large ? 6 : 3, large);
            }
        }
        v.setOnClickPendingIntent(R.id.hs_root, Widgets.open(context, "/index.html", 5));
        return v;
    }

    /** Medium: each row says when. Large: a heading for each day. */
    private RemoteViews list(Context context, int count, JSONArray items, int max, boolean byDay) {
        RemoteViews v = new RemoteViews(context.getPackageName(), R.layout.widget_week);
        Widgets.header(v, R.drawable.widget_icon_week, NAME, ACCENT);
        v.setTextViewText(R.id.week_summary, count > 0 ? count + " coming up" : "");
        int n = items == null ? 0 : Math.min(items.length(), max);
        v.setViewVisibility(R.id.week_empty, n == 0 ? View.VISIBLE : View.GONE);
        String lastDate = null;
        for (int i = 0; i < ROWS.length; i++) {
            int[] row = ROWS[i];
            JSONObject e = i < n ? items.optJSONObject(i) : null;
            v.setViewVisibility(row[1], e == null ? View.GONE : View.VISIBLE);
            boolean newDay = e != null && byDay && !e.optString("date").equals(lastDate);
            v.setViewVisibility(row[0], newDay ? View.VISIBLE : View.GONE);
            if (e == null) continue;
            if (newDay) v.setTextViewText(row[0], dayLabel(e));
            lastDate = e.optString("date");
            String app = e.optString("app");
            v.setImageViewResource(row[2], "gift".equals(app) ? R.drawable.widget_bar_gift
                : "keeper".equals(app) ? R.drawable.widget_bar_keeper : R.drawable.widget_bar_todo);
            v.setTextViewText(row[3], e.optString("title"));
            String time = e.isNull("time") ? null : e.optString("time", null);
            String sub = byDay ? (time == null ? appName(app) : time + " \u00b7 " + appName(app))
                : when(e) + " \u00b7 " + appName(app);
            v.setTextViewText(row[4], sub);
            boolean badge = "todo".equals(app) && !e.isNull("shown");
            v.setViewVisibility(row[5], badge ? View.VISIBLE : View.GONE);
            if (badge) {
                int shown = Math.max(0, Math.min(5, e.optInt("shown")));
                v.setTextViewText(row[5], String.valueOf(shown));
                v.setInt(row[5], "setBackgroundResource", TodoWidget.BADGES[shown]);
            }
        }
        boolean more = count > n && n > 0;
        v.setViewVisibility(R.id.week_more, more ? View.VISIBLE : View.GONE);
        if (more) v.setTextViewText(R.id.week_more, "+ " + (count - n) + " more");
        return v;
    }

    private static String appName(String app) {
        return "gift".equals(app) ? "Occasions" : "keeper".equals(app) ? "Keeper" : "To Do";
    }

    /** "Today", "Tomorrow" or "Thu 31 Dec", with the time if there is one. */
    private static String when(JSONObject e) {
        String day = dayLabel(e);
        String time = e.isNull("time") ? null : e.optString("time", null);
        return time == null ? day : day + " " + time;
    }

    private static String dayLabel(JSONObject e) {
        int days = e.optInt("days", -1);
        if (days == 0) return "Today";
        if (days == 1) return "Tomorrow";
        try {
            SimpleDateFormat in = new SimpleDateFormat("yyyy-MM-dd", Locale.UK);
            in.setTimeZone(TimeZone.getTimeZone("UTC"));
            Date d = in.parse(e.optString("date"));
            SimpleDateFormat out = new SimpleDateFormat("EEE d MMM", Locale.UK);
            out.setTimeZone(TimeZone.getTimeZone("UTC"));
            return out.format(d);
        } catch (Exception x) {
            return e.optString("date");
        }
    }
}
