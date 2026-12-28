import WidgetKit
import SwiftUI

private let accent = Color(hex: "#A78BFA")
private let icon = "calendar"
private let name = "Next 7 days"

/// Next 7 days, as on Home: To Do deadlines, occasions and Keeper
/// withdrawal end dates from today to a week ahead.
struct WeekWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WeekWidget", provider: HSProvider()) { entry in
            WeekWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(hex: "#0F1016") }
        }
        .configurationDisplayName(name)
        .description("What's coming up: deadlines, occasions and withdrawal dates.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct WeekWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: HSEntry

    var body: some View {
        Group {
            if !entry.loggedIn {
                LogInView(icon: icon, title: name, accent: accent)
            } else if let week = entry.data?.week {
                switch family {
                case .systemSmall: small(week)
                case .systemLarge: grouped(week, max: 7)
                default: list(week, max: 3)
                }
            } else {
                EmptyMessage(icon: icon, title: name, accent: accent, text: "Couldn't load what's coming up yet.")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: Sizes

    private func small(_ week: WeekData) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WidgetHeader(icon: icon, title: name, accent: accent)
            Spacer(minLength: 0)
            Text("\(week.count)")
                .font(.system(size: 40, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
            Text(week.count == 1 ? "thing coming up" : "things coming up")
                .font(.caption)
                .foregroundStyle(Color.dim)
            if let next = week.items.first {
                HStack(spacing: 5) {
                    bar(next).frame(height: 24)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(next.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(when(next))
                            .font(.caption2)
                            .foregroundStyle(Color.dim)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func list(_ week: WeekData, max: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            head(week)
            if week.items.isEmpty {
                nothing()
            } else {
                ForEach(Array(week.items.prefix(max).enumerated()), id: \.offset) { _, item in
                    row(item, sub: "\(when(item)) · \(appName(item.app))")
                }
                more(week, shown: min(max, week.items.count))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Large: under a heading for each day.
    private func grouped(_ week: WeekData, max: Int) -> some View {
        let items = Array(week.items.prefix(max))
        return VStack(alignment: .leading, spacing: 6) {
            head(week)
            if items.isEmpty {
                nothing()
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                    if i == 0 || items[i - 1].date != item.date {
                        Text(dayLabel(item).uppercased())
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.dim)
                            .padding(.top, i == 0 ? 0 : 3)
                    }
                    row(item, sub: [item.time, appName(item.app)].compactMap { $0 }.joined(separator: " · "))
                }
                more(week, shown: items.count)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Pieces

    private func head(_ week: WeekData) -> some View {
        HStack {
            WidgetHeader(icon: icon, title: name, accent: accent)
            Spacer()
            if week.count > 0 {
                Text("\(week.count) coming up")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.dim)
            }
        }
    }

    private func nothing() -> some View {
        VStack(alignment: .leading) {
            Spacer(minLength: 0)
            Text("Nothing in the next 7 days.").font(.subheadline).foregroundStyle(Color.dim)
        }
    }

    @ViewBuilder
    private func more(_ week: WeekData, shown: Int) -> some View {
        if week.count > shown {
            Text("+ \(week.count - shown) more")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.dim)
        }
    }

    private func row(_ item: WeekItem, sub: String) -> some View {
        HStack(spacing: 8) {
            bar(item).frame(height: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(sub)
                    .font(.caption2)
                    .foregroundStyle(Color.dim)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if item.app == "todo", let p = item.shown {
                Text("\(p)")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(Color(hex: "#101218"))
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.priority(p)))
            }
        }
    }

    private func bar(_ item: WeekItem) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(colour(item.app)).frame(width: 4)
    }

    private func colour(_ app: String) -> Color {
        switch app {
        case "gift": return Color(hex: "#F472B6")
        case "keeper": return Color(hex: "#A49F68")
        default: return Color(hex: "#A78BFA")
        }
    }

    private func appName(_ app: String) -> String {
        switch app {
        case "gift": return "Occasions"
        case "keeper": return "Keeper"
        default: return "To Do"
        }
    }

    /// "Today", "Tomorrow" or "Thu 31 Dec", with the time if there is one.
    private func when(_ item: WeekItem) -> String {
        let day = dayLabel(item)
        if let t = item.time { return "\(day) \(t)" }
        return day
    }

    private func dayLabel(_ item: WeekItem) -> String {
        if item.days == 0 { return "Today" }
        if item.days == 1 { return "Tomorrow" }
        let parse = DateFormatter()
        parse.locale = Locale(identifier: "en_GB")
        parse.timeZone = TimeZone(identifier: "UTC")
        parse.dateFormat = "yyyy-MM-dd"
        guard let d = parse.date(from: item.date) else { return item.date }
        let show = DateFormatter()
        show.locale = Locale(identifier: "en_GB")
        show.timeZone = TimeZone(identifier: "UTC")
        show.dateFormat = "EEE d MMM"
        return show.string(from: d)
    }
}
