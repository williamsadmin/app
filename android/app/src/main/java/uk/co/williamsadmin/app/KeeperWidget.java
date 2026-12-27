package uk.co.williamsadmin.app;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.os.Bundle;
import android.widget.RemoteViews;
import java.util.Calendar;
import org.json.JSONArray;
import org.json.JSONObject;

/** Eggs: collected today and over the last 7 days. */
public class KeeperWidget extends Widgets.Provider {

    static final int ACCENT = 0xFFA49F68;

    @Override
    RemoteViews build(Context context, Widgets.State s, Bundle options) {
        RemoteViews v = Widgets.notReady(context, s, "keeper", R.drawable.widget_bg_keeper, R.drawable.widget_icon_keeper, "Eggs", ACCENT,
            "No eggs logged yet.", "Couldn't load your eggs yet.");
        if (v == null) {
            JSONObject k = s.part("keeper");
            boolean wide = Widgets.width(options) >= 200;
            v = wide ? new RemoteViews(context.getPackageName(), R.layout.widget_keeper)
                     : Widgets.big(context, R.drawable.widget_bg_keeper, R.drawable.widget_icon_keeper, "Eggs", ACCENT, "", null);
            Widgets.header(v, R.drawable.widget_icon_keeper, "Eggs", ACCENT);
            v.setTextViewText(R.id.hs_big, String.valueOf(k.optInt("today")));
            Widgets.line(v, R.id.hs_line1, "today", Widgets.DIM);
            Widgets.line(v, R.id.hs_line2, k.optInt("week") + " in 7 days", ACCENT);
            if (wide) v.setImageViewBitmap(R.id.keeper_chart, chart(context, k.optJSONArray("days")));
        }
        v.setOnClickPendingIntent(R.id.hs_root, Widgets.open(context, "/keeper/index.html#eggs", 4));
        return v;
    }

    /** The last 7 days as bars, today's brightest, with the count above and the day below. */
    private static Bitmap chart(Context context, JSONArray days) {
        float dp = context.getResources().getDisplayMetrics().density;
        int n = 7;
        int[] counts = new int[n];
        int peak = 1;
        for (int i = 0; i < n; i++) {
            counts[i] = days == null ? 0 : days.optInt(days.length() - n + i, 0);
            peak = Math.max(peak, counts[i]);
        }
        float barW = 14 * dp, gap = 6 * dp, barMax = 64 * dp, label = 12 * dp;
        int w = Math.round(n * barW + (n - 1) * gap), h = Math.round(barMax + 2 * label + 6 * dp);
        Bitmap b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(b);
        Paint bar = new Paint(Paint.ANTI_ALIAS_FLAG);
        Paint text = new Paint(Paint.ANTI_ALIAS_FLAG);
        text.setColor(Widgets.DIM);
        text.setTextSize(9 * dp);
        text.setTextAlign(Paint.Align.CENTER);
        Paint bold = new Paint(text);
        bold.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        String letters = "SMTWTFS";
        Calendar day = Calendar.getInstance();
        day.add(Calendar.DAY_OF_YEAR, -(n - 1));
        float bottom = h - label - 3 * dp;
        for (int i = 0; i < n; i++) {
            float x = i * (barW + gap), cx = x + barW / 2;
            float bh = Math.max(3 * dp, counts[i] / (float) peak * barMax);
            bar.setColor(i == n - 1 ? KeeperWidget.ACCENT : (KeeperWidget.ACCENT & 0x00FFFFFF) | 0x8C000000);
            c.drawRoundRect(new RectF(x, bottom - bh, x + barW, bottom), 3 * dp, 3 * dp, bar);
            c.drawText(String.valueOf(counts[i]), cx, bottom - bh - 3 * dp, bold);
            c.drawText(String.valueOf(letters.charAt(day.get(Calendar.DAY_OF_WEEK) - 1)), cx, h - 2 * dp, text);
            day.add(Calendar.DAY_OF_YEAR, 1);
        }
        return b;
    }
}
