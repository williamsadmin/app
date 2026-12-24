import WidgetKit
import SwiftUI

private let accent = Color(hex: "#A78BFA")

struct TodoWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TodoWidget", provider: HSProvider()) { entry in
            TodoWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(hex: "#0F1016") }
        }
        .configurationDisplayName("To Do")
        .description("Your most important tasks, and how many are overdue.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct TodoWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: HSEntry

    var body: some View {
        Group {
            if !entry.loggedIn {
                LogInView(icon: "checklist", title: "To Do", accent: accent)
            } else if entry.data?.off?.contains("todo") == true {
                EmptyMessage(icon: "checklist", title: "To Do", accent: accent, text: "Turned off in Home → Account.")
            } else if let todo = entry.data?.todo {
                if family == .systemSmall { small(todo) } else { list(todo, max: family == .systemLarge ? 8 : 3) }
            } else {
                EmptyMessage(icon: "checklist", title: "To Do", accent: accent, text: "Couldn't load your tasks yet.")
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func small(_ todo: TodoData) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WidgetHeader(icon: "checklist", title: "To Do", accent: accent)
            Spacer(minLength: 0)
            Text("\(todo.open)")
                .font(.system(size: 42, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
            Text(todo.open == 1 ? "task to do" : "tasks to do")
                .font(.caption)
                .foregroundStyle(Color.dim)
            if todo.overdue > 0 {
                Text("\(todo.overdue) overdue")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.late)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func list(_ todo: TodoData, max: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                WidgetHeader(icon: "checklist", title: "To Do", accent: accent)
                Spacer()
                Text(summary(todo))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(todo.overdue > 0 ? Color.late : Color.dim)
            }
            if todo.tasks.isEmpty {
                Spacer(minLength: 0)
                Text("Nothing to do.").font(.subheadline).foregroundStyle(Color.dim)
            } else {
                ForEach(Array(todo.tasks.prefix(max).enumerated()), id: \.offset) { _, task in
                    row(task)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ task: TodoTask) -> some View {
        HStack(spacing: 8) {
            Text("\(task.shown)")
                .font(.caption.weight(.heavy))
                .foregroundStyle(Color(hex: "#101218"))
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.priority(task.shown)))
            VStack(alignment: .leading, spacing: 0) {
                Text(task.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let sub = subtitle(task) {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle((task.daysLeft ?? 0) < 0 ? Color.late : Color.dim)
                        .lineLimit(1)
                }
            }
        }
    }

    private func summary(_ todo: TodoData) -> String {
        todo.overdue > 0 ? "\(todo.open) to do · \(todo.overdue) overdue" : "\(todo.open) to do"
    }

    private func subtitle(_ task: TodoTask) -> String? {
        var bits: [String] = []
        if let cat = task.category { bits.append(cat) }
        if let d = task.daysLeft {
            switch d {
            case ..<0: bits.append("Overdue by \(-d) day\(d == -1 ? "" : "s")")
            case 0: bits.append("Due today")
            case 1: bits.append("Due tomorrow")
            default: bits.append("Due in \(d) days")
            }
        }
        return bits.isEmpty ? nil : bits.joined(separator: " · ")
    }
}
