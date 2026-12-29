import WidgetKit
import SwiftUI

// MARK: - Data from Supabase (homestead_widget_data)

struct WidgetData: Codable {
    var todo: TodoData?
    var gift: GiftData?
    var fuel: FuelData?
    var keeper: KeeperData?
    /// Next 7 days, as on Home (homestead-week-widget.sql).
    var week: WeekData?
    /// Apps turned off in Home → Account.
    var off: [String]?
}
struct TodoData: Codable {
    var open: Int
    var overdue: Int
    var tasks: [TodoTask]
}
struct TodoTask: Codable {
    var title: String
    var shown: Int
    var daysLeft: Int?
    var category: String?
    var colour: String?
}
struct GiftData: Codable {
    var name: String
    var date: String
    var days: Int
    var people: Int
    var done: Int
    var budget: Double?
    var spent: Double
}
struct FuelData: Codable {
    var vehicle: String?
    var mpg: Double?
    var ppm: Double?
    var lastDate: String?
    var lastDays: Int?
    var lastCost: Double?
    var lastLitres: Double?
    var monthSpend: Double?
}
struct WeekData: Codable {
    var count: Int
    var items: [WeekItem]
}
struct WeekItem: Codable {
    var date: String
    var days: Int
    /// todo, gift (Occasions) or keeper (a withdrawal ending)
    var app: String
    var title: String
    var time: String?
    var shown: Int?
}
struct KeeperData: Codable {
    var today: Int
    var week: Int
    var days: [Int]
}

extension WidgetData {
    /// Shown in the widget gallery and while loading.
    static let sample = WidgetData(
        todo: TodoData(open: 6, overdue: 1, tasks: [
            TodoTask(title: "Pay road tax", shown: 5, daysLeft: -1, category: "Truck", colour: "#5AA9FF"),
            TodoTask(title: "Order feed", shown: 5, daysLeft: nil, category: "Smallholding", colour: "#3DDC97"),
            TodoTask(title: "Book MOT", shown: 3, daysLeft: 5, category: "Truck", colour: "#5AA9FF"),
            TodoTask(title: "Paint shed", shown: 1, daysLeft: 10, category: "House", colour: "#F2C94C")
        ]),
        gift: GiftData(name: "Christmas", date: "2026-12-25", days: 5, people: 6, done: 4, budget: 300, spent: 240),
        fuel: FuelData(vehicle: "Car", mpg: 52.4, ppm: 14.1, lastDate: nil, lastDays: 3, lastCost: 62.5, lastLitres: 41.2, monthSpend: 120),
        keeper: KeeperData(today: 7, week: 41, days: [5, 6, 4, 7, 6, 6, 7]),
        week: WeekData(count: 5, items: [
            WeekItem(date: "2026-12-28", days: 0, app: "todo", title: "Order feed", time: nil, shown: 5),
            WeekItem(date: "2026-12-29", days: 1, app: "todo", title: "Book MOT", time: "09:30", shown: 4),
            WeekItem(date: "2026-12-31", days: 3, app: "gift", title: "New Year party", time: nil, shown: nil),
            WeekItem(date: "2026-12-31", days: 3, app: "keeper", title: "Withdrawal ends: Wormer", time: nil, shown: nil),
            WeekItem(date: "2027-01-04", days: 7, app: "todo", title: "Cancel insurance", time: nil, shown: 2)
        ])
    )
}

// MARK: - Fetching

/// What the app shares with the widgets (see WidgetBridgePlugin in the app).
enum HomesteadStore {
    static let appGroup = "group.uk.co.williamsadmin.app"

    static func decode(_ body: Data) -> WidgetData? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(WidgetData.self, from: body)
    }

    static func entry() async -> HSEntry {
        guard let shared = UserDefaults(suiteName: appGroup),
              let key = shared.string(forKey: "widgetKey"),
              let base = shared.string(forKey: "supabaseUrl"),
              let anonKey = shared.string(forKey: "supabaseAnonKey"),
              let url = URL(string: base + "/rest/v1/rpc/homestead_widget_data") else {
            return HSEntry(date: Date(), data: nil, loggedIn: false)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["p_key": key])
        if let result = try? await URLSession.shared.data(for: request),
           (result.1 as? HTTPURLResponse)?.statusCode == 200,
           let data = decode(result.0) {
            shared.set(result.0, forKey: "lastData")
            return HSEntry(date: Date(), data: data, loggedIn: true)
        }
        // Offline or the server didn't answer: show the last good data.
        if let cached = shared.data(forKey: "lastData"), let data = decode(cached) {
            return HSEntry(date: Date(), data: data, loggedIn: true)
        }
        return HSEntry(date: Date(), data: nil, loggedIn: true)
    }
}

struct HSEntry: TimelineEntry {
    let date: Date
    let data: WidgetData?
    let loggedIn: Bool
}

/// Fetches fresh data roughly every 20 minutes (iOS decides exactly when),
/// and whenever the app asks the widgets to reload.
struct HSProvider: TimelineProvider {
    func placeholder(in context: Context) -> HSEntry {
        HSEntry(date: Date(), data: .sample, loggedIn: true)
    }
    func getSnapshot(in context: Context, completion: @escaping (HSEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        Task { completion(await HomesteadStore.entry()) }
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<HSEntry>) -> Void) {
        Task {
            let entry = await HomesteadStore.entry()
            let next = Date().addingTimeInterval(20 * 60)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }
}

// MARK: - Looks

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    static func priority(_ p: Int) -> Color {
        switch p {
        case 5: return Color(hex: "#FF5D5D")
        case 4: return Color(hex: "#FF9F43")
        case 3: return Color(hex: "#F2C94C")
        case 2: return Color(hex: "#3DD6C6")
        case 1: return Color(hex: "#5AA9FF")
        default: return Color(hex: "#6E7388")
        }
    }
    static let dim = Color.white.opacity(0.6)
    static let late = Color(hex: "#FF6B6B")
}

func money(_ v: Double) -> String {
    let a = abs(v)
    let s = a == a.rounded() ? "£\(Int(a))" : String(format: "£%.2f", a)
    return v < 0 ? "-" + s : s
}

struct WidgetHeader: View {
    let icon: String
    let title: String
    let accent: Color
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(title)
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(accent)
        .lineLimit(1)
    }
}

/// Shown until the app has been opened and logged in on this phone.
struct LogInView: View {
    let icon: String
    let title: String
    let accent: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WidgetHeader(icon: icon, title: title, accent: accent)
            Spacer(minLength: 0)
            Text("Open Homestead and log in to see this.")
                .font(.caption)
                .foregroundStyle(Color.dim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct EmptyMessage: View {
    let icon: String
    let title: String
    let accent: Color
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WidgetHeader(icon: icon, title: title, accent: accent)
            Spacer(minLength: 0)
            Text(text).font(.subheadline).foregroundStyle(Color.dim)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
