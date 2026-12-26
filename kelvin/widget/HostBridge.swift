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

    struct Limit: Codable, Equatable {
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
        var nameCounts: [String: Int] = [:]
        nameCounts.reserveCapacity(snapshot.accounts.count)
        for account in snapshot.accounts {
            nameCounts[account.name, default: 0] += 1
        }
        var primary: [Limit] = [], other: [Limit] = []
        var serial = [String: Int]()
        for account in snapshot.accounts {
            guard let provider = Self.providers.first(where: {
                account.name.caseInsensitiveCompare($0) == .orderedSame
            }) else { continue }
            serial[provider, default: 0] += 1
            let multiple = (nameCounts[account.name] ?? 0) > 1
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

private struct WidgetSemanticContent: Equatable {
    let tokens: String
    let cost: String
    let month: String?
    let limits: [WidgetReading.Limit]

    init(_ reading: WidgetReading) {
        tokens = reading.tokens
        cost = reading.cost
        month = reading.month
        limits = reading.limits
    }
}

// Serialize projection and I/O off the main thread. Rewrite the shared App Group
// snapshot only when semantic fields change, across a day rollover, or every 10 min
// (well inside WidgetKit's 30-min freshness window).
private let widgetWriter = DispatchQueue(label: "Kelvin.widget", qos: .utility)
private var lastWidgetContent: WidgetSemanticContent?
private var lastWidgetWriteAt: Date?

func publishWidget(_ snapshot: Snapshot) {
    guard let url = WidgetReading.file else { return }
    widgetWriter.async {
        do {
            guard let reading = WidgetReading(snapshot) else { return }
            let content = WidgetSemanticContent(reading)
            let now = Date()
            var hadPrevious = lastWidgetContent != nil
            if !hadPrevious, let existing = try? Data(contentsOf: url) {
                hadPrevious = true
                if let decoded = try? JSONDecoder().decode(WidgetReading.self, from: existing) {
                    lastWidgetContent = WidgetSemanticContent(decoded)
                    lastWidgetWriteAt = decoded.updated
                }
            }
            let contentChanged = lastWidgetContent != content
            let elapsed = lastWidgetWriteAt.map { now.timeIntervalSince($0) } ?? .infinity
            let sameDay = lastWidgetWriteAt.map { Calendar.current.isDate($0, inSameDayAs: now) } ?? false
            guard contentChanged || !sameDay || elapsed >= 540 else { return }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encoded = try encoder.encode(reading)
            try encoded.write(to: url, options: .atomic)
            lastWidgetContent = content
            lastWidgetWriteAt = now

            let key = "KelvinLastWidgetReload"
            let last = UserDefaults.standard.object(forKey: key) as? Date
            if !hadPrevious || (last ?? .distantPast).timeIntervalSinceNow <= -900 {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetReading.kind)
                UserDefaults.standard.set(now, forKey: key)
            }
        } catch {
            NSLog("Kelvin widget snapshot unavailable (%d)", (error as NSError).code)
        }
    }
}
#endif
