import WidgetKit
import SwiftUI

private let accent = Color(hex: "#A49F68")

struct KeeperWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "KeeperWidget", provider: HSProvider()) { entry in
            KeeperWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(hex: "#203143") }
        }
        .configurationDisplayName("Eggs")
        .description("Eggs collected today and over the last 7 days.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct KeeperWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: HSEntry

    var body: some View {
        Group {
            if !entry.loggedIn {
                LogInView(icon: "bird.fill", title: "Eggs", accent: accent)
            } else if entry.data?.off?.contains("keeper") == true {
                EmptyMessage(icon: "bird.fill", title: "Eggs", accent: accent, text: "Turned off in Home → Account.")
            } else if let keeper = entry.data?.keeper {
                if family == .systemSmall { small(keeper) } else { medium(keeper) }
            } else if entry.data != nil {
                EmptyMessage(icon: "bird.fill", title: "Eggs", accent: accent, text: "No eggs logged yet.")
            } else {
                EmptyMessage(icon: "bird.fill", title: "Eggs", accent: accent, text: "Couldn't load your eggs yet.")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func totals(_ keeper: KeeperData) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WidgetHeader(icon: "bird.fill", title: "Eggs", accent: accent)
            Spacer(minLength: 0)
            Text("\(keeper.today)")
                .font(.system(size: 42, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
            Text("today").font(.caption).foregroundStyle(Color.dim)
            Text("\(keeper.week) in 7 days")
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func small(_ keeper: KeeperData) -> some View { totals(keeper) }

    private func medium(_ keeper: KeeperData) -> some View {
        let peak = max(keeper.days.max() ?? 0, 1)
        let letters: [String] = (0..<7).map { i in
            let day = Calendar.current.date(byAdding: .day, value: i - 6, to: entry.date) ?? entry.date
            return day.formatted(.dateTime.weekday(.narrow))
        }
        return HStack(spacing: 14) {
            totals(keeper)
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(Array(keeper.days.prefix(7).enumerated()), id: \.offset) { i, n in
                    VStack(spacing: 3) {
                        Text("\(n)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.dim)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(i == keeper.days.count - 1 ? accent : accent.opacity(0.55))
                            .frame(width: 14, height: max(3, CGFloat(n) / CGFloat(peak) * 64))
                        Text(i < letters.count ? letters[i] : "").font(.system(size: 9)).foregroundStyle(Color.dim)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}
