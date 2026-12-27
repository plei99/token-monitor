import AppKit
import Foundation
import ServiceManagement

enum MenuBarMode: String, CaseIterable, Identifiable {
    case barsAllSessions
    case barsSession
    case barsWeekly
    case bars
    case limitsAllSessions
    case tokens
    case cost
    case both
    case tokensMonth
    case costMonth
    case bothMonth
    case tokensAll
    case costAll
    case bothAll
    case icon

    var id: String { rawValue }

    enum Group: String, CaseIterable {
        case limits = "Limits"
        case today = "Today"
        case month = "This Month"
        case allTime = "All Time"
        case minimal = "Minimal"
    }

    var group: Group {
        switch self {
        case .barsAllSessions, .barsSession, .barsWeekly, .bars, .limitsAllSessions:
            return .limits
        case .tokens, .cost, .both:
            return .today
        case .tokensMonth, .costMonth, .bothMonth:
            return .month
        case .tokensAll, .costAll, .bothAll:
            return .allTime
        case .icon:
            return .minimal
        }
    }

    var title: String {
        switch self {
        case .barsAllSessions: return "Limit bars: first two tools"
        case .barsSession: return "Limit bars: lowest session"
        case .barsWeekly: return "Limit bars: lowest weekly"
        case .bars: return "Limit bars: lowest remaining"
        case .limitsAllSessions: return "Limits: first two tools (%)"
        case .tokens: return "Tokens today"
        case .cost: return "Cost today"
        case .both: return "Tokens + Cost today"
        case .tokensMonth: return "Tokens this month"
        case .costMonth: return "Cost this month"
        case .bothMonth: return "Tokens + Cost this month"
        case .tokensAll: return "Tokens all time"
        case .costAll: return "Cost all time"
        case .bothAll: return "Tokens + Cost all time"
        case .icon: return "Icon only"
        }
    }

    var shortTitle: String {
        switch self {
        case .barsAllSessions: return "Bars (2 tools)"
        case .barsSession: return "Bars (session)"
        case .barsWeekly: return "Bars (weekly)"
        case .bars: return "Bars (lowest)"
        case .limitsAllSessions: return "Limits (%)"
        case .tokens: return "Tokens today"
        case .cost: return "Cost today"
        case .both: return "Tokens + Cost"
        case .tokensMonth: return "Tokens month"
        case .costMonth: return "Cost month"
        case .bothMonth: return "Month both"
        case .tokensAll: return "Tokens total"
        case .costAll: return "Cost total"
        case .bothAll: return "Total both"
        case .icon: return "Icon only"
        }
    }

    var isBarsMode: Bool {
        switch self {
        case .barsAllSessions, .barsSession, .barsWeekly, .bars: return true
        default: return false
        }
    }

    static func parse(_ raw: String?) -> MenuBarMode? {
        guard let raw else { return nil }
        return MenuBarMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct MenuBarContent: Equatable {
    struct BarPair: Equatable {
        let top: Int
        let bottom: Int?
    }

    let title: String
    let bars: BarPair?
    let tooltip: String
    let accessibilityLabel: String
}

enum MenuBarRenderer {
    private struct AccountPick {
        let name: String
        let primary: Quota
        let secondary: Quota?
    }

    private static func isSession(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "session" || lower == "5h" || lower.contains("5-hour") || lower.contains("five-hour")
    }

    private static func isDaily(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "daily" || lower == "24h" || lower.contains("daily")
    }

    private static func isWeekly(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "weekly" || lower == "7d" || lower == "fable" || lower.contains("weekly")
    }

    private static func preferredWindow(in windows: [Quota], matching predicate: (String) -> Bool, canonical: Set<String>) -> Quota? {
        let matched = windows.filter { predicate($0.name) }
        guard matched.count > 1 else { return matched.first }
        if let exact = matched.first(where: { canonical.contains($0.name.lowercased()) }) {
            return exact
        }
        return matched.min { $0.left < $1.left }
    }

    private static func activeWindows(for account: Account, now: Int64) -> [Quota] {
        account.windows.filter { $0.reset == 0 || $0.reset > now }
    }

    private static func accountPick(_ account: Account, now: Int64) -> AccountPick? {
        let windows = activeWindows(for: account, now: now)
        guard !windows.isEmpty else { return nil }
        let session = preferredWindow(in: windows, matching: isSession, canonical: ["session", "5h", "5-hour"])
        let daily = preferredWindow(in: windows, matching: isDaily, canonical: ["daily", "24h"])
        let weekly = preferredWindow(in: windows, matching: isWeekly, canonical: ["weekly", "7d"])
        guard let primary = session ?? daily ?? weekly ?? windows.first else { return nil }
        let secondary: Quota?
        if session != nil {
            secondary = daily ?? weekly ?? windows.first(where: { $0.id != primary.id })
        } else if daily != nil {
            secondary = weekly ?? windows.first(where: { $0.id != primary.id })
        } else {
            secondary = nil
        }
        return AccountPick(name: account.name, primary: primary, secondary: secondary)
    }

    private static func clampedPercent(_ left: Double) -> Int {
        guard left.isFinite else { return 0 }
        return Int(min(100, max(0, left)).rounded())
    }

    private static func firstTwoPicks(_ snapshot: Snapshot, now: Int64) -> [AccountPick] {
        var seenProviders = Set<String>()
        var picks = [AccountPick]()
        for account in snapshot.accounts {
            let key = account.name.lowercased()
            guard seenProviders.insert(key).inserted,
                  let pick = accountPick(account, now: now) else { continue }
            picks.append(pick)
            if picks.count == 2 { break }
        }
        return picks
    }

    private static func worstPick(_ snapshot: Snapshot, now: Int64, kind: String?) -> AccountPick? {
        var best: (pick: AccountPick, score: Double)?
        for account in snapshot.accounts {
            let windows = activeWindows(for: account, now: now)
            guard !windows.isEmpty, let base = accountPick(account, now: now) else { continue }
            let target: Quota?
            switch kind {
            case "session":
                target = preferredWindow(in: windows, matching: isSession, canonical: ["session", "5h", "5-hour"])
            case "weekly":
                target = preferredWindow(in: windows, matching: isWeekly, canonical: ["weekly", "7d"])
            default:
                let pair = [base.primary, base.secondary].compactMap { $0 }
                target = pair.min { $0.left < $1.left }
            }
            guard let target else { continue }
            let candidate = AccountPick(
                name: account.name,
                primary: target,
                secondary: target.id == base.primary.id ? base.secondary : base.primary
            )
            if best == nil || target.left < best!.score {
                best = (candidate, target.left)
            }
        }
        return best?.pick
    }

    static func content(for snapshot: Snapshot, mode: MenuBarMode, now: Int64) -> MenuBarContent {
        let today = snapshot.periods.indices.contains(0) ? snapshot.periods[0] : nil
        let month = snapshot.periods.indices.contains(1) ? snapshot.periods[1] : nil
        let allTime = snapshot.periods.indices.contains(2) ? snapshot.periods[2] : nil

        func usageText(_ period: Period?, includeTokens: Bool, includeCost: Bool, prefixSigma: Bool) -> MenuBarContent {
            guard let period else {
                return MenuBarContent(
                    title: "Σ",
                    bars: nil,
                    tooltip: "Token Monitor · Right-click for options",
                    accessibilityLabel: "Token Monitor"
                )
            }
            let text: String
            if includeTokens && includeCost {
                text = "\(KelvinFormat.compact(period.tokens)) · \(KelvinFormat.usd(period.cost))"
            } else if includeCost {
                text = KelvinFormat.usd(period.cost)
            } else {
                text = prefixSigma ? KelvinFormat.status(period.tokens) : KelvinFormat.compact(period.tokens)
            }
            return MenuBarContent(
                title: text,
                bars: nil,
                tooltip: "Token Monitor · \(KelvinFormat.compact(period.tokens)) tokens (\(KelvinFormat.usd(period.cost))) · Right-click for options",
                accessibilityLabel: "Token Monitor, \(text)"
            )
        }

        switch mode {
        case .icon:
            let detail = today.map { " · \(KelvinFormat.compact($0.tokens)) today" } ?? ""
            return MenuBarContent(
                title: "Σ",
                bars: nil,
                tooltip: "Token Monitor\(detail) · Right-click for options",
                accessibilityLabel: "Token Monitor"
            )
        case .tokens:
            return usageText(today, includeTokens: true, includeCost: false, prefixSigma: true)
        case .cost:
            return usageText(today, includeTokens: false, includeCost: true, prefixSigma: false)
        case .both:
            return usageText(today, includeTokens: true, includeCost: true, prefixSigma: false)
        case .tokensMonth:
            return usageText(month, includeTokens: true, includeCost: false, prefixSigma: true)
        case .costMonth:
            return usageText(month, includeTokens: false, includeCost: true, prefixSigma: false)
        case .bothMonth:
            return usageText(month, includeTokens: true, includeCost: true, prefixSigma: false)
        case .tokensAll:
            return usageText(allTime, includeTokens: true, includeCost: false, prefixSigma: true)
        case .costAll:
            return usageText(allTime, includeTokens: false, includeCost: true, prefixSigma: false)
        case .bothAll:
            return usageText(allTime, includeTokens: true, includeCost: true, prefixSigma: false)
        case .limitsAllSessions:
            let picks = firstTwoPicks(snapshot, now: now)
            guard !picks.isEmpty else {
                return usageText(today, includeTokens: true, includeCost: false, prefixSigma: true)
            }
            if picks.count == 1 {
                let first = clampedPercent(picks[0].primary.left)
                if let sec = picks[0].secondary {
                    let second = clampedPercent(sec.left)
                    let text = "\(first)% · \(second)%"
                    return MenuBarContent(
                        title: text,
                        bars: nil,
                        tooltip: "Token Monitor · \(picks[0].name) \(picks[0].primary.name) \(first)% · \(sec.name) \(second)% · Right-click for options",
                        accessibilityLabel: "Token Monitor, \(picks[0].name) \(first) percent, \(second) percent"
                    )
                }
                let text = "\(first)%"
                return MenuBarContent(
                    title: text,
                    bars: nil,
                    tooltip: "Token Monitor · \(picks[0].name) \(picks[0].primary.name) \(first)% · Right-click for options",
                    accessibilityLabel: "Token Monitor, \(picks[0].name) \(first) percent"
                )
            }
            let first = clampedPercent(picks[0].primary.left)
            let second = clampedPercent(picks[1].primary.left)
            let text = "\(first)% · \(second)%"
            return MenuBarContent(
                title: text,
                bars: nil,
                tooltip: "Token Monitor · \(picks[0].name) \(first)% · \(picks[1].name) \(second)% · Right-click for options",
                accessibilityLabel: "Token Monitor, \(picks[0].name) \(first) percent, \(picks[1].name) \(second) percent"
            )
        case .barsAllSessions:
            let picks = firstTwoPicks(snapshot, now: now)
            guard !picks.isEmpty else {
                return usageText(today, includeTokens: true, includeCost: false, prefixSigma: true)
            }
            if picks.count == 1 {
                let top = clampedPercent(picks[0].primary.left)
                let bottom = picks[0].secondary.map { clampedPercent($0.left) }
                let detail = bottom.map { "\(picks[0].name) \(top)% · \($0)%" } ?? "\(picks[0].name) \(top)%"
                return MenuBarContent(
                    title: "",
                    bars: MenuBarContent.BarPair(top: top, bottom: bottom),
                    tooltip: "Token Monitor · \(detail) · Right-click for options",
                    accessibilityLabel: "Token Monitor, \(detail)"
                )
            }
            let top = clampedPercent(picks[0].primary.left)
            let bottom = clampedPercent(picks[1].primary.left)
            return MenuBarContent(
                title: "",
                bars: MenuBarContent.BarPair(top: top, bottom: bottom),
                tooltip: "Token Monitor · \(picks[0].name) \(top)% · \(picks[1].name) \(bottom)% · Right-click for options",
                accessibilityLabel: "Token Monitor, \(picks[0].name) \(top) percent, \(picks[1].name) \(bottom) percent"
            )
        case .barsSession, .barsWeekly, .bars:
            let kind: String? = mode == .barsSession ? "session" : mode == .barsWeekly ? "weekly" : nil
            guard let pick = worstPick(snapshot, now: now, kind: kind) ?? worstPick(snapshot, now: now, kind: nil) else {
                return usageText(today, includeTokens: true, includeCost: false, prefixSigma: true)
            }
            let top = clampedPercent(pick.primary.left)
            let bottom = pick.secondary.map { clampedPercent($0.left) }
            let detail = bottom.map { "\(pick.name) \(pick.primary.name) \(top)% · \($0)%" }
                ?? "\(pick.name) \(pick.primary.name) \(top)%"
            return MenuBarContent(
                title: "",
                bars: MenuBarContent.BarPair(top: top, bottom: bottom),
                tooltip: "Token Monitor · \(detail) · Right-click for options",
                accessibilityLabel: "Token Monitor, \(detail)"
            )
        }
    }

    static func barsImage(_ pair: MenuBarContent.BarPair) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let barX: CGFloat = 3
            let barWidth: CGFloat = 18
            let barHeight: CGFloat = 4.5
            let gap: CGFloat = 3
            let radius: CGFloat = 2
            let totalHeight = barHeight * 2 + gap
            let bottomY = (size.height - totalHeight) / 2
            let topY = bottomY + barHeight + gap

            func drawBar(y: CGFloat, percent: Int?) {
                let trackRect = NSRect(x: barX, y: y, width: barWidth, height: barHeight)
                let track = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)
                NSColor.black.withAlphaComponent(0.30).setFill()
                track.fill()

                guard let percent, percent > 0 else { return }
                let fillWidth = max(1.5, barWidth * CGFloat(min(100, percent)) / 100.0)
                NSGraphicsContext.saveGraphicsState()
                track.addClip()
                NSColor.black.setFill()
                NSRect(x: barX, y: y, width: fillWidth, height: barHeight).fill()
                NSGraphicsContext.restoreGraphicsState()
            }

            drawBar(y: topY, percent: pair.top)
            drawBar(y: bottomY, percent: pair.bottom)
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct SyncSummary: Equatable {
    var hubMode: String = "Local"
    var hubUrl: String = ""
    var deviceId: String = ""
    var clients: String = ""
    var limitProviders: String = ""
    var limitsRefreshMinutes: Int = 5
    var settingsPath: String = Storage.original.appendingPathComponent("settings.json").path

    static func load() -> SyncSummary {
        let raw = Storage.read("settings.json") ?? [:]
        let modeRaw = (raw["hubMode"] as? String ?? "").lowercased()
        let hubMode = modeRaw == "client" ? "Hub client" : modeRaw == "host" ? "Hub host" : "Local"
        let hubUrl = raw["hubUrl"] as? String ?? ""
        let deviceId = raw["deviceId"] as? String ?? ProcessInfo.processInfo.hostName
        let clients = raw["clients"] as? String ?? UsageScan.supported.joined(separator: ", ")
        let providers: String
        if let csv = raw["limitProviders"] as? String {
            providers = csv
        } else if let list = raw["limitProviders"] as? [String] {
            providers = list.joined(separator: ", ")
        } else {
            providers = "claude, codex"
        }
        let refreshMs = (raw["limitsRefreshMs"] as? NSNumber)?.intValue ?? 300_000
        return SyncSummary(
            hubMode: hubMode,
            hubUrl: hubUrl,
            deviceId: deviceId,
            clients: clients.replacingOccurrences(of: ",", with: ", ").replacingOccurrences(of: ",  ", with: ", "),
            limitProviders: providers.replacingOccurrences(of: ",", with: ", ").replacingOccurrences(of: ",  ", with: ", "),
            limitsRefreshMinutes: max(1, refreshMs / 60_000),
            settingsPath: Storage.original.appendingPathComponent("settings.json").path
        )
    }
}

@MainActor
final class PreferencesStore: ObservableObject {
    private static let defaultsKey = "trayContent"
    private static let settingsQueue = DispatchQueue(label: "TokenMonitor.settingsWriter", qos: .utility)

    @Published var menuBarMode: MenuBarMode
    @Published var desktopWidgetVisible: Bool
    @Published var loginStatus: SMAppService.Status
    @Published var syncSummary = SyncSummary()
    @Published var showingSettings = false

    var onMenuBarModeChanged: ((MenuBarMode) -> Void)?
    var onDesktopWidgetToggled: ((Bool) -> Void)?
    var onLoginToggled: (() -> Void)?

    init() {
        let initialMode: MenuBarMode
        if let saved = MenuBarMode.parse(UserDefaults.standard.string(forKey: Self.defaultsKey)) {
            initialMode = saved
        } else if let fromFile = MenuBarMode.parse(Storage.read("settings.json")?["trayContent"] as? String) {
            initialMode = fromFile
            UserDefaults.standard.set(fromFile.rawValue, forKey: Self.defaultsKey)
        } else {
            initialMode = .tokens
        }
        menuBarMode = initialMode
        UserDefaults.standard.register(defaults: ["desktopWidgetVisible": true])
        desktopWidgetVisible = UserDefaults.standard.bool(forKey: "desktopWidgetVisible")
        loginStatus = SMAppService.mainApp.status
    }

    func setMenuBarMode(_ mode: MenuBarMode) {
        guard menuBarMode != mode else { return }
        menuBarMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
        onMenuBarModeChanged?(mode)
        let raw = mode.rawValue
        Self.settingsQueue.async {
            let url = Storage.original.appendingPathComponent("settings.json")
            guard let data = try? Data(contentsOf: url),
                  var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            guard (json["trayContent"] as? String) != raw else { return }
            json["trayContent"] = raw
            guard let updated = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? updated.write(to: url, options: .atomic)
        }
    }

    func refreshRuntimeInfo() {
        loginStatus = SMAppService.mainApp.status
        syncSummary = SyncSummary.load()
    }

    func openSettingsFile() {
        let url = Storage.original.appendingPathComponent("settings.json")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(Storage.original)
        }
    }
}
