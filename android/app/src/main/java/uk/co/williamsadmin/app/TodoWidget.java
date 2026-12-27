package uk.co.williamsadmin.app;

import android.content.Context;
import android.os.Bundle;
import android.view.View;
import android.widget.RemoteViews;
import org.json.JSONArray;
import org.json.JSONObject;

/** To Do: your most important tasks, and how many are overdue. */
public class TodoWidget extends Widgets.Provider {

    static final int ACCENT = 0xFFA78BFA;
    static final int[][] ROWS = {
        { R.id.row1, R.id.row1_badge, R.id.row1_title, R.id.row1_sub },
        { R.id.row2, R.id.row2_badge, R.id.row2_title, R.id.row2_sub },
        { R.id.row3, R.id.row3_badge, R.id.row3_title, R.id.row3_sub },
        { R.id.row4, R.id.row4_badge, R.id.row4_title, R.id.row4_sub },
        { R.id.row5, R.id.row5_badge, R.id.row5_title, R.id.row5_sub },
        { R.id.row6, R.id.row6_badge, R.id.row6_title, R.id.row6_sub },
        { R.id.row7, R.id.row7_badge, R.id.row7_title, R.id.row7_sub },
        { R.id.row8, R.id.row8_badge, R.id.row8_title, R.id.row8_sub }
    };
    static final int[] BADGES = {
        R.drawable.widget_badge_0, R.drawable.widget_badge_1, R.drawable.widget_badge_2,
        R.drawable.widget_badge_3, R.drawable.widget_badge_4, R.drawable.widget_badge_5
    };

    @Override
    RemoteViews build(Context context, Widgets.State s, Bundle options) {
        RemoteViews v = Widgets.notReady(context, s, "todo", R.drawable.widget_bg_todo, R.drawable.widget_icon_todo, "To Do", ACCENT,
            null, "Couldn't load your tasks yet.");
        if (v == null) {
            JSONObject todo = s.part("todo");
            int open = todo.optInt("open"), overdue = todo.optInt("overdue");
            if (Widgets.width(options) < 200) {
                v = Widgets.big(context, R.drawable.widget_bg_todo, R.drawable.widget_icon_todo, "To Do", ACCENT, String.valueOf(open), null);
                Widgets.line(v, R.id.hs_line1, open == 1 ? "task to do" : "tasks to do", Widgets.DIM);
                Widgets.line(v, R.id.hs_line2, overdue > 0 ? overdue + " overdue" : null, Widgets.LATE);
            } else {
                v = list(context, todo, open, overdue, Widgets.height(options) >= 250 ? 8 : 3);
            }
        }
        v.setOnClickPendingIntent(R.id.hs_root, Widgets.open(context, "/todo/index.html", 1));
        return v;
    }

    private RemoteViews list(Context context, JSONObject todo, int open, int overdue, int max) {
        RemoteViews v = new RemoteViews(context.getPackageName(), R.layout.widget_todo);
        Widgets.header(v, R.drawable.widget_icon_todo, "To Do", ACCENT);
        v.setTextViewText(R.id.todo_summary, overdue > 0 ? open + " to do \u00b7 " + overdue + " overdue" : open + " to do");
        v.setTextColor(R.id.todo_summary, overdue > 0 ? Widgets.LATE : Widgets.DIM);
        JSONArray tasks = todo.optJSONArray("tasks");
        int n = tasks == null ? 0 : tasks.length();
        v.setViewVisibility(R.id.todo_empty, n == 0 ? View.VISIBLE : View.GONE);
        for (int i = 0; i < ROWS.length; i++) {
            int[] row = ROWS[i];
            JSONObject t = i < Math.min(n, max) ? tasks.optJSONObject(i) : null;
            v.setViewVisibility(row[0], t == null ? View.GONE : View.VISIBLE);
            if (t == null) continue;
            int shown = Math.max(0, Math.min(5, t.optInt("shown")));
            v.setTextViewText(row[1], String.valueOf(shown));
            v.setInt(row[1], "setBackgroundResource", BADGES[shown]);
            v.setTextViewText(row[2], t.optString("title"));
            Double days = Widgets.number(t, "days_left");
            String sub = subtitle(t.isNull("category") ? null : t.optString("category", null), days);
            v.setViewVisibility(row[3], sub == null ? View.GONE : View.VISIBLE);
            if (sub != null) {
                v.setTextViewText(row[3], sub);
                v.setTextColor(row[3], days != null && days < 0 ? Widgets.LATE : Widgets.DIM);
            }
        }
        return v;
    }

    private static String subtitle(String category, Double daysLeft) {
        StringBuilder b = new StringBuilder();
        if (category != null && !category.isEmpty()) b.append(category);
        if (daysLeft != null) {
            int d = (int) Math.round(daysLeft);
            if (b.length() > 0) b.append(" \u00b7 ");
            if (d < 0) b.append("Overdue by ").append(-d).append(d == -1 ? " day" : " days");
            else if (d == 0) b.append("Due today");
            else if (d == 1) b.append("Due tomorrow");
            else b.append("Due in ").append(d).append(" days");
        }
        return b.length() == 0 ? null : b.toString();
    }
}
