import WidgetKit
import SwiftUI

private let accent = Color(hex: "#F472B6")

struct GiftWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "GiftWidget", provider: HSProvider()) { entry in
            GiftWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(hex: "#14101A") }
        }
        .configurationDisplayName("Occasions")
        .description("Days to your next occasion, who's still to do and the budget left.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct GiftWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: HSEntry

    var body: some View {
        Group {
            if !entry.loggedIn {
                LogInView(icon: "gift.fill", title: "Occasions", accent: accent)
            } else if entry.data?.off?.contains("gift") == true {
                EmptyMessage(icon: "gift.fill", title: "Occasions", accent: accent, text: "Turned off in Home → Account.")
            } else if let gift = entry.data?.gift {
                if family == .systemSmall { small(gift) } else { medium(gift) }
            } else if entry.data != nil {
                EmptyMessage(icon: "gift.fill", title: "Occasions", accent: accent, text: "No upcoming occasions.")
            } else {
                EmptyMessage(icon: "gift.fill", title: "Occasions", accent: accent, text: "Couldn't load your lists yet.")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func countdown(_ gift: GiftData) -> (String, String) {
        switch gift.days {
        case 0: return ("Today", "")
        case 1: return ("1", "day to go")
        default: return ("\(gift.days)", "days to go")
        }
    }

    private func peopleLeft(_ gift: GiftData) -> String {
        let left = gift.people - gift.done
        if gift.people == 0 { return "No one added yet" }
        return left == 0 ? "Everyone done" : "\(left) of \(gift.people) still to do"
    }

    private func small(_ gift: GiftData) -> some View {
        let (bigText, smallText) = countdown(gift)
        return VStack(alignment: .leading, spacing: 2) {
            WidgetHeader(icon: "gift.fill", title: gift.name, accent: accent)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(bigText)
                    .font(.system(size: 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text(smallText).font(.caption).foregroundStyle(Color.dim)
            }
            Text(peopleLeft(gift))
                .font(.caption.weight(.semibold))
                .foregroundStyle(gift.people > gift.done ? accent : Color(hex: "#3DDC97"))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func medium(_ gift: GiftData) -> some View {
        let (bigText, smallText) = countdown(gift)
        let left = gift.budget.map { $0 - gift.spent }
        return HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                WidgetHeader(icon: "gift.fill", title: gift.name, accent: accent)
                Spacer(minLength: 0)
                Text(bigText)
                    .font(.system(size: 44, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                Text(smallText.isEmpty ? " " : smallText).font(.caption).foregroundStyle(Color.dim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                stat(peopleLeft(gift), "People", gift.people > gift.done ? accent : Color(hex: "#3DDC97"))
                if let left {
                    stat(left < 0 ? "\(money(-left)) over" : "\(money(left)) left", "of \(money(gift.budget ?? 0)) budget", left < 0 ? Color.late : .white)
                } else {
                    stat(money(gift.spent), "Spent so far", .white)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func stat(_ value: String, _ label: String, _ colour: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.subheadline.weight(.bold)).foregroundStyle(colour).lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(Color.dim).lineLimit(1)
        }
    }
}
