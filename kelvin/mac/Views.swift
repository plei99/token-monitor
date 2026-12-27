import AppKit
import SwiftUI

private struct Palette: Equatable {
    let scheme: ColorScheme
    var dark: Bool { scheme == .dark }
    var radius: CGFloat { dark ? 14 : 0 }
    var text: Color { dark ? Color(rgb: 0xe7ecf4) : Color(rgb: 0x0e1826) }
    var muted: Color { dark ? Color(rgb: 0xa4b6ce) : Color(rgb: 0x50627b) }
    var blue: Color { dark ? Color(rgb: 0x86b0ff) : Color(rgb: 0x0655e6) }
    var amber: Color { dark ? Color(rgb: 0xfbc959) : Color(rgb: 0x974400) }
    var background: LinearGradient {
        let colors = dark ? [Color(rgb: 0x131f2e), Color(rgb: 0x0b121b)] : [Color(rgb: 0xf9fbfe)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func category(_ name: String) -> Color {
        switch name.lowercased() {
        case "codex", "openai": return dark ? Color(rgb: 0x64d9ec) : Color(rgb: 0x007e9e)
        case "opencode", "kimi", "deepseek harness": return dark ? Color(rgb: 0xc4a4ff) : Color(rgb: 0x713bc3)
        case "antigravity", "gemini", "hermes", "hermes agent": return dark ? Color(rgb: 0x72dfba) : Color(rgb: 0x007358)
        default: return blue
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
        _ = ui(11)
        _ = ui(12)
        _ = ui(12, .semibold)
        _ = ui(12, .bold)
        _ = ui(13)
        _ = ui(13, .semibold)
        _ = ui(13, .bold)
        _ = ui(28, .semibold)
        _ = ui(36, .semibold)
        _ = heading(16)
        _ = heading(19)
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
            Rectangle()
                .fill(color.opacity(0.15))
                .overlay(alignment: .leading) {
                    if clamped > 0 {
                        Rectangle()
                            .fill(color)
                            .scaleEffect(x: clamped, y: 1, anchor: .leading)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: scheme == .dark ? 2.5 : 0))
            if let pace, pace.isFinite, pace > 0, pace < 1 {
                PaceTick(fraction: pace)
                    .stroke(backing, lineWidth: 1.5)
                PaceTick(fraction: pace)
                    .fill(paceColor)
            }
        }
        .frame(height: 5)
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
}

private extension Quota {
    func expired(at now: Int64) -> Bool { reset > 0 && reset <= now }

    func pace(at now: Int64) -> Double? {
        let cycle = KelvinFormat.cycle(name)
        guard cycle > 0, reset > now, reset > cycle else { return nil }
        return KelvinFormat.pace(now, reset - cycle, reset)
    }
}

private struct HistorySelection {
    let accountID: String
    let windowID: String
}

struct KelvinPanel: View {
    let snapshot: Snapshot
    let now: Int64
    @ObservedObject var preferences: PreferencesStore
    var isPopout: Bool = false
    let refresh: () -> Void
    var onPopOut: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var periodIndex = 0
    @State private var tab = 0
    @State private var detail: HistorySelection?
    @State private var hoveringDot = false
    private var palette: Palette { Palette(scheme: scheme) }
    private var period: Period? {
        snapshot.periods.indices.contains(periodIndex) ? snapshot.periods[periodIndex] : nil
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 0) {
            if preferences.showingSettings {
                settingsView(now: now)
            } else if let detail,
                      let account = snapshot.accounts.first(where: { $0.id == detail.accountID }),
                      let quota = account.windows.first(where: { $0.id == detail.windowID }) {
                let titles = snapshot.accountTitles()
                history(account, title: titles[account.id] ?? account.name, quota, now: now)
            } else {
                overview(now: now)
            }
            footer(now: now)
        }
        .foregroundStyle(palette.text)
        .font(.ui())
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, isPopout ? 32 : 12)
        .padding(.bottom, 12)

        if isPopout {
            content
                .frame(minWidth: 340, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
                .background(palette.background)
        } else {
            content
                .frame(width: 360, height: 590)
                .background(palette.background)
                .clipShape(RoundedRectangle(cornerRadius: palette.radius))
        }
    }

    private func tabs(_ labels: [String], selected: Int, choose: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(labels.indices, id: \.self) { index in
                let active = selected == index
                Button {
                    choose(index)
                } label: {
                    Text(labels[index]).font(.ui(12, .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(active ? palette.blue : palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .overlay(alignment: .bottom) {
                            if active { palette.blue.frame(height: 2) }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private func overview(now: Int64) -> some View {
        HStack {
            brandMark
            Spacer()
            tabs(["Day", "Month", "All time"], selected: periodIndex) { periodIndex = $0 }
                .frame(width: 175)
        }
        HStack {
            Text("Total tokens")
            Spacer()
            if let period { Text(KelvinFormat.usd(period.cost)) }
        }
        .font(.ui(13, .semibold)).foregroundStyle(palette.muted)
        .padding(.top, 16)
        Text(period.map { KelvinFormat.grouped($0.tokens) } ?? "—")
            .font(.ui(36, .semibold))
            .lineLimit(1).minimumScaleFactor(0.55)
            .padding(.top, 1).padding(.bottom, 12)
        tabs(["Limits", "Tools", "Devices"], selected: tab) { tab = $0 }
            .background(alignment: .bottom) { palette.muted.opacity(0.2).frame(height: 1) }

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("top")
                    VStack(alignment: .leading, spacing: 14) {
                        if tab == 0 {
                            if snapshot.accounts.isEmpty {
                                empty("No available limits")
                            }
                            let titles = snapshot.accountTitles()
                            ForEach(snapshot.accounts) { account in
                                accountSection(account, title: titles[account.id] ?? account.name, now: now)
                            }
                        } else if let period {
                            let rows = tab == 1 ? period.tools : period.devices
                            if rows.isEmpty { empty("No usage in this period") }
                            ForEach(rows) { row in
                                usageRow(row, total: period.tokens)
                            }
                        } else {
                            empty("Waiting for usage")
                        }
                    }
                    .padding(.vertical, 14)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: periodIndex) { _, _ in
                proxy.scrollTo("top", anchor: .top)
            }
            .onChange(of: tab) { _, _ in
                proxy.scrollTo("top", anchor: .top)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(title).font(.heading(16)).foregroundStyle(palette.text).layoutPriority(1)
                if !account.plan.isEmpty { Text(account.plan) }
                Spacer(minLength: 0)
                if account.updated > 0 {
                    Text(KelvinFormat.age(now - account.updated))
                }
            }
            .font(.ui(11)).lineLimit(1)
            .foregroundStyle(palette.muted)
            if let amount = account.displayBalance {
                HStack {
                    Text("Balance")
                    Spacer()
                    Text(amount).font(.ui(13, .bold))
                }
                .accessibilityElement(children: .combine)
            } else if account.windows.isEmpty {
                Text("No quota reported").foregroundStyle(palette.muted)
            }
            ForEach(account.windows) { quota in
                let pace = quota.expired(at: now) ? nil : quota.pace(at: now)
                Button {
                    detail = HistorySelection(accountID: account.id, windowID: quota.id)
                } label: {
                    VStack(spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(quota.name).lineLimit(1)
                            Spacer(minLength: 0)
                            if quota.reset > now {
                                Text("Reset \(KelvinFormat.reset(quota.reset - now))")
                                    .font(.ui(11)).foregroundStyle(palette.muted)
                            }
                            if quota.expired(at: now) {
                                Text("Awaiting update").font(.ui(11)).foregroundStyle(palette.muted)
                            } else {
                                Text(KelvinFormat.remaining(quota.left)).font(.ui(13, .bold))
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
        .padding(scheme == .dark ? 12 : 0)
        .background { if scheme == .dark { RoundedRectangle(cornerRadius: 11).fill(.white.opacity(0.042)) } }
    }

    private func usageRow(_ row: UsageRow, total: Int64) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(KelvinFormat.compact(row.tokens)).font(.ui(13, .semibold))
                Text(KelvinFormat.usd(row.cost)).font(.ui(12))
                    .foregroundStyle(palette.muted).frame(minWidth: 65, alignment: .trailing)
            }
            Meter(fraction: KelvinFormat.fraction(Double(row.tokens), Double(total)), color: palette.category(row.name))
        }
        .accessibilityElement(children: .combine)
        .help("\(row.name) · \(KelvinFormat.grouped(row.tokens)) tokens")
    }

    private func quotaHelp(_ quota: Quota, pace: Double?) -> String {
        guard let pace else { return "Show \(quota.name) history" }
        let pacePct = Int((pace * 100).rounded())
        let delta = Int((quota.left - pace * 100).rounded())
        let status = delta >= 0 ? "+\(delta)% ahead" : "\(delta)% behind"
        return "\(quota.name) · Even pace \(pacePct)% (\(status)) · Click for history"
    }

    private func footer(now: Int64) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Text(snapshot.status).lineLimit(1)
                if snapshot.updated > 0 {
                    Text("· \(KelvinFormat.age(now - snapshot.updated))").lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(preferences.showingSettings ? "Done" : "Settings") {
                if preferences.showingSettings {
                    preferences.showingSettings = false
                } else {
                    detail = nil
                    preferences.refreshRuntimeInfo()
                    preferences.showingSettings = true
                }
            }
            .font(.ui(12, .semibold))
            .foregroundStyle(preferences.showingSettings ? palette.blue : palette.muted)
            .help("Settings (⌘,)")

            Button("Refresh", action: refresh)
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.blue)
                .disabled(snapshot.status == "Updating")
                .help("Refresh usage and quotas (⌘R)")
        }
        .font(.ui(12)).foregroundStyle(palette.muted)
        .frame(height: 24)
        .padding(.top, 8)
    }

    @ViewBuilder private func settingsView(now: Int64) -> some View {
        let preview = MenuBarRenderer.content(for: snapshot, mode: preferences.menuBarMode, now: now)
        HStack {
            Button("Back") { preferences.showingSettings = false }
                .foregroundStyle(palette.blue)
            Spacer()
            Text("Settings").font(.heading(16))
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.muted)
        }
        .frame(height: 32)
        .background(alignment: .bottom) { palette.muted.opacity(0.2).frame(height: 1) }

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Menu bar display").font(.ui(12, .semibold)).foregroundStyle(palette.muted)
                        Spacer()
                        menuBarPreviewBadge(preview)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(MenuBarMode.Group.allCases, id: \.self) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.rawValue)
                                    .font(.ui(11, .semibold))
                                    .foregroundStyle(palette.muted)
                                    .padding(.top, 2)
                                ForEach(MenuBarMode.allCases.filter { $0.group == group }) { mode in
                                    let active = preferences.menuBarMode == mode
                                    Button {
                                        preferences.setMenuBarMode(mode)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Circle()
                                                .fill(active ? palette.blue : palette.muted.opacity(0.28))
                                                .frame(width: 6, height: 6)
                                            Text(mode.title)
                                                .font(.ui(12, active ? .semibold : .medium))
                                                .foregroundStyle(active ? palette.text : palette.muted)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                            if active {
                                                Text("Active")
                                                    .font(.ui(10, .semibold))
                                                    .foregroundStyle(palette.blue)
                                            }
                                        }
                                        .padding(.vertical, 4)
                                        .padding(.horizontal, 6)
                                        .background {
                                            if active {
                                                RoundedRectangle(cornerRadius: scheme == .dark ? 6 : 0)
                                                    .fill(palette.blue.opacity(scheme == .dark ? 0.14 : 0.08))
                                            }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                }
                            }
                        }
                    }
                    .padding(scheme == .dark ? 10 : 8)
                    .background {
                        RoundedRectangle(cornerRadius: scheme == .dark ? 10 : 0)
                            .fill(scheme == .dark ? Color.white.opacity(0.042) : Color.black.opacity(0.03))
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("App & window").font(.ui(12, .semibold)).foregroundStyle(palette.muted)
                    VStack(spacing: 0) {
                        settingsToggleRow(
                            title: "Desktop widget",
                            detail: preferences.desktopWidgetVisible ? "Visible" : "Hidden",
                            active: preferences.desktopWidgetVisible
                        ) {
                            let next = !preferences.desktopWidgetVisible
                            preferences.desktopWidgetVisible = next
                            preferences.onDesktopWidgetToggled?(next)
                        }
                        Divider().opacity(0.18)
                        let loginLabel = preferences.loginStatus == .enabled ? "Enabled"
                            : preferences.loginStatus == .requiresApproval ? "Approve…" : "Off"
                        settingsToggleRow(
                            title: "Open at login",
                            detail: loginLabel,
                            active: preferences.loginStatus == .enabled
                        ) {
                            preferences.onLoginToggled?()
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background {
                        RoundedRectangle(cornerRadius: scheme == .dark ? 10 : 0)
                            .fill(scheme == .dark ? Color.white.opacity(0.042) : Color.black.opacity(0.03))
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Sync & configuration").font(.ui(12, .semibold)).foregroundStyle(palette.muted)
                        Spacer()
                        Button("Open settings.json") {
                            preferences.openSettingsFile()
                        }
                        .font(.ui(11, .semibold))
                        .foregroundStyle(palette.blue)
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
                    .padding(10)
                    .background {
                        RoundedRectangle(cornerRadius: scheme == .dark ? 10 : 0)
                            .fill(scheme == .dark ? Color.white.opacity(0.042) : Color.black.opacity(0.03))
                    }
                }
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
            RoundedRectangle(cornerRadius: scheme == .dark ? 6 : 0)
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

    @ViewBuilder private func history(_ account: Account, title: String, _ quota: Quota, now: Int64) -> some View {
        HStack {
            Button("Back") { detail = nil }.foregroundStyle(palette.blue)
            Spacer()
            Text(account.plan).foregroundStyle(palette.muted).lineLimit(1)
        }
        .frame(height: 32)
        Text(title).font(.heading(22)).lineLimit(1)
            .padding(.top, 12).padding(.bottom, 8)
        ScrollView(.horizontal) {
            tabs(account.windows.map(\.name), selected: account.windows.firstIndex { $0.id == quota.id } ?? 0) {
                detail = HistorySelection(accountID: account.id, windowID: account.windows[$0].id)
            }
            .frame(width: max(328, CGFloat(account.windows.count) * 84))
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 32)
        .background(alignment: .bottom) { palette.muted.opacity(0.2).frame(height: 1) }

        HStack(alignment: .firstTextBaseline) {
            Text(KelvinFormat.remaining(quota.left)).font(.heading(24))
            Spacer()
            if quota.expired(at: now) {
                Text("Last reading").foregroundStyle(palette.muted)
            } else if quota.reset > now {
                Text("Reset \(KelvinFormat.reset(quota.reset - now))").foregroundStyle(palette.muted)
            }
        }
        .padding(.top, 24)
        QuotaChart(quota: quota, updated: account.updated, palette: palette)
            .id("\(account.id)/\(quota.id)")
            .padding(.top, 24)
        Spacer()
        if quota.reset > 0 {
            let date = Date(timeIntervalSince1970: Double(quota.reset))
            let action = quota.expired(at: now) ? "Reset" : "Resets"
            Text("\(action) \(date.formatted(date: .abbreviated, time: .shortened))")
                .foregroundStyle(palette.muted)
                .font(.ui(12))
                .padding(.bottom, 16)
        }
    }
}

private struct QuotaChart: View {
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
                .stroke(palette.muted.opacity(0.24))
                if showPace {
                    Path { line in
                        line.move(to: .zero)
                        line.addLine(to: CGPoint(x: size.width, y: size.height))
                    }
                    .stroke(palette.amber, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                Path { line in
                    for point in points {
                        let position = point.position(in: size)
                        if line.isEmpty { line.move(to: position) }
                        else { line.addLine(to: position) }
                    }
                }
                .stroke(palette.blue, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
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

    init(quota: Quota, updated: Int64, palette: Palette) {
        self.palette = palette
        let cycle = KelvinFormat.cycle(quota.name)
        let showPace = quota.reset > cycle && cycle > 0 && updated <= quota.reset
        let sorted = quota.samples.sorted { $0.time < $1.time }
        let start = showPace ? quota.reset - cycle : sorted.first?.time ?? updated
        let end = showPace ? quota.reset : max(updated, sorted.last?.time ?? updated)
        var data = sorted.filter { $0.time >= start && $0.time <= end }
        if updated > (data.last?.time ?? 0) && updated >= start && updated <= end {
            data.append(Sample(time: updated, left: quota.left))
        }
        self.points = data.map {
            Point(x: KelvinFormat.fraction(Double($0.time - start), Double(end - start)),
                  time: $0.time, left: $0.left)
        }
        self.start = start
        self.end = end
        self.showPace = showPace
        if start > 0 && start < end {
            let span = end - start
            self.startLabel = Self.axisDate(start, cycle: span)
            self.endLabel = Self.axisDate(end, cycle: span)
        } else {
            self.startLabel = nil
            self.endLabel = nil
        }
    }

    var body: some View {
        let selected: Point? = selectedIndex.flatMap {
            points.indices.contains($0) ? points[$0] : nil
        } ?? points.last

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Remaining over time").font(.ui(13, .semibold))
                Spacer()
                if let selected {
                    Text(Self.stamp(selected.time)).foregroundStyle(palette.muted).font(.ui(12))
                }
            }
            if showPace {
                HStack(spacing: 12) {
                    HStack(spacing: 5) {
                        Rectangle().fill(palette.blue).frame(width: 12, height: 2.5)
                        Text("Actual")
                    }
                    HStack(spacing: 5) {
                        Path { line in
                            line.move(to: CGPoint(x: 0, y: 1.5))
                            line.addLine(to: CGPoint(x: 14, y: 1.5))
                        }
                        .stroke(palette.amber, style: StrokeStyle(lineWidth: 2, dash: [4, 2.5]))
                        .frame(width: 14, height: 3)
                        Text("Even pace")
                    }
                    Spacer()
                }
                .font(.ui(11)).foregroundStyle(palette.muted)
            }
            HStack(spacing: 8) {
                VStack(alignment: .trailing) {
                    Text("100%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("0%")
                }
                .font(.ui(11)).foregroundStyle(palette.muted)
                .frame(width: 34, height: 174, alignment: .trailing)
                GeometryReader { geo in
                    let size = geo.size
                    ZStack {
                        StaticChartLayer(points: points, showPace: showPace, palette: palette, size: size)
                            .equatable()
                        if let selected {
                            Circle().fill(palette.blue).frame(width: 8, height: 8)
                                .overlay(Circle().stroke(palette.background, lineWidth: 1.5))
                                .position(selected.position(in: size))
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
                .frame(height: 160)
            }
            HStack {
                if let startLabel, let endLabel {
                    Text(startLabel)
                    Spacer()
                    Text(endLabel)
                }
            }
            .padding(.leading, 42)
            .font(.ui(11)).foregroundStyle(palette.muted)
            if let selected {
                HStack(spacing: 5) {
                    Text(KelvinFormat.remaining(selected.left)).foregroundStyle(palette.blue)
                    Spacer()
                    if showPace {
                        let pace = KelvinFormat.pace(selected.time, start, end) * 100
                        Text("Even pace \(Int(pace.rounded()))%").foregroundStyle(palette.amber)
                    }
                }
                .font(.ui(12, .semibold))
            }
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
        Date(timeIntervalSince1970: Double(seconds)).formatted(.dateTime.month().day().hour().minute())
    }

    private static func axisDate(_ seconds: Int64, cycle: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(seconds))
        return cycle <= 86400 ? date.formatted(date: .omitted, time: .shortened) :
            date.formatted(.dateTime.month().day())
    }
}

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
                if let period = snapshot.periods.first { Text(KelvinFormat.usd(period.cost)) }
            }
            .font(.ui(12, .semibold)).foregroundStyle(palette.muted)
            Text(groupedTokens ?? "—")
                .font(.ui(28, .semibold))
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
                            Text(row.value).font(.ui(12, .bold)).lineLimit(1).layoutPriority(1)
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
        .clipShape(RoundedRectangle(cornerRadius: palette.radius))
    }
}
