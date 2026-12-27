import AppKit
import SwiftUI

enum MainView: String, CaseIterable, Identifiable {
    case home
    case limits
    case provider
    case tools
    case models
    case devices
    case trends

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .limits: return "Limits"
        case .provider: return "Provider"
        case .tools: return "Tools"
        case .models: return "Models"
        case .devices: return "Devices"
        case .trends: return "Trends"
        }
    }

    var shortcutDigit: String {
        switch self {
        case .home: return "1"
        case .limits: return "2"
        case .provider: return "3"
        case .tools: return "4"
        case .models: return "5"
        case .devices: return "6"
        case .trends: return "7"
        }
    }

    static func fromShortcut(_ digit: String) -> MainView? {
        switch digit {
        case "1": return .home
        case "2": return .limits
        case "3": return .provider
        case "4": return .tools
        case "5": return .models
        case "6": return .devices
        case "7": return .trends
        default: return nil
        }
    }
}

@MainActor
final class NavigationState: ObservableObject {
    private static let defaultsKey = "mainView"
    private static let providerDefaultsKey = "selectedProvider"
    private static let periodDefaultsKey = "selectedPeriodIndex"

    @Published var view: MainView
    @Published var selectedProvider: String
    @Published var periodIndex: Int

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let parsed = MainView(rawValue: saved) {
            self.view = parsed
        } else {
            self.view = .limits
        }
        self.selectedProvider = UserDefaults.standard.string(forKey: Self.providerDefaultsKey) ?? ""
        let savedPeriod = UserDefaults.standard.object(forKey: Self.periodDefaultsKey) as? Int ?? 0
        self.periodIndex = min(3, max(0, savedPeriod))
    }

    func select(_ next: MainView) {
        guard view != next else { return }
        view = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.defaultsKey)
    }

    func selectPeriod(_ index: Int) {
        let clamped = min(3, max(0, index))
        guard periodIndex != clamped else { return }
        periodIndex = clamped
        UserDefaults.standard.set(clamped, forKey: Self.periodDefaultsKey)
    }

    func stepPeriod(_ delta: Int) {
        selectPeriod((periodIndex + delta + 4) % 4)
    }

    func selectProvider(_ keyOrName: String) {
        let normalized = keyOrName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        if selectedProvider != normalized {
            selectedProvider = normalized
            UserDefaults.standard.set(normalized, forKey: Self.providerDefaultsKey)
        }
    }

    func openProvider(_ keyOrName: String) {
        selectProvider(keyOrName)
        select(.provider)
    }
}

enum HoverAnchorSource: Equatable {
    case popover
    case popout
}

@MainActor
final class HoverPopoutState: ObservableObject {
    @Published var snapshot = Snapshot()
    @Published var now: Int64 = Int64(Date().timeIntervalSince1970)
    @Published var accountID: String? = nil
    @Published var selectedWindowID: String? = nil
    @Published var anchorSource: HoverAnchorSource = .popover
    var isHoveringRow = false
    var isHoveringSide = false

    private var hoveredCardID: String? = nil
    private var hideWorkItem: DispatchWorkItem?

    var onShowRequested: ((HoverAnchorSource) -> Void)?
    var onHideRequested: (() -> Void)?

    func enterAccount(_ account: Account, snapshot: Snapshot, now: Int64, source: HoverAnchorSource) {
        guard !account.windows.isEmpty else { return }
        cancelPendingHide()
        self.snapshot = snapshot
        self.now = now
        self.anchorSource = source
        self.hoveredCardID = account.id
        self.isHoveringRow = true
        if self.accountID != account.id {
            self.accountID = account.id
            self.selectedWindowID = Self.preferredWindowID(for: account, now: now)
        } else if let current = self.selectedWindowID,
                  !account.windows.contains(where: { $0.id == current }) {
            self.selectedWindowID = Self.preferredWindowID(for: account, now: now)
        } else if self.selectedWindowID == nil {
            self.selectedWindowID = Self.preferredWindowID(for: account, now: now)
        }
        onShowRequested?(source)
    }

    func selectWindow(account: Account, windowID: String, snapshot: Snapshot, now: Int64, source: HoverAnchorSource) {
        guard !account.windows.isEmpty else { return }
        cancelPendingHide()
        self.snapshot = snapshot
        self.now = now
        self.anchorSource = source
        self.hoveredCardID = account.id
        self.isHoveringRow = true
        self.accountID = account.id
        self.selectedWindowID = windowID
        onShowRequested?(source)
    }

    func leaveAccount(_ id: String) {
        guard hoveredCardID == id else { return }
        hoveredCardID = nil
        isHoveringRow = false
        scheduleHideCheck()
    }

    func enterSide() {
        cancelPendingHide()
        isHoveringSide = true
    }

    func leaveSide() {
        isHoveringSide = false
        scheduleHideCheck()
    }

    func update(snapshot: Snapshot, now: Int64) {
        self.snapshot = snapshot
        self.now = now
        if let id = accountID {
            if let account = snapshot.accounts.first(where: { $0.id == id }), !account.windows.isEmpty {
                if let current = selectedWindowID,
                   !account.windows.contains(where: { $0.id == current }) {
                    selectedWindowID = Self.preferredWindowID(for: account, now: now)
                }
            } else {
                hideImmediately()
            }
        }
    }

    func hideImmediately() {
        cancelPendingHide()
        hoveredCardID = nil
        isHoveringRow = false
        isHoveringSide = false
        if accountID != nil || selectedWindowID != nil {
            accountID = nil
            selectedWindowID = nil
        }
        onHideRequested?()
    }

    func clearWithoutCallback() {
        cancelPendingHide()
        hoveredCardID = nil
        isHoveringRow = false
        isHoveringSide = false
        if accountID != nil || selectedWindowID != nil {
            accountID = nil
            selectedWindowID = nil
        }
    }

    private func cancelPendingHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func scheduleHideCheck() {
        cancelPendingHide()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            guard !self.isHoveringRow && !self.isHoveringSide else { return }
            self.hideImmediately()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220), execute: work)
    }

    private static func preferredWindowID(for account: Account, now: Int64) -> String? {
        let active = account.windows.filter { !$0.expired(at: now) }
        let pool = active.isEmpty ? account.windows : active
        if let weekly = pool.first(where: {
            let lower = $0.name.lowercased()
            return lower == "weekly" || lower == "7d" || lower.contains("weekly")
        }) {
            return weekly.id
        }
        return pool.first?.id
    }
}

private struct Palette: Equatable {
    let scheme: ColorScheme
    var dark: Bool { scheme == .dark }
    var radius: CGFloat { 14 }
    var cardRadius: CGFloat { 10 }
    var controlRadius: CGFloat { 7 }
    var text: Color { dark ? Color(rgb: 0xe7ecf4) : Color(rgb: 0x0e1826) }
    var muted: Color { dark ? Color(rgb: 0xa4b6ce) : Color(rgb: 0x50627b) }
    var blue: Color { dark ? Color(rgb: 0x86b0ff) : Color(rgb: 0x0655e6) }
    var amber: Color { dark ? Color(rgb: 0xfbc959) : Color(rgb: 0x974400) }
    var teal: Color { dark ? Color(rgb: 0x72dfba) : Color(rgb: 0x007358) }
    var background: LinearGradient {
        let colors = dark
            ? [Color(rgb: 0x131f2e).opacity(0.84), Color(rgb: 0x0b121b).opacity(0.88)]
            : [Color(rgb: 0xf9fbfe).opacity(0.80), Color(rgb: 0xf2f6fc).opacity(0.84)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var cardFill: Color {
        dark ? Color.white.opacity(0.055) : Color.white.opacity(0.76)
    }
    var cardStroke: Color {
        dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
    }
    var hairline: Color {
        dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }
    var hoverFill: Color {
        dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)
    }
    var windowBorder: Color {
        dark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)
    }
    var innerHighlight: Color {
        dark ? Color.white.opacity(0.08) : Color.white.opacity(0.75)
    }

    func category(_ name: String) -> Color {
        let lower = name.lowercased()
        switch lower {
        case "codex", "openai":
            return dark ? Color(rgb: 0x64d9ec) : Color(rgb: 0x007e9e)
        case "opencode", "kimi", "deepseek harness":
            return dark ? Color(rgb: 0xc4a4ff) : Color(rgb: 0x713bc3)
        case "antigravity", "gemini", "hermes", "hermes agent":
            return teal
        default:
            if lower.hasPrefix("gpt") || lower.hasPrefix("o1") || lower.hasPrefix("o3") ||
               lower.hasPrefix("o4") || lower.hasPrefix("chatgpt") || lower.contains("codex") ||
               lower.contains("openai") {
                return dark ? Color(rgb: 0x64d9ec) : Color(rgb: 0x007e9e)
            }
            if lower.hasPrefix("gemini") || lower.contains("antigravity") || lower.contains("hermes") {
                return teal
            }
            if lower.hasPrefix("deepseek") || lower.hasPrefix("kimi") || lower.hasPrefix("moonshot") ||
               lower.hasPrefix("qwen") || lower.hasPrefix("glm") || lower.contains("opencode") {
                return dark ? Color(rgb: 0xc4a4ff) : Color(rgb: 0x713bc3)
            }
            return blue
        }
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255, opacity: 1)
    }
}

@MainActor
enum KelvinFonts {
    private struct Key: Hashable {
        let name: String
        let size: CGFloat
        let axis: Int
        let monospaced: Bool
    }

    private static var cache: [Key: Font] = [:]

    // The bundled variable faces expose their source instance names to Core Text.
    // Set the weight axis directly, preserving the same metrics on a clean Mac.
    static func ui(_ size: CGFloat = 13, _ weight: Font.Weight = .medium) -> Font {
        let axis = weight == .bold ? 700 : weight == .semibold ? 600 : 500
        let key = Key(name: "Figtree-Light", size: size, axis: axis, monospaced: true)
        if let cached = cache[key] { return cached }
        let font = face("Figtree-Light", size: size, axis: axis, fallback: weight).monospacedDigit()
        cache[key] = font
        return font
    }

    static func heading(_ size: CGFloat) -> Font {
        let key = Key(name: "BricolageGrotesque-96ptExtraBold", size: size, axis: 680, monospaced: false)
        if let cached = cache[key] { return cached }
        let font = face("BricolageGrotesque-96ptExtraBold", size: size, axis: 680, fallback: .bold)
        cache[key] = font
        return font
    }

    static func warmUp() {
        _ = ui(10)
        _ = ui(10, .semibold)
        _ = ui(11)
        _ = ui(11, .semibold)
        _ = ui(12)
        _ = ui(12, .semibold)
        _ = ui(12, .bold)
        _ = ui(13)
        _ = ui(13, .semibold)
        _ = ui(13, .bold)
        _ = ui(14, .semibold)
        _ = ui(28, .semibold)
        _ = ui(36, .semibold)
        _ = heading(16)
        _ = heading(18)
        _ = heading(19)
        _ = heading(20)
        _ = heading(22)
        _ = heading(24)
    }

    private static func face(_ name: String, size: CGFloat, axis: Int, fallback: Font.Weight) -> Font {
        guard let font = NSFont(name: name, size: size) else { return .system(size: size, weight: fallback) }
        let variation = [0x77676874: axis] as CFDictionary // wght
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontVariationAttribute: variation] as CFDictionary)
        return Font(CTFontCreateCopyWithAttributes(font, size, nil, descriptor))
    }
}

@MainActor
private extension Font {
    static func ui(_ size: CGFloat = 13, _ weight: Weight = .medium) -> Font {
        KelvinFonts.ui(size, weight)
    }

    static func heading(_ size: CGFloat) -> Font {
        KelvinFonts.heading(size)
    }
}

private enum CachedDateFormatters {
    static let chartStamp: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "M/d, hh:mm a"
        return df
    }()

    static let shortTime: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "h:mm a"
        return df
    }()

    static let shortMonthDay: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "M/d"
        return df
    }()

    static let mediumMonthDay: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale.current
        df.dateFormat = "MMM d"
        return df
    }()

    static let monthAbbr: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale.current
        df.dateFormat = "MMM"
        return df
    }()

    static let monthYear: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale.current
        df.dateFormat = "MMM yyyy"
        return df
    }()

    static func dayKey(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    static func monthKey(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
    }
}

private struct PaceTick: Shape {
    let fraction: Double

    func path(in rect: CGRect) -> Path {
        let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let x = min(max(1.5, rect.width * clamped), max(1.5, rect.width - 1.5))
        return Path(roundedRect: CGRect(x: x - 1, y: -2, width: 2, height: rect.height + 4), cornerRadius: 1)
    }
}

private struct Meter: View {
    @Environment(\.colorScheme) private var scheme
    let fraction: Double
    let color: Color
    var pace: Double? = nil

    var body: some View {
        let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let paceColor = scheme == .dark ? Color(rgb: 0xfbc959) : Color(rgb: 0x974400)
        let backing = scheme == .dark ? Color(rgb: 0x0b121b) : Color(rgb: 0xf9fbfe)
        ZStack {
            Capsule()
                .fill(color.opacity(scheme == .dark ? 0.18 : 0.14))
                .overlay(alignment: .leading) {
                    if clamped > 0 {
                        Capsule()
                            .fill(color)
                            .scaleEffect(x: clamped, y: 1, anchor: .leading)
                    }
                }
                .clipShape(Capsule())
            if let pace, pace.isFinite, pace > 0, pace < 1 {
                PaceTick(fraction: pace)
                    .stroke(backing, lineWidth: 1.5)
                PaceTick(fraction: pace)
                    .fill(paceColor)
            }
        }
        .frame(height: 5.5)
        .accessibilityHidden(true)
    }
}

private extension Snapshot {
    func accountTitles() -> [String: String] {
        var totals: [String: Int] = [:]
        totals.reserveCapacity(accounts.count)
        for account in accounts {
            totals[account.name, default: 0] += 1
        }
        var seen: [String: Int] = [:]
        var titles: [String: String] = [:]
        titles.reserveCapacity(accounts.count)
        for account in accounts {
            if (totals[account.name] ?? 0) > 1 {
                let index = seen[account.name, default: 0] + 1
                seen[account.name] = index
                titles[account.id] = "\(account.name) \(index)"
            } else {
                titles[account.id] = account.name
            }
        }
        return titles
    }
}

private extension Account {
    var displayBalance: String? {
        guard let amount = balance?.trimmingCharacters(in: .whitespacesAndNewlines),
              !amount.isEmpty else { return nil }
        return amount
    }

    var providerKey: String {
        if let prefix = id.split(separator: ":").first, !prefix.isEmpty {
            return String(prefix).lowercased()
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

private extension Quota {
    func expired(at now: Int64) -> Bool { reset > 0 && reset <= now }

    func pace(at now: Int64) -> Double? {
        let cycle = KelvinFormat.cycle(name)
        guard cycle > 0, reset > now, reset > cycle else { return nil }
        return KelvinFormat.pace(now, reset - cycle, reset)
    }
}

struct KelvinPanel: View {
    let snapshot: Snapshot
    let now: Int64
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var navigation: NavigationState
    @ObservedObject var hoverState: HoverPopoutState
    var isPopout: Bool = false
    let refresh: () -> Void
    var onPopOut: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var hoveringDot = false
    @State private var hoveringRefresh = false
    @State private var hoveringSettings = false
    @State private var hoveringViewMenu = false
    @State private var hoveringBack = false
    @State private var hoveringQuit = false

    private var palette: Palette { Palette(scheme: scheme) }
    private var periodIndex: Int { navigation.periodIndex }
    private var period: Period? {
        switch periodIndex {
        case 0: return snapshot.periods.indices.contains(0) ? snapshot.periods[0] : nil
        case 1: return snapshot.week ?? (snapshot.periods.indices.contains(0) ? snapshot.periods[0] : nil)
        case 2: return snapshot.periods.indices.contains(1) ? snapshot.periods[1] : nil
        default: return snapshot.periods.indices.contains(2) ? snapshot.periods[2] : nil
        }
    }
    private var anchorSource: HoverAnchorSource { isPopout ? .popout : .popover }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 0) {
            if preferences.showingSettings {
                settingsView(now: now)
            } else {
                mainContent(now: now)
            }
            footer(now: now)
        }
        .foregroundStyle(palette.text)
        .font(.ui())
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, isPopout ? 34 : 13)
        .padding(.bottom, 10)
        .onChange(of: preferences.showingSettings) { _, showing in
            if showing { hoverState.hideImmediately() }
        }
        .onChange(of: navigation.view) { _, next in
            if next != .limits && next != .home {
                hoverState.hideImmediately()
            }
        }

        if isPopout {
            content
                .frame(minWidth: 340, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
                .background(palette.background)
        } else {
            content
                .frame(width: 360, height: 590)
                .background(palette.background)
                .clipShape(RoundedRectangle(cornerRadius: palette.radius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: palette.radius, style: .continuous)
                        .strokeBorder(palette.windowBorder, lineWidth: 0.75)
                }
        }
    }

    private func tabs(_ labels: [String], selected: Int, choose: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 2) {
            ForEach(labels.indices, id: \.self) { index in
                let active = selected == index
                Button {
                    withAnimation(.snappy(duration: 0.16, extraBounce: 0)) {
                        choose(index)
                    }
                } label: {
                    Text(labels[index])
                        .font(.ui(11.5, active ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(active ? palette.text : palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(palette.dark ? Color.white.opacity(0.14) : Color.white)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                palette.dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06),
                                                lineWidth: 0.5
                                            )
                                    }
                                    .shadow(color: Color.black.opacity(palette.dark ? 0.22 : 0.08), radius: 1.5, y: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.dark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        }
    }

    @ViewBuilder private func mainContent(now: Int64) -> some View {
        HStack(spacing: 8) {
            brandMark
            Spacer(minLength: 4)
            tabs(["Day", "7D", "Month", "Total"], selected: periodIndex) {
                navigation.selectPeriod($0)
            }
            .frame(width: 212)
        }
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("Total tokens")
                Spacer()
                if let period {
                    Text(KelvinFormat.usd(period.cost))
                        .monospacedDigit()
                }
            }
            .font(.ui(12.5, .semibold))
            .foregroundStyle(palette.muted)

            Text(period.map { KelvinFormat.grouped($0.tokens) } ?? "—")
                .font(.ui(34, .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 12)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            palette.hairline.frame(height: 0.75)
        }
        .contextMenu {
            if let period {
                Button("Copy Tokens") { copyToPasteboard(KelvinFormat.grouped(period.tokens)) }
                Button("Copy Cost") { copyToPasteboard(KelvinFormat.usd(period.cost)) }
                Button("Copy Summary") {
                    copyToPasteboard("\(KelvinFormat.grouped(period.tokens)) tokens · \(KelvinFormat.usd(period.cost))")
                }
            }
        }

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("top")
                    viewBody(now: now)
                        .padding(.vertical, 12)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: navigation.periodIndex) { _, _ in
                proxy.scrollTo("top", anchor: .top)
            }
            .onChange(of: navigation.view) { _, _ in
                proxy.scrollTo("top", anchor: .top)
            }
        }
    }

    @ViewBuilder private func viewBody(now: Int64) -> some View {
        switch navigation.view {
        case .home:
            homeView(now: now)
        case .limits:
            limitsView(now: now)
        case .provider:
            ProviderDetailView(
                snapshot: snapshot,
                periodIndex: periodIndex,
                now: now,
                palette: palette,
                navigation: navigation,
                preferences: preferences
            )
        case .tools:
            breakdownView(rows: period?.tools ?? [], total: period?.tokens ?? 0, emptyText: "No tool usage in this period", opensProvider: true)
        case .models:
            breakdownView(rows: period?.models ?? [], total: period?.tokens ?? 0, emptyText: "No model usage in this period")
        case .devices:
            breakdownView(rows: period?.devices ?? [], total: period?.tokens ?? 0, emptyText: "No device usage in this period")
        case .trends:
            TrendsView(history: snapshot.history, updated: snapshot.updated, now: now, palette: palette)
        }
    }

    @ViewBuilder private func limitsView(now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if snapshot.accounts.isEmpty {
                empty("No available limits")
            } else {
                let titles = snapshot.accountTitles()
                ForEach(snapshot.accounts) { account in
                    accountSection(account, title: titles[account.id] ?? account.name, now: now)
                }
            }
        }
    }

    @ViewBuilder private func homeView(now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if !snapshot.accounts.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("Limits", actionTitle: snapshot.accounts.count > 3 ? "See all" : nil) {
                        navigation.select(.limits)
                    }
                    let titles = snapshot.accountTitles()
                    ForEach(Array(snapshot.accounts.prefix(3))) { account in
                        accountSection(account, title: titles[account.id] ?? account.name, now: now)
                    }
                }
            }

            if let period, !period.tools.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("Tools", actionTitle: "See all") {
                        navigation.select(.tools)
                    }
                    ForEach(Array(period.tools.prefix(3))) { row in
                        Button {
                            navigation.openProvider(row.name)
                        } label: {
                            usageRow(row, total: period.tokens)
                                .contentShape(Rectangle())
                        }
                        .help("Open \(row.name) details")
                    }
                }
            }

            if let period, let models = period.models, !models.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("Models", actionTitle: "See all") {
                        navigation.select(.models)
                    }
                    ForEach(Array(models.prefix(3))) { row in
                        usageRow(row, total: period.tokens)
                    }
                }
            }

            if let history = snapshot.history, !history.daily.isEmpty {
                homeSparkline(history: history, now: now)
            }

            if snapshot.accounts.isEmpty && (period?.tools.isEmpty ?? true) && (period?.models?.isEmpty ?? true) {
                empty("No usage yet")
            }
        }
    }

    private func sectionHeader(_ title: String, actionTitle: String?, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.muted)
            Spacer()
            if let actionTitle {
                Button(actionTitle, action: action)
                    .font(.ui(11, .semibold))
                    .foregroundStyle(palette.blue)
            }
        }
    }

    private func homeSparkline(history: TrendHistory, now: Int64) -> some View {
        let bars = TrendSeriesBuilder.dailyBuckets(history: history, count: 14, now: now)
        let maxTokens = max(Int64(1), bars.map(\.tokens).max() ?? 1)
        let totalTokens = bars.reduce(Int64(0)) { $0 + $1.tokens }
        let totalCost = bars.reduce(0.0) { $0 + $1.cost }

        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Last 14 days", actionTitle: "Trends") {
                navigation.select(.trends)
            }
            Button {
                navigation.select(.trends)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(bars) { bar in
                            let fraction = Double(bar.tokens) / Double(maxTokens)
                            let h: CGFloat = bar.tokens > 0 ? max(3, CGFloat(fraction) * 34) : 2
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(bar.tokens > 0 ? palette.blue : palette.muted.opacity(0.24))
                                .frame(maxWidth: .infinity, minHeight: h, maxHeight: h)
                        }
                    }
                    .frame(height: 36, alignment: .bottom)

                    HStack {
                        if let first = bars.first, let last = bars.last {
                            Text("\(first.axisLabel) – \(last.axisLabel)")
                                .font(.ui(10))
                                .foregroundStyle(palette.muted)
                        }
                        Spacer()
                        Text("\(KelvinFormat.compact(totalTokens)) · \(KelvinFormat.usd(totalCost))")
                            .font(.ui(11, .semibold))
                            .foregroundStyle(palette.text)
                    }
                }
                .padding(10)
                .background {
                    RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                        .fill(palette.cardFill)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                        .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                }
                .contentShape(Rectangle())
            }
            .help("Open Trends (⌘6)")
        }
    }

    @ViewBuilder private func breakdownView(rows: [UsageRow], total: Int64, emptyText: String, opensProvider: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if period == nil {
                empty("Waiting for usage")
            } else if rows.isEmpty {
                empty(emptyText)
            } else {
                ForEach(rows) { row in
                    if opensProvider {
                        Button {
                            navigation.openProvider(row.name)
                        } label: {
                            usageRow(row, total: total)
                                .contentShape(Rectangle())
                        }
                        .help("Open \(row.name) cross-device details")
                    } else {
                        usageRow(row, total: total)
                    }
                }
            }
        }
    }

    @ViewBuilder private var brandMark: some View {
        if let onPopOut, !isPopout {
            HStack(alignment: .center, spacing: 0) {
                Text("Σ")
                    .font(.heading(19))
                    .foregroundStyle(palette.blue)
                Button(action: onPopOut) {
                    Circle()
                        .fill(palette.blue)
                        .frame(width: hoveringDot ? 7 : 5.5, height: hoveringDot ? 7 : 5.5)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 6)
                        .background {
                            if hoveringDot {
                                Circle().fill(palette.blue.opacity(0.16)).frame(width: 16, height: 16)
                            }
                        }
                        .offset(y: 4)
                        .contentShape(Rectangle())
                }
                .onHover { hoveringDot = $0 }
                .accessibilityLabel("Pop out window")
                .help("Pop out into separate window")
            }
            .contentShape(Rectangle())
            .onTapGesture { onPopOut() }
            .help("Click the dot to pop out a separate window")
        } else {
            HStack(alignment: .center, spacing: 3) {
                Text("Σ").font(.heading(19)).foregroundStyle(palette.blue)
                Circle().fill(palette.blue).frame(width: 5.5, height: 5.5).offset(y: 4)
            }
            .accessibilityLabel("Token Monitor")
        }
    }

    private func empty(_ message: String) -> some View {
        Text(snapshot.updated == 0 ? "Waiting for the first reading" : message)
            .foregroundStyle(palette.muted)
            .padding(.top, 30)
            .frame(maxWidth: .infinity)
    }

    private func accountSection(_ account: Account, title: String, now: Int64) -> some View {
        let isHovered = hoverState.accountID == account.id
        let cardRadius: CGFloat = palette.cardRadius
        let fillColor: Color = isHovered
            ? palette.blue.opacity(scheme == .dark ? 0.14 : 0.085)
            : palette.cardFill
        let strokeColor: Color = isHovered
            ? palette.blue.opacity(scheme == .dark ? 0.34 : 0.28)
            : palette.cardStroke
        let pinnedToBar = preferences.menuBarMode.isLimitsMode
            && preferences.menuBarProviders.count == 1
            && preferences.isMenuBarProviderSelected(account.name)

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                hoverState.hideImmediately()
                navigation.openProvider(account.providerKey)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(title).font(.heading(15.5)).foregroundStyle(palette.text).layoutPriority(1)
                    if !account.plan.isEmpty {
                        Text(account.plan)
                            .font(.ui(10.5, .semibold))
                            .foregroundStyle(palette.muted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background {
                                Capsule().fill(palette.dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
                            }
                    }
                    Spacer(minLength: 0)
                    if account.updated > 0 {
                        Text(KelvinFormat.age(now - account.updated))
                            .monospacedDigit()
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? palette.blue : palette.muted.opacity(0.55))
                }
                .font(.ui(11)).lineLimit(1)
                .foregroundStyle(palette.muted)
                .contentShape(Rectangle())
            }
            .help("Open \(title) cross-device details")
            if let amount = account.displayBalance {
                HStack {
                    Text("Balance")
                    Spacer()
                    Text(amount).font(.ui(13, .bold)).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            } else if account.windows.isEmpty {
                Text("No quota reported").foregroundStyle(palette.muted)
            }
            ForEach(account.windows) { quota in
                let pace = quota.expired(at: now) ? nil : quota.pace(at: now)
                Button {
                    hoverState.selectWindow(
                        account: account,
                        windowID: quota.id,
                        snapshot: snapshot,
                        now: now,
                        source: anchorSource
                    )
                } label: {
                    VStack(spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(quota.name).lineLimit(1)
                            Spacer(minLength: 0)
                            if quota.reset > now {
                                Text("Reset \(KelvinFormat.reset(quota.reset - now))")
                                    .font(.ui(11)).foregroundStyle(palette.muted).monospacedDigit()
                            }
                            if quota.expired(at: now) {
                                Text("Awaiting update").font(.ui(11)).foregroundStyle(palette.muted)
                            } else {
                                Text(KelvinFormat.remaining(quota.left)).font(.ui(13, .bold)).monospacedDigit()
                                    .frame(minWidth: 58, alignment: .trailing)
                            }
                        }
                        if !quota.expired(at: now) {
                            Meter(
                                fraction: KelvinFormat.fraction(quota.left, 100),
                                color: palette.category(account.name),
                                pace: pace
                            )
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Show quota history")
                .help(quotaHelp(quota, pace: pace))
            }
        }
        .padding(11)
        .background {
            RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                .fill(fillColor)
                .shadow(color: Color.black.opacity(scheme == .dark ? 0 : 0.035), radius: 2, y: 0.75)
        }
        .overlay {
            RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: isHovered ? 1 : 0.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { inside in
            if inside {
                hoverState.enterAccount(account, snapshot: snapshot, now: now, source: anchorSource)
            } else {
                hoverState.leaveAccount(account.id)
            }
        }
        .contextMenu {
            Button("Open \(title) Details") {
                hoverState.hideImmediately()
                navigation.openProvider(account.providerKey)
            }
            Button(pinnedToBar ? "Restore Auto Menu Bar" : "Show \(account.name) in Menu Bar") {
                preferences.pinSingleMenuBarProvider(account.name)
            }
            Divider()
            Button("Copy Quota Summary") {
                let summary = account.windows.map { "\($0.name): \(KelvinFormat.remaining($0.left))" }.joined(separator: " · ")
                copyToPasteboard("\(title) — \(summary)")
            }
        }
    }

    private func usageRow(_ row: UsageRow, total: Int64) -> some View {
        let share = KelvinFormat.fraction(Double(row.tokens), Double(total))
        let shareLabel: String = {
            if row.tokens <= 0 || total <= 0 { return "0%" }
            let pct = share * 100
            return pct < 1 ? "<1%" : "\(Int(pct.rounded()))%"
        }()
        return VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(KelvinFormat.compact(row.tokens))
                    .font(.ui(12, .semibold))
                    .monospacedDigit()
                Text(KelvinFormat.usd(row.cost))
                    .font(.ui(11))
                    .foregroundStyle(palette.muted)
                    .monospacedDigit()
                Text(shareLabel)
                    .font(.ui(11))
                    .foregroundStyle(palette.muted)
                    .monospacedDigit()
                    .frame(minWidth: 30, alignment: .trailing)
            }
            Meter(fraction: share, color: palette.category(row.name))
        }
        .accessibilityElement(children: .combine)
        .help("\(row.name) · \(KelvinFormat.grouped(row.tokens)) tokens · \(KelvinFormat.usd(row.cost)) (\(shareLabel))")
        .contextMenu {
            Button("Copy Name") { copyToPasteboard(row.name) }
            Button("Copy Usage") {
                copyToPasteboard("\(row.name): \(KelvinFormat.grouped(row.tokens)) tokens · \(KelvinFormat.usd(row.cost)) (\(shareLabel))")
            }
        }
    }

    private func quotaHelp(_ quota: Quota, pace: Double?) -> String {
        guard let pace else { return "Hover or click to inspect \(quota.name) history" }
        let pacePct = Int((pace * 100).rounded())
        let delta = Int((quota.left - pace * 100).rounded())
        let status = delta >= 0 ? "+\(delta)% ahead" : "\(delta)% behind"
        return "\(quota.name) · Even pace \(pacePct)% (\(status)) · Click to focus tab"
    }

    private func footer(now: Int64) -> some View {
        let statusColor: Color = {
            switch snapshot.status {
            case "Synced", "Local": return palette.teal
            case "Updating", "Connecting": return palette.blue
            default: return palette.amber
            }
        }()

        return HStack(spacing: 6) {
            Menu {
                ForEach(MainView.allCases) { item in
                    Button {
                        preferences.showingSettings = false
                        navigation.select(item)
                    } label: {
                        if !preferences.showingSettings && navigation.view == item {
                            Label(item.title, systemImage: "checkmark")
                        } else {
                            Text(item.title)
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character(item.shortcutDigit)), modifiers: .command)
                }
            } label: {
                HStack(spacing: 4) {
                    Text(navigation.view.title)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoveringViewMenu ? palette.hoverFill : Color.clear)
                }
                .contentShape(Rectangle())
            }
            .onHover { hoveringViewMenu = $0 }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Switch view (⌘1–⌘7)")

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(snapshot.status).lineLimit(1)
                if snapshot.updated > 0 {
                    Text("· \(KelvinFormat.age(now - snapshot.updated))")
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .font(.ui(11))
            .foregroundStyle(palette.muted)
            .lineLimit(1)

            Spacer(minLength: 4)

            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(
                        snapshot.status == "Updating"
                            ? palette.blue.opacity(0.65)
                            : (hoveringRefresh ? palette.text : palette.muted)
                    )
                    .frame(width: 24, height: 24)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(hoveringRefresh ? palette.hoverFill : Color.clear)
                    }
                    .contentShape(Rectangle())
            }
            .onHover { hoveringRefresh = $0 }
            .disabled(snapshot.status == "Updating")
            .accessibilityLabel("Refresh")
            .help("Refresh usage and quotas (⌘R)")

            Button {
                if preferences.showingSettings {
                    preferences.showingSettings = false
                } else {
                    hoverState.hideImmediately()
                    preferences.refreshRuntimeInfo()
                    preferences.showingSettings = true
                }
            } label: {
                Image(systemName: preferences.showingSettings ? "gearshape.fill" : "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        preferences.showingSettings
                            ? palette.blue
                            : (hoveringSettings ? palette.text : palette.muted)
                    )
                    .frame(width: 24, height: 24)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(preferences.showingSettings
                                  ? palette.blue.opacity(palette.dark ? 0.16 : 0.10)
                                  : (hoveringSettings ? palette.hoverFill : Color.clear))
                    }
                    .contentShape(Rectangle())
            }
            .onHover { hoveringSettings = $0 }
            .accessibilityLabel("Settings")
            .help("Settings (⌘,)")
        }
        .frame(height: 30)
        .padding(.top, 6)
        .overlay(alignment: .top) {
            palette.hairline.frame(height: 0.75)
        }
    }

    @ViewBuilder private func settingsView(now: Int64) -> some View {
        let preview = MenuBarRenderer.content(
            for: snapshot,
            mode: preferences.menuBarMode,
            providers: preferences.menuBarProviders,
            now: now
        )
        let availableProviders: [String] = {
            var list = MenuBarRenderer.availableProviders(in: snapshot)
            for selected in preferences.menuBarProviders
            where !list.contains(where: { $0.lowercased() == selected.lowercased() }) {
                list.append(selected)
            }
            return list
        }()
        let widgetBinding = Binding<Bool>(
            get: { preferences.desktopWidgetVisible },
            set: { next in
                preferences.desktopWidgetVisible = next
                preferences.onDesktopWidgetToggled?(next)
            }
        )
        let loginBinding = Binding<Bool>(
            get: { preferences.loginStatus == .enabled },
            set: { _ in preferences.onLoginToggled?() }
        )

        HStack {
            Button {
                preferences.showingSettings = false
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Back")
                }
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoveringBack ? palette.hoverFill : Color.clear)
                }
                .contentShape(Rectangle())
            }
            .onHover { hoveringBack = $0 }
            Spacer()
            Text("Settings").font(.heading(15.5))
            Spacer()
            Button {
                NSApp.terminate(nil)
            } label: {
                Text("Quit")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(hoveringQuit ? palette.text : palette.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(hoveringQuit ? palette.hoverFill : Color.clear)
                    }
                    .contentShape(Rectangle())
            }
            .onHover { hoveringQuit = $0 }
        }
        .frame(height: 32)
        .overlay(alignment: .bottom) { palette.hairline.frame(height: 0.75) }

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Menu bar section (native grouped form)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Menu bar").font(.ui(11.5, .semibold)).foregroundStyle(palette.muted)
                        Spacer()
                        menuBarPreviewBadge(preview)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Text("Display")
                                .font(.ui(12.5, .medium))
                                .foregroundStyle(palette.text)
                            Spacer(minLength: 4)
                            Menu {
                                ForEach(MenuBarMode.Group.allCases, id: \.self) { group in
                                    Section(group.rawValue) {
                                        ForEach(MenuBarMode.allCases.filter { $0.group == group }) { mode in
                                            Button {
                                                preferences.setMenuBarMode(mode)
                                            } label: {
                                                if preferences.menuBarMode == mode {
                                                    Label(mode.title, systemImage: "checkmark")
                                                } else {
                                                    Text(mode.title)
                                                }
                                            }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(preferences.menuBarMode.shortTitle)
                                        .font(.ui(12, .medium))
                                        .foregroundStyle(palette.text)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(palette.muted)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(palette.dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                }
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }
                        .padding(.vertical, 8)

                        palette.hairline.frame(height: 0.5)

                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("Limits provider")
                                    .font(.ui(12.5, .medium))
                                    .foregroundStyle(palette.text)
                                Spacer()
                                if !preferences.menuBarMode.isLimitsMode {
                                    Button("Use limit bars") {
                                        preferences.setMenuBarMode(.barsAllSessions)
                                    }
                                    .font(.ui(11, .semibold))
                                    .foregroundStyle(palette.blue)
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    providerChip(
                                        label: "Auto",
                                        accent: palette.blue,
                                        active: preferences.menuBarProviders.isEmpty
                                    ) {
                                        preferences.setMenuBarProviders([])
                                    }
                                    ForEach(availableProviders, id: \.self) { name in
                                        let active = preferences.isMenuBarProviderSelected(name)
                                        providerChip(
                                            label: name,
                                            accent: palette.category(name),
                                            active: active
                                        ) {
                                            if !preferences.menuBarMode.isLimitsMode {
                                                preferences.setMenuBarMode(.barsAllSessions)
                                            }
                                            preferences.toggleMenuBarProvider(name)
                                        }
                                    }
                                }
                            }
                            Text(MenuBarRenderer.providerSummary(
                                providers: preferences.menuBarProviders,
                                snapshot: snapshot,
                                mode: preferences.menuBarMode
                            ))
                            .font(.ui(11))
                            .foregroundStyle(palette.muted)
                            .lineLimit(2)
                        }
                        .padding(.vertical, 8)
                    }
                    .padding(.horizontal, 11)
                    .background {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .fill(palette.cardFill)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                    }
                }

                // General switches (native macOS Toggle switches)
                VStack(alignment: .leading, spacing: 6) {
                    Text("General").font(.ui(11.5, .semibold)).foregroundStyle(palette.muted)
                    VStack(spacing: 0) {
                        HStack {
                            Text("Desktop widget")
                                .font(.ui(12.5, .medium))
                                .foregroundStyle(palette.text)
                            Spacer()
                            Toggle("", isOn: widgetBinding)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                        .padding(.vertical, 7)

                        palette.hairline.frame(height: 0.5)

                        HStack {
                            Text("Open at login")
                                .font(.ui(12.5, .medium))
                                .foregroundStyle(palette.text)
                            Spacer()
                            if preferences.loginStatus == .requiresApproval {
                                Button("Approve in System Settings…") {
                                    preferences.onLoginToggled?()
                                }
                                .font(.ui(11, .semibold))
                                .foregroundStyle(palette.blue)
                            } else {
                                Toggle("", isOn: loginBinding)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 7)
                    }
                    .padding(.horizontal, 11)
                    .background {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .fill(palette.cardFill)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                    }
                }

                // Data import
                VStack(alignment: .leading, spacing: 6) {
                    Text("Quota history import").font(.ui(11.5, .semibold)).foregroundStyle(palette.muted)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("CodexBar & legacy history")
                                    .font(.ui(12.5, .medium))
                                    .foregroundStyle(palette.text)
                                Text(preferences.importStatus ?? "Import 14-day quota usage and pace samples")
                                    .font(.ui(11))
                                    .foregroundStyle(palette.muted)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            Button {
                                preferences.onImportHistory?()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "square.and.arrow.down")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(preferences.isImporting ? "Importing…" : "Import")
                                }
                                .font(.ui(11.5, .semibold))
                                .foregroundStyle(palette.blue)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(palette.blue.opacity(palette.dark ? 0.16 : 0.10))
                                }
                            }
                            .disabled(preferences.isImporting)
                        }
                    }
                    .padding(11)
                    .background {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .fill(palette.cardFill)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                    }
                }

                // Sync & Configuration
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sync & configuration").font(.ui(11.5, .semibold)).foregroundStyle(palette.muted)
                        Spacer()
                        Button {
                            preferences.openSettingsFile()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "folder")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Reveal in Finder")
                            }
                            .font(.ui(11, .semibold))
                            .foregroundStyle(palette.blue)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        configRow("Mode", preferences.syncSummary.hubMode)
                        if !preferences.syncSummary.hubUrl.isEmpty {
                            configRow("Hub", preferences.syncSummary.hubUrl)
                        }
                        configRow("Device", preferences.syncSummary.deviceId)
                        configRow("Tools", preferences.syncSummary.clients)
                        configRow("Quotas", preferences.syncSummary.limitProviders)
                        configRow("Quota cadence", "\(preferences.syncSummary.limitsRefreshMinutes)m")
                    }
                    .padding(11)
                    .background {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .fill(palette.cardFill)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                            .strokeBorder(palette.cardStroke, lineWidth: 0.5)
                    }
                }

                // Shortcuts legend
                HStack(spacing: 8) {
                    Text("⌘1–7 Views")
                    Text("·")
                    Text("⌘[ / ⌘] Period")
                    Text("·")
                    Text("⌘R Refresh")
                    Text("·")
                    Text("⌘, Settings")
                }
                .font(.ui(10.5))
                .foregroundStyle(palette.muted.opacity(0.85))
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
            }
            .padding(.vertical, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func menuBarPreviewBadge(_ content: MenuBarContent) -> some View {
        HStack(spacing: 4) {
            if let pair = content.bars {
                VStack(spacing: 2.5) {
                    miniPreviewBar(pair.top)
                    miniPreviewBar(pair.bottom)
                }
                .frame(width: 22)
            } else {
                Text(content.title.isEmpty ? "Σ" : content.title)
                    .font(.ui(11, .semibold))
                    .foregroundStyle(palette.text)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
        }
    }

    private func miniPreviewBar(_ percent: Int?) -> some View {
        let fraction = percent.map { Double(min(100, max(0, $0))) / 100.0 } ?? 0
        return Rectangle()
            .fill(palette.text.opacity(0.24))
            .overlay(alignment: .leading) {
                if fraction > 0 {
                    Rectangle()
                        .fill(palette.text)
                        .scaleEffect(x: fraction, y: 1, anchor: .leading)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 1.5))
            .frame(height: 3.5)
    }

    private func settingsToggleRow(title: String, detail: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.ui(12, .medium)).foregroundStyle(palette.text)
                Spacer()
                Text(detail)
                    .font(.ui(12, .semibold))
                    .foregroundStyle(active ? palette.blue : palette.muted)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
    }

    private func configRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.ui(11)).foregroundStyle(palette.muted).frame(width: 82, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .font(.ui(11, .medium))
                .foregroundStyle(palette.text)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func providerChip(label: String, accent: Color, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(active ? accent : palette.muted.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.ui(11, active ? .semibold : .medium))
                    .foregroundStyle(active ? palette.text : palette.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: palette.controlRadius, style: .continuous)
                    .fill(active ? accent.opacity(scheme == .dark ? 0.18 : 0.12) : (scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)))
            }
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: palette.controlRadius, style: .continuous)
                        .strokeBorder(accent.opacity(scheme == .dark ? 0.45 : 0.35), lineWidth: 0.75)
                }
            }
            .contentShape(Rectangle())
        }
    }
}

// MARK: - Single Provider Detail View (CodexBar-style across all devices)

private struct ProviderDetailView: View {
    private struct Choice: Identifiable, Equatable {
        let key: String
        let name: String
        let hasLimits: Bool
        var id: String { key }
    }

    let snapshot: Snapshot
    let periodIndex: Int
    let now: Int64
    let palette: Palette
    @ObservedObject var navigation: NavigationState
    @ObservedObject var preferences: PreferencesStore

    @State private var selectedWindowID: String? = nil
    @State private var hoveredDayIndex: Int? = nil

    private var choices: [Choice] {
        var seen = Set<String>()
        var result: [Choice] = []

        func canonical(_ raw: String) -> String {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch lower {
            case "github copilot": return "copilot"
            case "deepseek harness": return "dsh"
            default: return lower
            }
        }

        let limitKeys = Set(snapshot.accounts.map(\.providerKey))

        if let details = snapshot.providers {
            for detail in details {
                let key = canonical(detail.key)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                result.append(Choice(key: key, name: detail.name, hasLimits: limitKeys.contains(key)))
            }
        }
        for account in snapshot.accounts {
            let key = canonical(account.providerKey)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(Choice(key: key, name: account.name, hasLimits: true))
        }
        for period in snapshot.periods {
            for tool in period.tools {
                let key = canonical(tool.name)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                result.append(Choice(key: key, name: tool.name, hasLimits: limitKeys.contains(key)))
            }
        }
        return result
    }

    private func resolveChoice(in list: [Choice]) -> Choice? {
        let query = navigation.selectedProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            if let exact = list.first(where: { $0.key == query || $0.name.lowercased() == query }) {
                return exact
            }
        }
        return list.first
    }

    private func matchingAccounts(for choice: Choice) -> [Account] {
        snapshot.accounts.filter {
            $0.providerKey == choice.key || $0.name.lowercased() == choice.name.lowercased()
        }
    }

    private func matchingDetail(for choice: Choice) -> ProviderDetail? {
        snapshot.providers?.first {
            $0.key.lowercased() == choice.key || $0.name.lowercased() == choice.name.lowercased()
        }
    }

    var body: some View {
        let list = choices
        if list.isEmpty {
            Text(snapshot.updated == 0 ? "Waiting for the first reading" : "No providers reported yet")
                .foregroundStyle(palette.muted)
                .padding(.top, 30)
                .frame(maxWidth: .infinity)
        } else if let active = resolveChoice(in: list) {
            let accounts = matchingAccounts(for: active)
            let detail = matchingDetail(for: active)
            let accent = palette.category(active.name)
            let pinnedToBar = preferences.menuBarMode.isLimitsMode
                && preferences.menuBarProviders.count == 1
                && preferences.isMenuBarProviderSelected(active.name)

            VStack(alignment: .leading, spacing: 14) {
                // Provider selector strip
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(list) { item in
                            let selected = item.key == active.key
                            let dot = palette.category(item.name)
                            Button {
                                navigation.selectProvider(item.key)
                                selectedWindowID = nil
                                hoveredDayIndex = nil
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(selected ? dot : dot.opacity(0.45))
                                        .frame(width: 6, height: 6)
                                    Text(item.name)
                                        .font(.ui(11, selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? palette.text : palette.muted)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background {
                                    RoundedRectangle(cornerRadius: palette.dark ? 7 : 4)
                                        .fill(selected
                                              ? dot.opacity(palette.dark ? 0.18 : 0.11)
                                              : (palette.dark ? Color.white.opacity(0.04) : Color.black.opacity(0.035)))
                                }
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: palette.dark ? 7 : 4)
                                            .strokeBorder(dot.opacity(palette.dark ? 0.45 : 0.35), lineWidth: 1)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }

                // Provider header + pin to menu bar
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(active.name)
                                .font(.heading(19))
                                .foregroundStyle(palette.text)
                            if let plan = accounts.first?.plan, !plan.isEmpty {
                                Text(plan)
                                    .font(.ui(11, .semibold))
                                    .foregroundStyle(accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background {
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(accent.opacity(palette.dark ? 0.16 : 0.10))
                                    }
                            }
                        }
                        if let updated = accounts.map(\.updated).max(), updated > 0 {
                            Text("Updated \(KelvinFormat.age(now - updated)) across all devices")
                                .font(.ui(11))
                                .foregroundStyle(palette.muted)
                        } else {
                            Text("Aggregated across all devices")
                                .font(.ui(11))
                                .foregroundStyle(palette.muted)
                        }
                    }
                    Spacer(minLength: 4)
                    if !accounts.isEmpty {
                        Button {
                            preferences.pinSingleMenuBarProvider(active.name)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: pinnedToBar ? "pin.fill" : "pin")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(pinnedToBar ? "In bar" : "Pin bar")
                                    .font(.ui(11, .semibold))
                            }
                            .foregroundStyle(pinnedToBar ? palette.blue : palette.muted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background {
                                RoundedRectangle(cornerRadius: palette.dark ? 7 : 4)
                                    .fill(pinnedToBar
                                          ? palette.blue.opacity(palette.dark ? 0.18 : 0.11)
                                          : (palette.dark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)))
                            }
                            .contentShape(Rectangle())
                        }
                        .help(pinnedToBar ? "Showing \(active.name) in menu bar (click to restore Auto)" : "Show \(active.name) limits in the menu bar")
                    }
                }

                // Live quota windows + CodexBar pace forecasts + inline chart
                if !accounts.isEmpty {
                    ForEach(accounts) { account in
                        quotaCard(account: account, accent: accent)
                    }
                }

                // CodexBar-style Cost & Tokens summary across all devices
                costSummarySection(choice: active, detail: detail)

                // 30-day provider activity chart
                if let detail, !detail.daily.isEmpty {
                    providerDailyChart(detail: detail, accent: accent)
                }

                // Token composition (Input / Output / Cache read / Cache write)
                if let detail, let p = selectedProviderPeriod(detail: detail) {
                    if p.inputTokens + p.outputTokens + p.cacheReadTokens + p.cacheWriteTokens > 0 {
                        tokenCompositionSection(period: p, accent: accent)
                    }
                    if !p.devices.isEmpty {
                        rankedSection(title: "Devices · \(periodLabel)", rows: p.devices, total: p.tokens, accent: accent)
                    }
                    if !p.models.isEmpty {
                        rankedSection(title: "Models · \(periodLabel)", rows: p.models, total: p.tokens, accent: accent)
                    }
                }
            }
        }
    }

    private func selectedProviderPeriod(detail: ProviderDetail) -> ProviderPeriod? {
        switch periodIndex {
        case 0: return detail.periods.indices.contains(0) ? detail.periods[0] : nil
        case 1: return detail.weekPeriod ?? (detail.periods.indices.contains(0) ? detail.periods[0] : nil)
        case 2: return detail.periods.indices.contains(1) ? detail.periods[1] : nil
        default: return detail.periods.indices.contains(2) ? detail.periods[2] : nil
        }
    }

    private var periodLabel: String {
        switch periodIndex {
        case 0: return "Day"
        case 1: return "7D"
        case 2: return "Month"
        default: return "Total"
        }
    }

    @ViewBuilder private func quotaCard(account: Account, accent: Color) -> some View {
        let activeWindow: Quota? = {
            guard !account.windows.isEmpty else { return nil }
            if let id = selectedWindowID, let found = account.windows.first(where: { $0.id == id }) {
                return found
            }
            if let weekly = account.windows.first(where: {
                let lower = $0.name.lowercased()
                return lower == "weekly" || lower == "7d" || lower.contains("weekly")
            }) {
                return weekly
            }
            return account.windows.first
        }()

        VStack(alignment: .leading, spacing: 10) {
            if let amount = account.displayBalance {
                HStack {
                    Text("Credit balance")
                        .font(.ui(12, .semibold))
                        .foregroundStyle(palette.muted)
                    Spacer()
                    Text(amount)
                        .font(.ui(14, .bold))
                        .foregroundStyle(palette.text)
                }
            }

            ForEach(account.windows) { quota in
                let expired = quota.expired(at: now)
                let paceFraction = expired ? nil : quota.pace(at: now)
                let paceInfo = expired ? nil : QuotaPace.evaluate(window: quota, now: now)
                let isSelected = activeWindow?.id == quota.id

                Button {
                    selectedWindowID = quota.id
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(quota.name)
                                .font(.ui(13, .semibold))
                                .foregroundStyle(palette.text)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if quota.reset > now {
                                let resetDate = Date(timeIntervalSince1970: Double(quota.reset))
                                Text("Reset \(KelvinFormat.reset(quota.reset - now)) · \(CachedDateFormatters.shortTime.string(from: resetDate))")
                                    .font(.ui(10))
                                    .foregroundStyle(palette.muted)
                                    .lineLimit(1)
                            }
                            if expired {
                                Text("Awaiting update")
                                    .font(.ui(11))
                                    .foregroundStyle(palette.muted)
                            } else {
                                Text(KelvinFormat.remaining(quota.left))
                                    .font(.ui(13, .bold))
                                    .foregroundStyle(palette.text)
                            }
                        }

                        if !expired {
                            Meter(
                                fraction: KelvinFormat.fraction(quota.left, 100),
                                color: accent,
                                pace: paceFraction
                            )
                        }

                        if let paceInfo {
                            HStack(spacing: 6) {
                                Text(paceInfo.summary)
                                    .foregroundStyle(paceStageColor(paceInfo.stage))
                                Spacer(minLength: 4)
                                Text(paceInfo.forecast)
                                    .foregroundStyle(paceInfo.stage == .deficit || paceInfo.stage == .exhausted
                                                     ? palette.amber : palette.muted)
                            }
                            .font(.ui(10, .semibold))
                            .lineLimit(1)
                        }
                    }
                    .padding(7)
                    .background {
                        RoundedRectangle(cornerRadius: palette.dark ? 7 : 4)
                            .fill(isSelected
                                  ? accent.opacity(palette.dark ? 0.12 : 0.07)
                                  : Color.clear)
                    }
                    .contentShape(Rectangle())
                }
            }

            if let activeWindow {
                Divider().opacity(0.16)
                SideQuotaPaceChart(quota: activeWindow, updated: account.updated, now: now, palette: palette)
                    .id("detail-pace/\(account.id)/\(activeWindow.id)")
                Divider().opacity(0.14)
                DailyQuotaUsageChart(quota: activeWindow, now: now, palette: palette)
                    .id("detail-daily/\(account.id)/\(activeWindow.id)")
            }
        }
        .padding(11)
        .background {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .fill(palette.cardFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .strokeBorder(palette.cardStroke, lineWidth: 0.5)
        }
    }

    private func paceStageColor(_ stage: QuotaPace.Stage) -> Color {
        switch stage {
        case .reserve: return palette.teal
        case .onPace: return palette.muted
        case .deficit, .exhausted: return palette.amber
        }
    }

    private func costSummarySection(choice: Choice, detail: ProviderDetail?) -> some View {
        func fallbackRow(_ index: Int) -> UsageRow? {
            guard snapshot.periods.indices.contains(index) else { return nil }
            return snapshot.periods[index].tools.first {
                $0.name.lowercased() == choice.name.lowercased()
            }
        }

        let todayTokens = detail?.periods.indices.contains(0) == true ? detail!.periods[0].tokens : (fallbackRow(0)?.tokens ?? 0)
        let todayCost = detail?.periods.indices.contains(0) == true ? detail!.periods[0].cost : (fallbackRow(0)?.cost ?? 0)
        let weekFallback = snapshot.week?.tools.first { $0.name.lowercased() == choice.name.lowercased() }
        let weekTokens = detail?.weekPeriod?.tokens ?? weekFallback?.tokens ?? todayTokens
        let weekCost = detail?.weekPeriod?.cost ?? weekFallback?.cost ?? todayCost
        let last30Tokens = detail?.last30DaysTokens ?? (fallbackRow(1)?.tokens ?? 0)
        let last30Cost = detail?.last30DaysCost ?? (fallbackRow(1)?.cost ?? 0)
        let allTokens = detail?.periods.indices.contains(2) == true ? detail!.periods[2].tokens : (fallbackRow(2)?.tokens ?? 0)
        let allCost = detail?.periods.indices.contains(2) == true ? detail!.periods[2].cost : (fallbackRow(2)?.cost ?? 0)

        return VStack(alignment: .leading, spacing: 6) {
            Text("Usage across all devices")
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.muted)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                summaryBox(label: "Today", cost: todayCost, tokens: todayTokens)
                summaryBox(label: "Last 7d", cost: weekCost, tokens: weekTokens)
                summaryBox(label: "Last 30d", cost: last30Cost, tokens: last30Tokens)
                summaryBox(label: "All time", cost: allCost, tokens: allTokens)
            }
        }
    }

    private func summaryBox(label: String, cost: Double, tokens: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ui(10, .semibold))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
            Text(KelvinFormat.usd(cost))
                .font(.ui(14, .semibold))
                .monospacedDigit()
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text("\(KelvinFormat.compact(tokens)) tok")
                .font(.ui(10))
                .monospacedDigit()
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .fill(palette.cardFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .strokeBorder(palette.cardStroke, lineWidth: 0.5)
        }
    }

    @ViewBuilder private func providerDailyChart(detail: ProviderDetail, accent: Color) -> some View {
        let synthetic = TrendHistory(activeDays: detail.daily.count, daily: detail.daily, monthly: [])
        let buckets = TrendSeriesBuilder.dailyBuckets(history: synthetic, count: 30, now: now)
        let maxTokens = max(Int64(1), buckets.map(\.tokens).max() ?? 1)
        let activeBucket = hoveredDayIndex.flatMap { buckets.indices.contains($0) ? buckets[$0] : nil }
            ?? buckets.last(where: { $0.tokens > 0 || $0.cost > 0 })
            ?? buckets.last

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Daily activity · 30 days")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(palette.muted)
                Spacer()
                if let activeBucket {
                    Text("\(activeBucket.detailLabel) · \(KelvinFormat.compact(activeBucket.tokens)) · \(KelvinFormat.usd(activeBucket.cost))")
                        .font(.ui(10, .semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                }
            }

            HStack(alignment: .bottom, spacing: 2) {
                ForEach(buckets) { bucket in
                    let isHovered = hoveredDayIndex == bucket.index
                    let dimmed = hoveredDayIndex != nil && !isHovered
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if bucket.tokens > 0 {
                            let h = max(3, CGFloat(Double(bucket.tokens) / Double(maxTokens)) * 46)
                            RoundedRectangle(cornerRadius: 1)
                                .fill(accent.opacity(dimmed ? 0.40 : 1.0))
                                .frame(height: h)
                        } else {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(palette.muted.opacity(isHovered ? 0.55 : 0.22))
                                .frame(height: 2)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { hoveredDayIndex = bucket.index }
                        else if hoveredDayIndex == bucket.index { hoveredDayIndex = nil }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                    .fill(palette.cardFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                    .strokeBorder(palette.cardStroke, lineWidth: 0.5)
            }
        }
    }

    @ViewBuilder private func tokenCompositionSection(period: ProviderPeriod, accent: Color) -> some View {
        let total = max(Int64(1), period.inputTokens + period.outputTokens + period.cacheReadTokens + period.cacheWriteTokens)
        let cacheDenom = period.inputTokens + period.cacheReadTokens
        let cacheHitPct: Int? = cacheDenom > 0 ? Int((Double(period.cacheReadTokens) * 100.0 / Double(cacheDenom)).rounded()) : nil

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Token breakdown · \(periodLabel)")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(palette.muted)
                Spacer()
                if let cacheHitPct {
                    Text("\(cacheHitPct)% cache hit")
                        .font(.ui(10, .semibold))
                        .foregroundStyle(palette.teal)
                }
            }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let segments: [(Int64, Color)] = [
                    (period.cacheReadTokens, palette.teal),
                    (period.inputTokens, accent),
                    (period.cacheWriteTokens, palette.amber),
                    (period.outputTokens, palette.blue.opacity(0.65))
                ]
                HStack(spacing: 1) {
                    ForEach(segments.indices, id: \.self) { idx in
                        let val = segments[idx].0
                        if val > 0 {
                            Rectangle()
                                .fill(segments[idx].1)
                                .frame(width: max(2, w * CGFloat(Double(val) / Double(total))))
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: palette.dark ? 3 : 1))
            }
            .frame(height: 6)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
                componentTile("Input", period.inputTokens, accent)
                componentTile("Output", period.outputTokens, palette.blue.opacity(0.75))
                componentTile("Cache read", period.cacheReadTokens, palette.teal)
                componentTile("Cache write", period.cacheWriteTokens, palette.amber)
            }
        }
    }

    private func componentTile(_ label: String, _ tokens: Int64, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.ui(11)).foregroundStyle(palette.muted)
            Spacer(minLength: 2)
            Text(KelvinFormat.compact(tokens)).font(.ui(11, .semibold)).monospacedDigit().foregroundStyle(palette.text)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: palette.controlRadius, style: .continuous)
                .fill(palette.cardFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: palette.controlRadius, style: .continuous)
                .strokeBorder(palette.cardStroke, lineWidth: 0.5)
        }
    }

    @ViewBuilder private func rankedSection(title: String, rows: [UsageRow], total: Int64, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.muted)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    let share = KelvinFormat.fraction(Double(row.tokens), Double(total))
                    let shareLabel: String = {
                        if row.tokens <= 0 || total <= 0 { return "0%" }
                        let pct = share * 100
                        return pct < 1 ? "<1%" : "\(Int(pct.rounded()))%"
                    }()
                    VStack(spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(KelvinFormat.compact(row.tokens))
                                .font(.ui(12, .semibold))
                            Text(KelvinFormat.usd(row.cost))
                                .font(.ui(11))
                                .foregroundStyle(palette.muted)
                            Text(shareLabel)
                                .font(.ui(11))
                                .foregroundStyle(palette.muted)
                                .frame(minWidth: 30, alignment: .trailing)
                        }
                        Meter(fraction: share, color: accent)
                    }
                }
            }
        }
    }
}

// MARK: - Floating Side History Popout

struct QuotaSidePopoutView: View {
    @ObservedObject var state: HoverPopoutState
    @Environment(\.colorScheme) private var scheme

    private var palette: Palette { Palette(scheme: scheme) }

    var body: some View {
        let cardRadius: CGFloat = palette.radius
        Group {
            if let accountID = state.accountID,
               let account = state.snapshot.accounts.first(where: { $0.id == accountID }),
               !account.windows.isEmpty {
                let titles = state.snapshot.accountTitles()
                let title = titles[account.id] ?? account.name
                let quota = account.windows.first(where: { $0.id == state.selectedWindowID }) ?? account.windows[0]
                content(account: account, title: title, quota: quota, now: state.now)
            } else {
                Color.clear
            }
        }
        .frame(width: 320, height: 430, alignment: .topLeading)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                .strokeBorder(palette.windowBorder, lineWidth: 0.75)
        }
        .foregroundStyle(palette.text)
        .font(.ui())
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                state.enterSide()
            } else {
                state.leaveSide()
            }
        }
    }

    @ViewBuilder private func content(account: Account, title: String, quota: Quota, now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.heading(18))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !account.plan.isEmpty {
                    Text(account.plan)
                        .font(.ui(12, .medium))
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
            }

            windowTabBar(account: account, selectedID: quota.id)
                .padding(.top, 4)

            Text("\(quota.name) · \(KelvinFormat.remaining(quota.left))")
                .font(.heading(20))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.top, 8)

            SideQuotaPaceChart(quota: quota, updated: account.updated, now: now, palette: palette)
                .id("pace/\(account.id)/\(quota.id)")
                .padding(.top, 6)

            Divider()
                .opacity(0.18)
                .padding(.vertical, 6)

            DailyQuotaUsageChart(quota: quota, now: now, palette: palette)
                .id("daily/\(account.id)/\(quota.id)")

            Spacer(minLength: 4)

            footerLine(account: account, quota: quota, now: now)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func windowTabBar(account: Account, selectedID: String) -> some View {
        let tabRow = HStack(spacing: 2) {
            ForEach(account.windows) { window in
                let active = window.id == selectedID
                Button {
                    withAnimation(.snappy(duration: 0.16, extraBounce: 0)) {
                        state.selectedWindowID = window.id
                    }
                } label: {
                    Text(window.name)
                        .font(.ui(11.5, active ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(active ? palette.text : palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(palette.dark ? Color.white.opacity(0.14) : Color.white)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                palette.dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06),
                                                lineWidth: 0.5
                                            )
                                    }
                                    .shadow(color: Color.black.opacity(palette.dark ? 0.20 : 0.07), radius: 1.2, y: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.dark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        }

        Group {
            if account.windows.count > 3 {
                ScrollView(.horizontal, showsIndicators: false) {
                    tabRow.frame(width: max(288, CGFloat(account.windows.count) * 82))
                }
            } else {
                tabRow
            }
        }
        .frame(height: 28)
    }

    @ViewBuilder private func footerLine(account: Account, quota: Quota, now: Int64) -> some View {
        if quota.reset > 0 {
            let date = Date(timeIntervalSince1970: Double(quota.reset))
            let action = quota.expired(at: now) ? "Reset" : "Resets"
            Text("\(action) \(date.formatted(date: .abbreviated, time: .shortened))")
                .font(.ui(11))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        } else if account.updated > 0 {
            Text("Updated \(KelvinFormat.age(now - account.updated))")
                .font(.ui(11))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
        }
    }
}

private struct SideQuotaPaceChart: View {
    private struct Point: Equatable {
        let x: Double
        let time: Int64
        let left: Double

        func position(in size: CGSize) -> CGPoint {
            CGPoint(x: x * size.width, y: (1 - KelvinFormat.fraction(left, 100)) * size.height)
        }
    }

    private struct StaticChartLayer: View, Equatable {
        let points: [Point]
        let showPace: Bool
        let palette: Palette
        let size: CGSize

        var body: some View {
            ZStack {
                Path { line in
                    for y in [0.0, size.height / 2, size.height] {
                        line.move(to: CGPoint(x: 0, y: y))
                        line.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(palette.muted.opacity(0.22))
                if showPace {
                    Path { line in
                        line.move(to: .zero)
                        line.addLine(to: CGPoint(x: size.width, y: size.height))
                    }
                    .stroke(palette.amber, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                if points.count >= 2 {
                    Path { line in
                        for point in points {
                            let position = point.position(in: size)
                            if line.isEmpty { line.move(to: position) }
                            else { line.addLine(to: position) }
                        }
                    }
                    .stroke(palette.blue, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }

    let palette: Palette
    private let points: [Point]
    private let start: Int64
    private let end: Int64
    private let showPace: Bool
    private let startLabel: String?
    private let endLabel: String?
    @State private var selectedIndex: Int?

    init(quota: Quota, updated: Int64, now: Int64, palette: Palette) {
        self.palette = palette
        let effectiveUpdated = updated > 0 ? updated : now
        let cycle = KelvinFormat.cycle(quota.name)
        let showPace = quota.reset > cycle && cycle > 0 && effectiveUpdated <= quota.reset
        let sorted = quota.samples.sorted { $0.time < $1.time }
        let start = showPace ? quota.reset - cycle : (sorted.first?.time ?? effectiveUpdated)
        let end = showPace ? quota.reset : max(effectiveUpdated, sorted.last?.time ?? effectiveUpdated)
        var data = sorted.filter { $0.time >= start && $0.time <= end }
        if effectiveUpdated > (data.last?.time ?? 0) && effectiveUpdated >= start && effectiveUpdated <= end {
            data.append(Sample(time: effectiveUpdated, left: quota.left))
        }
        let span = max(1, end - start)
        self.points = data.map {
            Point(
                x: KelvinFormat.fraction(Double($0.time - start), Double(span)),
                time: $0.time,
                left: $0.left
            )
        }
        self.start = start
        self.end = end
        self.showPace = showPace
        if start > 0 && start < end {
            let totalSpan = end - start
            self.startLabel = Self.axisDate(start, cycle: totalSpan)
            self.endLabel = Self.axisDate(end, cycle: totalSpan)
        } else {
            self.startLabel = nil
            self.endLabel = nil
        }
    }

    var body: some View {
        let hovered: Point? = selectedIndex.flatMap { points.indices.contains($0) ? points[$0] : nil }
        let activePoint: Point? = hovered ?? points.last

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Remaining over time")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(palette.text)
                Spacer(minLength: 4)
                if let activePoint {
                    Text(Self.stamp(activePoint.time))
                        .font(.ui(11))
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                VStack(alignment: .trailing) {
                    Text("100%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("0%")
                }
                .font(.ui(10))
                .foregroundStyle(palette.muted)
                .frame(width: 30, height: 112, alignment: .trailing)

                GeometryReader { geo in
                    let size = geo.size
                    ZStack {
                        StaticChartLayer(points: points, showPace: showPace, palette: palette, size: size)
                            .equatable()
                        if let activePoint {
                            Circle()
                                .fill(palette.blue)
                                .frame(width: 8, height: 8)
                                .overlay(Circle().stroke(palette.background, lineWidth: 1.5))
                                .position(activePoint.position(in: size))
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        let next: Int?
                        switch phase {
                        case .active(let position):
                            next = nearestIndex(for: KelvinFormat.fraction(position.x, size.width))
                        case .ended:
                            next = nil
                        }
                        if selectedIndex != next {
                            selectedIndex = next
                        }
                    }
                }
                .frame(height: 112)
            }
            .padding(.top, 2)

            HStack {
                if let startLabel, let endLabel {
                    Text(startLabel)
                    Spacer()
                    Text(endLabel)
                }
            }
            .padding(.leading, 36)
            .font(.ui(10))
            .foregroundStyle(palette.muted)
            .frame(height: 13)

            HStack(spacing: 5) {
                Spacer(minLength: 0)
                if let hovered {
                    let actualPct = Int(min(100, max(0, hovered.left)).rounded())
                    Text("Actual \(actualPct)%")
                        .font(.ui(11, .semibold))
                        .foregroundStyle(palette.blue)
                    if showPace {
                        let pacePct = Int((KelvinFormat.pace(hovered.time, start, end) * 100).rounded())
                        Text("·")
                            .font(.ui(11))
                            .foregroundStyle(palette.muted)
                        Text("Even pace \(pacePct)%")
                            .font(.ui(11, .semibold))
                            .foregroundStyle(palette.amber)
                    }
                } else if showPace {
                    Path { line in
                        line.move(to: CGPoint(x: 0, y: 1.5))
                        line.addLine(to: CGPoint(x: 16, y: 1.5))
                    }
                    .stroke(palette.amber, style: StrokeStyle(lineWidth: 2, dash: [4, 2.5]))
                    .frame(width: 16, height: 3)
                    Text("Even pace")
                        .font(.ui(11))
                        .foregroundStyle(palette.muted)
                }
            }
            .frame(height: 15)
        }
    }

    private func nearestIndex(for cursorX: Double) -> Int? {
        guard !points.isEmpty else { return nil }
        var bestIndex = 0
        var bestDistance = abs(points[0].x - cursorX)
        for index in 1..<points.count {
            let distance = abs(points[index].x - cursorX)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func stamp(_ seconds: Int64) -> String {
        CachedDateFormatters.chartStamp.string(from: Date(timeIntervalSince1970: Double(seconds)))
    }

    private static func axisDate(_ seconds: Int64, cycle: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(seconds))
        return cycle <= 86400
            ? CachedDateFormatters.shortTime.string(from: date)
            : CachedDateFormatters.shortMonthDay.string(from: date)
    }
}

private struct DailyQuotaUsageChart: View {
    private struct DayBar: Identifiable {
        let index: Int
        let key: String
        let shortLabel: String
        let isToday: Bool
        let used: Double
        var id: Int { index }
    }

    let quota: Quota
    let now: Int64
    let palette: Palette

    @State private var hoveredIndex: Int? = nil

    private var bars: [DayBar] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date(timeIntervalSince1970: Double(now)))
        var byDay: [String: Double] = [:]
        if let usage = quota.dailyUsage {
            for item in usage {
                let clamped = item.used.isFinite ? max(0, item.used) : 0
                byDay[item.day, default: 0] += clamped
            }
        }
        var result: [DayBar] = []
        result.reserveCapacity(14)
        for offset in -13...0 {
            let index = offset + 13
            let date = cal.date(byAdding: .day, value: offset, to: todayStart) ?? todayStart
            let key = CachedDateFormatters.dayKey(from: date, calendar: cal)
            let shortLabel = CachedDateFormatters.shortMonthDay.string(from: date)
            let isToday = offset == 0
            let used: Double
            if let reported = byDay[key] {
                used = reported
            } else if isToday, !quota.expired(at: now), quota.left.isFinite {
                used = max(0, 100 - quota.left)
            } else {
                used = 0
            }
            result.append(DayBar(index: index, key: key, shortLabel: shortLabel, isToday: isToday, used: used))
        }
        return result
    }

    var body: some View {
        let items = bars
        let maxUsed = max(100.0, items.map(\.used).max() ?? 0)
        let activeBar = hoveredIndex.flatMap { items.indices.contains($0) ? items[$0] : nil } ?? items.last

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Daily quota usage")
                    .font(.ui(12, .semibold))
                    .foregroundStyle(palette.text)
                Spacer(minLength: 4)
                Text("Last 14 days")
                    .font(.ui(11))
                    .foregroundStyle(palette.muted)
            }

            HStack(alignment: .bottom, spacing: 4) {
                ForEach(items) { bar in
                    let isHovered = hoveredIndex == bar.index
                    let dimmed = hoveredIndex != nil && !isHovered
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if bar.used > 0 {
                            let h = max(3, CGFloat(bar.used / maxUsed) * 52)
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(palette.blue.opacity(dimmed ? 0.45 : 1.0))
                                .frame(height: h)
                        } else {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(palette.muted.opacity(isHovered ? 0.55 : 0.25))
                                .frame(height: 3)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            hoveredIndex = bar.index
                        } else if hoveredIndex == bar.index {
                            hoveredIndex = nil
                        }
                    }
                }
            }
            .padding(.top, 2)

            HStack {
                if let first = items.first, let last = items.last {
                    Text(first.shortLabel)
                    Spacer()
                    Text(last.shortLabel)
                }
            }
            .font(.ui(10))
            .foregroundStyle(palette.muted)
            .frame(height: 13)

            if let activeBar {
                let pct = Int(activeBar.used.rounded())
                let prefix = activeBar.isToday ? "Today" : activeBar.shortLabel
                HStack(spacing: 4) {
                    Text(prefix)
                        .foregroundStyle(palette.muted)
                    Text("·")
                        .foregroundStyle(palette.muted)
                    Text("\(pct)%")
                        .foregroundStyle(palette.text)
                }
                .font(.ui(11, .semibold))
                .frame(height: 15)
            }
        }
    }
}

// MARK: - Trends View

private struct TrendBucket: Identifiable {
    let index: Int
    let key: String
    let axisLabel: String
    let detailLabel: String
    let tokens: Int64
    let cost: Double
    var id: Int { index }
}

private enum TrendSeriesBuilder {
    static func dailyBuckets(history: TrendHistory, count: Int, now: Int64) -> [TrendBucket] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date(timeIntervalSince1970: Double(now)))
        var byDay: [String: (tokens: Int64, cost: Double)] = [:]
        for item in history.daily {
            let prev = byDay[item.day] ?? (0, 0)
            byDay[item.day] = (prev.tokens + max(0, item.tokens), prev.cost + max(0, item.cost))
        }

        var buckets: [TrendBucket] = []
        buckets.reserveCapacity(count)
        var matchedAny = false
        for offset in -(count - 1)...0 {
            let idx = offset + (count - 1)
            let date = cal.date(byAdding: .day, value: offset, to: todayStart) ?? todayStart
            let key = CachedDateFormatters.dayKey(from: date, calendar: cal)
            let entry = byDay[key]
            if entry != nil { matchedAny = true }
            let axisLabel = CachedDateFormatters.shortMonthDay.string(from: date)
            let detailLabel = offset == 0 ? "Today" : CachedDateFormatters.mediumMonthDay.string(from: date)
            buckets.append(TrendBucket(
                index: idx,
                key: key,
                axisLabel: axisLabel,
                detailLabel: detailLabel,
                tokens: entry?.tokens ?? 0,
                cost: entry?.cost ?? 0
            ))
        }

        if !matchedAny && !history.daily.isEmpty {
            let slice = Array(history.daily.suffix(count))
            return slice.enumerated().map { idx, point in
                TrendBucket(
                    index: idx,
                    key: point.day,
                    axisLabel: shortDayFallback(point.day),
                    detailLabel: point.day,
                    tokens: max(0, point.tokens),
                    cost: max(0, point.cost)
                )
            }
        }
        return buckets
    }

    static func monthlyBuckets(history: TrendHistory, now: Int64) -> [TrendBucket] {
        let cal = Calendar.current
        let nowDate = Date(timeIntervalSince1970: Double(now))
        let comps = cal.dateComponents([.year, .month], from: nowDate)
        let currentMonthStart = cal.date(from: comps) ?? nowDate

        var byMonth: [String: (tokens: Int64, cost: Double)] = [:]
        for item in history.monthly {
            let key = String(item.day.prefix(7))
            let prev = byMonth[key] ?? (0, 0)
            byMonth[key] = (prev.tokens + max(0, item.tokens), prev.cost + max(0, item.cost))
        }

        var buckets: [TrendBucket] = []
        buckets.reserveCapacity(12)
        var matchedAny = false
        for offset in -11...0 {
            let idx = offset + 11
            let date = cal.date(byAdding: .month, value: offset, to: currentMonthStart) ?? currentMonthStart
            let key = CachedDateFormatters.monthKey(from: date, calendar: cal)
            let entry = byMonth[key]
            if entry != nil { matchedAny = true }
            let axisLabel = CachedDateFormatters.monthAbbr.string(from: date)
            let detailLabel = CachedDateFormatters.monthYear.string(from: date)
            buckets.append(TrendBucket(
                index: idx,
                key: key,
                axisLabel: axisLabel,
                detailLabel: detailLabel,
                tokens: entry?.tokens ?? 0,
                cost: entry?.cost ?? 0
            ))
        }

        if !matchedAny && !history.monthly.isEmpty {
            let slice = Array(history.monthly.suffix(12))
            return slice.enumerated().map { idx, point in
                TrendBucket(
                    index: idx,
                    key: point.day,
                    axisLabel: String(point.day.suffix(2)),
                    detailLabel: point.day,
                    tokens: max(0, point.tokens),
                    cost: max(0, point.cost)
                )
            }
        }
        return buckets
    }

    private static func shortDayFallback(_ day: String) -> String {
        let parts = day.split(separator: "-")
        if parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) {
            return "\(m)/\(d)"
        }
        return day
    }
}

private struct TrendsView: View {
    private enum Metric: String, CaseIterable {
        case tokens = "Tokens"
        case cost = "Cost"
    }

    private enum RangeOption: String, CaseIterable {
        case days7 = "7D"
        case days14 = "14D"
        case days30 = "30D"
        case months12 = "12M"
    }

    let history: TrendHistory?
    let updated: Int64
    let now: Int64
    let palette: Palette

    @State private var metric: Metric = .tokens
    @State private var range: RangeOption = .days14
    @State private var hoveredIndex: Int? = nil

    var body: some View {
        if let history {
            let buckets = makeBuckets(history: history)
            let totalTokens = buckets.reduce(Int64(0)) { $0 + $1.tokens }
            let totalCost = buckets.reduce(0.0) { $0 + $1.cost }
            let activeBuckets = buckets.filter { metric == .tokens ? $0.tokens > 0 : $0.cost > 0 }
            let activeCount = max(1, activeBuckets.count)
            let avgTokens = totalTokens / Int64(activeCount)
            let avgCost = totalCost / Double(activeCount)
            let peakBucket = buckets.max { value(of: $0) < value(of: $1) }
            let maxValue = max(0.0001, buckets.map { value(of: $0) }.max() ?? 0)
            let barColor = metric == .tokens ? palette.blue : palette.teal
            let activeBucket = hoveredIndex.flatMap { buckets.indices.contains($0) ? buckets[$0] : nil }
                ?? buckets.last(where: { $0.tokens > 0 || $0.cost > 0 })
                ?? buckets.last

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    segmented(Metric.allCases, selected: metric) { metric = $0 }
                    Spacer(minLength: 4)
                    segmented(RangeOption.allCases, selected: range) {
                        range = $0
                        hoveredIndex = nil
                    }
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    kpiCard(label: "Active days", value: "\(history.activeDays)")
                    kpiCard(
                        label: "Total",
                        value: metric == .tokens ? KelvinFormat.compact(totalTokens) : KelvinFormat.usd(totalCost)
                    )
                    kpiCard(
                        label: range == .months12 ? "Avg / month" : "Avg / active day",
                        value: activeBuckets.isEmpty
                            ? "—"
                            : (metric == .tokens ? KelvinFormat.compact(avgTokens) : KelvinFormat.usd(avgCost))
                    )
                    kpiCard(
                        label: peakBucket.map { "Peak · \($0.axisLabel)" } ?? "Peak",
                        value: peakBucket.map {
                            metric == .tokens ? KelvinFormat.compact($0.tokens) : KelvinFormat.usd($0.cost)
                        } ?? "—"
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(metric == .tokens ? "Tokens" : "Cost")
                            .font(.ui(12, .semibold))
                            .foregroundStyle(palette.text)
                        Spacer()
                        let peakText = metric == .tokens
                            ? KelvinFormat.compact(peakBucket?.tokens ?? 0)
                            : KelvinFormat.usd(peakBucket?.cost ?? 0)
                        Text("Peak \(peakText)")
                            .font(.ui(10))
                            .foregroundStyle(palette.muted)
                    }

                    ZStack(alignment: .bottom) {
                        VStack {
                            palette.muted.opacity(0.16).frame(height: 1)
                            Spacer()
                            palette.muted.opacity(0.12).frame(height: 1)
                            Spacer()
                            palette.muted.opacity(0.20).frame(height: 1)
                        }
                        .frame(height: 120)

                        HStack(alignment: .bottom, spacing: range == .days30 ? 2 : 4) {
                            ForEach(buckets) { bucket in
                                let val = value(of: bucket)
                                let isHovered = hoveredIndex == bucket.index
                                let dimmed = hoveredIndex != nil && !isHovered
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    if val > 0 {
                                        let h = max(3, CGFloat(val / maxValue) * 116)
                                        RoundedRectangle(cornerRadius: range == .days30 ? 1 : 2)
                                            .fill(barColor.opacity(dimmed ? 0.42 : 1.0))
                                            .frame(height: h)
                                    } else {
                                        RoundedRectangle(cornerRadius: 1)
                                            .fill(palette.muted.opacity(isHovered ? 0.55 : 0.24))
                                            .frame(height: 2)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 120, alignment: .bottom)
                                .background {
                                    if isHovered {
                                        RoundedRectangle(cornerRadius: 2)
                                            .fill(barColor.opacity(0.10))
                                    }
                                }
                                .contentShape(Rectangle())
                                .onHover { inside in
                                    if inside {
                                        hoveredIndex = bucket.index
                                    } else if hoveredIndex == bucket.index {
                                        hoveredIndex = nil
                                    }
                                }
                            }
                        }
                        .frame(height: 120)
                    }

                    HStack {
                        if let first = buckets.first, let last = buckets.last {
                            Text(first.axisLabel)
                            Spacer()
                            if buckets.count >= 5 {
                                Text(buckets[buckets.count / 2].axisLabel)
                                Spacer()
                            }
                            Text(last.axisLabel)
                        }
                    }
                    .font(.ui(10))
                    .foregroundStyle(palette.muted)

                    HStack(spacing: 6) {
                        if let activeBucket {
                            Text(activeBucket.detailLabel)
                                .font(.ui(11, .semibold))
                                .foregroundStyle(palette.text)
                            Spacer(minLength: 4)
                            Text("\(KelvinFormat.compact(activeBucket.tokens)) tokens")
                                .font(.ui(11, .semibold))
                                .foregroundStyle(palette.blue)
                            Text("·")
                                .font(.ui(11))
                                .foregroundStyle(palette.muted)
                            Text(KelvinFormat.usd(activeBucket.cost))
                                .font(.ui(11, .semibold))
                                .foregroundStyle(palette.teal)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background {
                        RoundedRectangle(cornerRadius: palette.dark ? 7 : 4)
                            .fill(palette.dark ? Color.white.opacity(0.045) : Color.black.opacity(0.035))
                    }
                }
            }
        } else {
            VStack(spacing: 6) {
                Text(updated == 0 ? "Waiting for usage history" : "No trend history yet")
                    .font(.ui(13, .semibold))
                    .foregroundStyle(palette.muted)
                Text("Daily and monthly usage trends appear after history syncs.")
                    .font(.ui(11))
                    .foregroundStyle(palette.muted.opacity(0.85))
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 36)
            .frame(maxWidth: .infinity)
        }
    }

    private func makeBuckets(history: TrendHistory) -> [TrendBucket] {
        switch range {
        case .days7:
            return TrendSeriesBuilder.dailyBuckets(history: history, count: 7, now: now)
        case .days14:
            return TrendSeriesBuilder.dailyBuckets(history: history, count: 14, now: now)
        case .days30:
            return TrendSeriesBuilder.dailyBuckets(history: history, count: 30, now: now)
        case .months12:
            return TrendSeriesBuilder.monthlyBuckets(history: history, now: now)
        }
    }

    private func value(of bucket: TrendBucket) -> Double {
        metric == .tokens ? Double(bucket.tokens) : bucket.cost
    }

    private func segmented<T: RawRepresentable & Hashable>(_ options: [T], selected: T, choose: @escaping (T) -> Void) -> some View where T.RawValue == String {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let active = option == selected
                Button {
                    withAnimation(.snappy(duration: 0.16, extraBounce: 0)) {
                        choose(option)
                    }
                } label: {
                    Text(option.rawValue)
                        .font(.ui(11, active ? .semibold : .medium))
                        .foregroundStyle(active ? palette.text : palette.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(palette.dark ? Color.white.opacity(0.14) : Color.white)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                palette.dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06),
                                                lineWidth: 0.5
                                            )
                                    }
                                    .shadow(color: Color.black.opacity(palette.dark ? 0.20 : 0.07), radius: 1.2, y: 0.5)
                            }
                        }
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.dark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        }
    }

    private func kpiCard(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ui(10, .semibold))
                .foregroundStyle(palette.muted)
                .lineLimit(1)
            Text(value)
                .font(.ui(14, .semibold))
                .monospacedDigit()
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .fill(palette.cardFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
                .strokeBorder(palette.cardStroke, lineWidth: 0.5)
        }
    }
}

// MARK: - Desktop Widget

struct KelvinWidget: View {
    let snapshot: Snapshot
    let now: Int64
    @Environment(\.colorScheme) private var scheme
    private var palette: Palette { Palette(scheme: scheme) }

    private struct Reading {
        let name: String
        let value: String
        let fraction: Double?
        let pace: Double?
        let color: Color
    }

    private func readings(now: Int64) -> [Reading] {
        // Keep each account represented before filling spare rows with its other limits.
        let titles = snapshot.accountTitles()
        let groups: [[Reading]] = snapshot.accounts.map { account in
            let title = titles[account.id] ?? account.name
            let color = palette.category(account.name)
            var rows = account.windows.filter { !$0.expired(at: now) }.map { quota in
                Reading(name: "\(title) · \(quota.name)", value: KelvinFormat.remaining(quota.left),
                        fraction: KelvinFormat.fraction(quota.left, 100), pace: quota.pace(at: now), color: color)
            }
            if let amount = account.displayBalance {
                rows.append(Reading(name: "\(title) · Balance", value: amount, fraction: nil, pace: nil, color: color))
            }
            return rows
        }
        var result: [Reading] = []
        for index in 0..<3 {
            for group in groups where group.indices.contains(index) {
                result.append(group[index])
                if result.count == 3 { return result }
            }
        }
        if result.isEmpty, let period = snapshot.periods.first {
            return period.tools.prefix(3).map { row in
                Reading(name: row.name, value: KelvinFormat.compact(row.tokens),
                        fraction: KelvinFormat.fraction(Double(row.tokens), Double(period.tokens)),
                        pace: nil, color: palette.category(row.name))
            }
        }
        return result
    }

    var body: some View {
        let rows = readings(now: now)
        let timestamp = Date(timeIntervalSince1970: Double(snapshot.updated))
        let nowDate = Date(timeIntervalSince1970: Double(now))
        let day = snapshot.updated > 0 && !Calendar.current.isDate(timestamp, inSameDayAs: nowDate)
            ? timestamp.formatted(.dateTime.month().day()) : "Today"
        let hasIssue = !["Synced", "Local", "Updating", "Connecting"].contains(snapshot.status)
        let groupedTokens = snapshot.periods.first.map { KelvinFormat.grouped($0.tokens) }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(day)
                if !rows.isEmpty && hasIssue {
                    Text("· \(snapshot.status)").foregroundStyle(palette.amber).lineLimit(1)
                }
                Spacer()
                if let period = snapshot.periods.first { Text(KelvinFormat.usd(period.cost)).monospacedDigit() }
            }
            .font(.ui(12, .semibold)).foregroundStyle(palette.muted)
            Text(groupedTokens ?? "—")
                .font(.ui(28, .semibold))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
                .accessibilityLabel("Tokens · \(day)")
                .accessibilityValue(groupedTokens ?? "Unavailable")
            Spacer(minLength: 5)
            if rows.isEmpty {
                Text(snapshot.status).font(.ui()).foregroundStyle(palette.muted)
            }
            VStack(spacing: 8) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(spacing: 4) {
                        HStack {
                            Text(row.name).lineLimit(1)
                            Spacer()
                            Text(row.value).font(.ui(12, .bold)).monospacedDigit().lineLimit(1).layoutPriority(1)
                        }
                        if let fraction = row.fraction {
                            Meter(fraction: fraction, color: row.color, pace: row.pace)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.ui(12))
        }
        .foregroundStyle(palette.text)
        .padding(.vertical, 13).padding(.horizontal, 16)
        .frame(width: 324, height: 184)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.windowBorder, lineWidth: 0.75)
        }
    }
}
