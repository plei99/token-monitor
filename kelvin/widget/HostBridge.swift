import Foundation
import WidgetKit

// Keep the shared container free of device names, credentials, account IDs,
// activity samples and any messages from the daemon.
struct WidgetReading: Codable {
    static let kind = "KelvinUsage"
    let updated: Date
    let tokens: String
    let cost: String
    let month: String?
    let limits: [Limit]

    struct Limit: Codable {
        let label: String
        let remaining: String
        let left: Double
        let reset: Int64
    }

    static var file: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "KelvinAppGroup") as? String,
              !group.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("snapshot.json")
    }

    func isFresh(at date: Date, calendar: Calendar = .current) -> Bool {
        date.timeIntervalSince(updated) < 1800 && calendar.isDate(date, inSameDayAs: updated)
    }

    func currentMonth(at date: Date, calendar: Calendar = .current) -> String? {
        calendar.isDate(date, equalTo: updated, toGranularity: .month) ? month : nil
    }

    func active(at date: Date) -> [Limit] {
        limits.filter { $0.reset == 0 || Double($0.reset) > date.timeIntervalSince1970 }
    }
}

#if !KELVIN_EXTENSION
extension WidgetReading {
    init?(_ snapshot: Snapshot) {
        guard let day = snapshot.periods.first, day.tokens >= 0, snapshot.updated > 0 else { return nil }
        updated = Date(timeIntervalSince1970: Double(snapshot.updated))
        tokens = KelvinFormat.compact(day.tokens)
        cost = KelvinFormat.usd(day.cost)
        month = snapshot.periods.dropFirst().first.map { KelvinFormat.compact($0.tokens) }
        // Include each provider's first allowance before its other windows.
        // Never forward arbitrary account strings into the widget.
        var primary: [Limit] = [], other: [Limit] = []
        var serial = [String: Int]()
        for account in snapshot.accounts {
            guard let provider = Self.providers.first(where: {
                account.name.caseInsensitiveCompare($0) == .orderedSame
            }) else { continue }
            serial[provider, default: 0] += 1
            let multiple = snapshot.accounts.filter { $0.name == account.name }.count > 1
            let title = multiple ? "\(provider) \(serial[provider, default: 1])" : provider
            var first = true
            for window in account.windows {
                guard (0...100).contains(window.left), window.reset == 0 || window.reset > snapshot.updated,
                      let label = Self.windows.first(where: {
                          window.name.caseInsensitiveCompare($0) == .orderedSame
                      }) else { continue }
                let row = Limit(label: "\(title) · \(label)", remaining: KelvinFormat.remaining(window.left),
                                left: window.left, reset: window.reset)
                if first { primary.append(row) } else { other.append(row) }
                first = false
            }
        }
        limits = Array((primary + other).prefix(12))
    }

    private static let providers = ["Claude", "Codex", "OpenCode", "Kimi", "Antigravity",
        "Hermes", "Copilot", "GitHub Copilot", "Z.ai", "DeepSeek", "MiMo", "OpenRouter", "Gemini"]
    private static let windows = ["Session", "Weekly", "Fable", "Monthly", "Daily", "5h", "7d", "Day", "Week"]
}

// Serialize projection and I/O off the main thread. Updating the file on every
// change still lets WidgetKit collect fresh data at its own refresh cadence.
private let widgetWriter = DispatchQueue(label: "Kelvin.widget", qos: .utility)

func publishWidget(_ data: Data) {
    guard let url = WidgetReading.file else { return }
    widgetWriter.async {
        do {
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard let reading = WidgetReading(snapshot) else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encoded = try encoder.encode(reading)
            let previous = try? Data(contentsOf: url)
            guard encoded != previous else { return }
            try encoded.write(to: url, options: .atomic)
            let key = "KelvinLastWidgetReload"
            let last = UserDefaults.standard.object(forKey: key) as? Date
            if previous == nil || (last ?? .distantPast).timeIntervalSinceNow <= -900 {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetReading.kind)
                UserDefaults.standard.set(Date(), forKey: key)
            }
        } catch {
            NSLog("Kelvin widget snapshot unavailable (%d)", (error as NSError).code)
        }
    }
}
#endif
