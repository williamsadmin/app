package uk.co.williamsadmin.app;

import android.content.Context;
import android.os.Bundle;
import android.widget.RemoteViews;
import org.json.JSONObject;

/** Occasions countdown: days to your next occasion, who's still to do and the budget left. */
public class GiftWidget extends Widgets.Provider {

    static final int ACCENT = 0xFFF472B6;

    @Override
    RemoteViews build(Context context, Widgets.State s, Bundle options) {
        RemoteViews v = Widgets.notReady(context, s, "gift", R.drawable.widget_bg_gift, R.drawable.widget_icon_gift, "Occasions", ACCENT,
            "No upcoming occasions.", "Couldn't load your lists yet.");
        if (v == null) {
            JSONObject g = s.part("gift");
            String name = g.optString("name", "Gift");
            int days = g.optInt("days"), people = g.optInt("people"), done = g.optInt("done");
            String bigText = days == 0 ? "Today" : String.valueOf(days);
            String unit = days == 0 ? null : days == 1 ? "day to go" : "days to go";
            String left = people == 0 ? "No one added yet" : people == done ? "Everyone done" : (people - done) + " of " + people + " still to do";
            int leftColour = people > done ? ACCENT : Widgets.GOOD;
            if (Widgets.width(options) < 200) {
                v = Widgets.big(context, R.drawable.widget_bg_gift, R.drawable.widget_icon_gift, name, ACCENT, bigText, unit);
                Widgets.line(v, R.id.hs_line1, left, leftColour);
            } else {
                v = new RemoteViews(context.getPackageName(), R.layout.widget_gift);
                Widgets.header(v, R.drawable.widget_icon_gift, name, ACCENT);
                v.setTextViewText(R.id.hs_big, bigText);
                v.setTextViewText(R.id.hs_unit, unit == null ? " " : unit);
                v.setTextViewText(R.id.gift_people, left);
                v.setTextColor(R.id.gift_people, leftColour);
                Double budget = Widgets.number(g, "budget");
                double spent = g.optDouble("spent", 0);
                if (budget != null) {
                    double rest = budget - spent;
                    v.setTextViewText(R.id.gift_money, rest < 0 ? Widgets.money(-rest) + " over" : Widgets.money(rest) + " left");
                    v.setTextColor(R.id.gift_money, rest < 0 ? Widgets.LATE : 0xFFFFFFFF);
                    v.setTextViewText(R.id.gift_money_label, "of " + Widgets.money(budget) + " budget");
                } else {
                    v.setTextViewText(R.id.gift_money, Widgets.money(spent));
                    v.setTextColor(R.id.gift_money, 0xFFFFFFFF);
                    v.setTextViewText(R.id.gift_money_label, "Spent so far");
                }
            }
        }
        v.setOnClickPendingIntent(R.id.hs_root, Widgets.open(context, "/gift/index.html", 2));
        return v;
    }
}
