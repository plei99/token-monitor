import SwiftUI

private struct Palette {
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

private extension Font {
    // The bundled variable faces expose their source instance names to Core Text.
    // Set the weight axis directly, preserving the same metrics on a clean Mac.
    static func ui(_ size: CGFloat = 13, _ weight: Weight = .medium) -> Font {
        let axis = weight == .bold ? 700 : weight == .semibold ? 600 : 500
        return face("Figtree-Light", size: size, axis: axis, fallback: weight).monospacedDigit()
    }

    static func heading(_ size: CGFloat) -> Font {
        face("BricolageGrotesque-96ptExtraBold", size: size, axis: 680, fallback: .bold)
    }

    private static func face(_ name: String, size: CGFloat, axis: Int, fallback: Weight) -> Font {
        guard let font = NSFont(name: name, size: size) else { return .system(size: size, weight: fallback) }
        let variation = [0x77676874: axis] as CFDictionary // wght
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontVariationAttribute: variation] as CFDictionary)
        return Font(CTFontCreateCopyWithAttributes(font, size, nil, descriptor))
    }
}

private struct Meter: View {
    @Environment(\.colorScheme) private var scheme
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                color.opacity(0.15)
                color.frame(width: geo.size.width * fraction)
            }
            .clipShape(RoundedRectangle(cornerRadius: scheme == .dark ? 2.5 : 0))
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

private extension Snapshot {
    func title(for account: Account) -> String {
        let group = accounts.filter { $0.name == account.name }
        guard group.count > 1, let index = group.firstIndex(where: { $0.id == account.id }) else {
            return account.name
        }
        return "\(account.name) \(index + 1)"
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
}

private struct HistorySelection {
    let accountID: String
    let windowID: String
}

struct KelvinPanel: View {
    let snapshot: Snapshot
    let refresh: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var periodIndex = 0
    @State private var tab = 0
    @State private var detail: HistorySelection?
    private var palette: Palette { Palette(scheme: scheme) }
    private var period: Period? {
        snapshot.periods.indices.contains(periodIndex) ? snapshot.periods[periodIndex] : nil
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = Int64(context.date.timeIntervalSince1970)
            VStack(alignment: .leading, spacing: 0) {
                if let detail,
                   let account = snapshot.accounts.first(where: { $0.id == detail.accountID }),
                   let quota = account.windows.first(where: { $0.id == detail.windowID }) {
                    history(account, quota, now: now)
                } else {
                    overview(now: now)
                }
                footer(now: now)
            }
            .foregroundStyle(palette.text)
            .font(.ui())
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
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
            Text("Σ.").font(.heading(19)).foregroundStyle(palette.blue).accessibilityLabel("Kelvin")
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

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if tab == 0 {
                    if snapshot.accounts.isEmpty {
                        empty("No available limits")
                    }
                    ForEach(snapshot.accounts) { account in
                        accountSection(account, now: now)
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
        .id("\(periodIndex)-\(tab)")
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func empty(_ message: String) -> some View {
        Text(snapshot.updated == 0 ? "Waiting for the first reading" : message)
            .foregroundStyle(palette.muted)
            .padding(.top, 30)
            .frame(maxWidth: .infinity)
    }

    private func accountSection(_ account: Account, now: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(snapshot.title(for: account)).font(.heading(16)).foregroundStyle(palette.text).layoutPriority(1)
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
                            Meter(fraction: KelvinFormat.fraction(quota.left, 100), color: palette.category(account.name))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Show quota history")
                .help("Show \(quota.name) history")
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

    private func footer(now: Int64) -> some View {
        HStack(spacing: 5) {
            Text(snapshot.status).lineLimit(1)
            if snapshot.updated > 0 {
                Text("· \(KelvinFormat.age(now - snapshot.updated))")
            }
            Spacer()
            Button("Refresh", action: refresh)
                .font(.ui(12, .semibold))
                .foregroundStyle(palette.blue)
                .disabled(snapshot.status == "Updating")
        }
        .font(.ui(12)).foregroundStyle(palette.muted)
        .frame(height: 24)
        .padding(.top, 8)
    }

    @ViewBuilder private func history(_ account: Account, _ quota: Quota, now: Int64) -> some View {
        HStack {
            Button("Back") { detail = nil }.foregroundStyle(palette.blue)
            Spacer()
            Text(account.plan).foregroundStyle(palette.muted).lineLimit(1)
        }
        .frame(height: 32)
        Text(snapshot.title(for: account)).font(.heading(22)).lineLimit(1)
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
    let quota: Quota
    let updated: Int64
    let palette: Palette
    @State private var cursor: Double?

    var body: some View {
        let cycle = KelvinFormat.cycle(quota.name)
        let showPace = quota.reset > cycle && cycle > 0 && updated <= quota.reset
        let all = quota.samples.sorted { $0.time < $1.time }
        let start = showPace ? quota.reset - cycle : all.first?.time ?? updated
        let end = showPace ? quota.reset : max(updated, all.last?.time ?? updated)
        let points = readings(all, start: start, end: end)
        let selected = cursor.flatMap { x in
            points.min { abs($0.x - x) < abs($1.x - x) }
        } ?? points.last

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Remaining over time").font(.ui(13, .semibold))
                Spacer()
                if let selected {
                    Text(stamp(selected.time)).foregroundStyle(palette.muted).font(.ui(12))
                }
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
                        if let selected {
                            Circle().fill(palette.blue).frame(width: 8, height: 8)
                                .overlay(Circle().stroke(palette.background, lineWidth: 1.5))
                                .position(selected.position(in: size))
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let position):
                            cursor = KelvinFormat.fraction(position.x, size.width)
                        case .ended: cursor = nil
                        }
                    }
                }
                .frame(height: 160)
            }
            HStack {
                if start > 0 && start < end {
                    Text(axisDate(start, cycle: end - start))
                    Spacer()
                    Text(axisDate(end, cycle: end - start))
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

    private struct Point {
        let x: Double
        let time: Int64
        let left: Double
        func position(in size: CGSize) -> CGPoint {
            CGPoint(x: x * size.width, y: (1 - KelvinFormat.fraction(left, 100)) * size.height)
        }
    }

    private func readings(_ sorted: [Sample], start: Int64, end: Int64) -> [Point] {
        var data = sorted.filter { $0.time >= start && $0.time <= end }
        if updated > (data.last?.time ?? 0) && updated >= start && updated <= end {
            data.append(Sample(time: updated, left: quota.left))
        }
        return data.map {
            Point(x: KelvinFormat.fraction(Double($0.time - start), Double(end - start)),
                  time: $0.time, left: $0.left)
        }
    }

    private func stamp(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(seconds)).formatted(.dateTime.month().day().hour().minute())
    }

    private func axisDate(_ seconds: Int64, cycle: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(seconds))
        return cycle <= 86400 ? date.formatted(date: .omitted, time: .shortened) :
            date.formatted(.dateTime.month().day())
    }
}

struct KelvinWidget: View {
    let snapshot: Snapshot
    @Environment(\.colorScheme) private var scheme
    private var palette: Palette { Palette(scheme: scheme) }

    private struct Reading {
        let name: String
        let value: String
        let fraction: Double?
        let color: Color
    }

    private func readings(now: Int64) -> [Reading] {
        // Keep each account represented before filling spare rows with its other limits.
        let groups: [[Reading]] = snapshot.accounts.map { account in
            let title = snapshot.title(for: account)
            let color = palette.category(account.name)
            var rows = account.windows.filter { !$0.expired(at: now) }.map { quota in
                Reading(name: "\(title) · \(quota.name)", value: KelvinFormat.remaining(quota.left),
                        fraction: KelvinFormat.fraction(quota.left, 100), color: color)
            }
            if let amount = account.displayBalance {
                rows.append(Reading(name: "\(title) · Balance", value: amount, fraction: nil, color: color))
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
                        color: palette.category(row.name))
            }
        }
        return result
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            content(now: Int64(context.date.timeIntervalSince1970))
        }
    }

    private func content(now: Int64) -> some View {
        let rows = readings(now: now)
        let timestamp = Date(timeIntervalSince1970: Double(snapshot.updated))
        let day = snapshot.updated > 0 && !Calendar.current.isDateInToday(timestamp)
            ? timestamp.formatted(.dateTime.month().day()) : "Today"
        let hasIssue = !["Synced", "Local", "Updating", "Connecting"].contains(snapshot.status)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(day)
                if !rows.isEmpty && hasIssue {
                    Text("· \(snapshot.status)").foregroundStyle(palette.amber).lineLimit(1)
                }
                Spacer()
                if let period = snapshot.periods.first { Text(KelvinFormat.usd(period.cost)) }
            }
            .font(.ui(12, .semibold)).foregroundStyle(palette.muted)
            Text(snapshot.periods.first.map { KelvinFormat.grouped($0.tokens) } ?? "—")
                .font(.ui(28, .semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
                .accessibilityLabel("Tokens · \(day)")
                .accessibilityValue(snapshot.periods.first.map { KelvinFormat.grouped($0.tokens) } ?? "Unavailable")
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
                            Meter(fraction: fraction, color: row.color)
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
