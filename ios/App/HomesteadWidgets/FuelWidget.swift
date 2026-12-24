import WidgetKit
import SwiftUI

private let accent = Color(hex: "#FF8A3D")

struct FuelWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FuelWidget", provider: HSProvider()) { entry in
            FuelWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(hex: "#0E1116") }
        }
        .configurationDisplayName("Fuel")
        .description("Average MPG and cost per mile for the car you filled up last.")
        .supportedFamilies([.systemSmall])
    }
}

struct FuelWidgetView: View {
    let entry: HSEntry

    var body: some View {
        Group {
            if !entry.loggedIn {
                LogInView(icon: "fuelpump.fill", title: "Fuel", accent: accent)
            } else if entry.data?.off?.contains("fuel") == true {
                EmptyMessage(icon: "fuelpump.fill", title: "Fuel", accent: accent, text: "Turned off in Home → Account.")
            } else if let fuel = entry.data?.fuel {
                content(fuel)
            } else if entry.data != nil {
                EmptyMessage(icon: "fuelpump.fill", title: "Fuel", accent: accent, text: "No fill-ups yet.")
            } else {
                EmptyMessage(icon: "fuelpump.fill", title: "Fuel", accent: accent, text: "Couldn't load your fill-ups yet.")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func content(_ fuel: FuelData) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WidgetHeader(icon: "fuelpump.fill", title: fuel.vehicle ?? "Fuel", accent: accent)
            Spacer(minLength: 0)
            if let mpg = fuel.mpg {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(format: "%.1f", mpg))
                        .font(.system(size: 36, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                    Text("mpg").font(.caption.weight(.semibold)).foregroundStyle(Color.dim)
                }
            } else {
                Text("No MPG yet").font(.headline).foregroundStyle(.white)
            }
            if let ppm = fuel.ppm {
                Text(String(format: "%.1fp a mile", ppm)).font(.caption.weight(.semibold)).foregroundStyle(accent)
            }
            if let days = fuel.lastDays {
                Text(days == 0 ? "Filled up today" : days == 1 ? "Filled up yesterday" : "Filled up \(days) days ago")
                    .font(.caption2)
                    .foregroundStyle(Color.dim)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
