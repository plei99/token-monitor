import CoreText
import SwiftUI
import WidgetKit

private struct Entry: TimelineEntry {
    let date: Date
    let reading: WidgetReading?
}

private struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        let now = Date()
        let reading = WidgetReading(updated: now, tokens: "35.6M", cost: "$49.32", month: "529M", limits: [
            .init(label: "Claude · Session", remaining: "41% left", left: 41, reset: 0),
            .init(label: "Codex · Weekly", remaining: "71% left", left: 71, reset: 0),
            .init(label: "Claude · Weekly", remaining: "85% left", left: 85, reset: 0)
        ])
        return Entry(date: now, reading: reading)
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : load())
    }

    private func load() -> Entry {
        let reading = WidgetReading.file.flatMap { url -> WidgetReading? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(WidgetReading.self, from: data)
        }
        return Entry(date: Date(), reading: reading)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let entry = load()
        let refresh = entry.date.addingTimeInterval(900)
        var boundaries = Set<Date>()
        if let data = entry.reading {
            boundaries.insert(data.updated.addingTimeInterval(1800))
            for row in data.limits where row.reset > 0 {
                boundaries.insert(Date(timeIntervalSince1970: Double(row.reset)))
            }
            if let midnight = Calendar.current.dateInterval(of: .day, for: entry.date)?.end {
                boundaries.insert(midnight)
            }
        }
        // WidgetKit may delay the requested reload. Schedule stale and reset
        // transitions independently so the last timeline stays accurate.
        let updates = boundaries.filter { $0 > entry.date }.sorted().map {
            Entry(date: $0, reading: entry.reading)
        }
        completion(Timeline(entries: [entry] + updates, policy: .after(refresh)))
    }
}

private extension Color {
    init(hex: Int) {
        self.init(.sRGB, red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

// Fontsource's variable font can carry a Light PostScript name even when
// its family name is Figtree. Resolve the actual bundled face once per process.
private let widgetFace: String? = {
    guard let url = Bundle.main.url(forResource: "Figtree", withExtension: "ttf", subdirectory: "Fonts"),
          let provider = CGDataProvider(url: url as CFURL),
          let name = CGFont(provider)?.postScriptName else { return nil }
    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    return name as String
}()

private func widgetFont(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
    guard let widgetFace else { return .system(size: size, weight: weight) }
    return .custom(widgetFace, fixedSize: size).weight(weight)
}

struct UsageView: View {
    let date: Date
    let reading: WidgetReading?
    let small: Bool
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var ink: Color { Color(hex: dark ? 0xe7ecf4 : 0x0e1826) }
    private var muted: Color { Color(hex: dark ? 0xa4b6ce : 0x50627b) }
    private var accent: Color { Color(hex: dark ? 0x86b0ff : 0x0655e6) }
    private var warning: Color { Color(hex: dark ? 0xfbc959 : 0x974400) }
    private var background: LinearGradient {
        LinearGradient(colors: [Color(hex: dark ? 0x142337 : 0xf9fbfe),
                                Color(hex: dark ? 0x0b121b : 0xf9fbfe)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        Group {
            if let data = reading {
                let rows = data.active(at: date)
                if small {
                    VStack(alignment: .leading, spacing: 6) {
                        summary(data)
                        Spacer(minLength: 1)
                        if let first = rows.first { meter(first) } else { month(data) }
                    }
                } else {
                    HStack(alignment: .center, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            summary(data)
                            Spacer(minLength: 2)
                            month(data)
                        }.frame(maxWidth: rows.isEmpty ? .infinity : 114, alignment: .leading)
                        if !rows.isEmpty {
                            VStack(spacing: 12) {
                                ForEach(Array(rows.prefix(3).enumerated()), id: \.offset) { _, row in
                                    meter(row)
                                }
                            }.frame(maxWidth: .infinity)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Token Monitor").font(.headline)
                    Text("Open the menu bar app to sync usage.").foregroundStyle(muted)
                }
            }
        }
        .font(widgetFont(12))
        .monospacedDigit()
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) { background }
    }

    private func summary(_ data: WidgetReading) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if data.isFresh(at: date) {
                Text("Tokens today").foregroundStyle(muted)
            } else {
                Text("Updated \(data.updated, style: .relative) ago")
                    .foregroundStyle(warning).lineLimit(1).minimumScaleFactor(0.7)
            }
            Text(data.tokens)
                .font(widgetFont(32, .semibold))
                .lineLimit(1).minimumScaleFactor(0.55)
                .accessibilityLabel("\(data.tokens) tokens")
            Text(data.cost)
                .foregroundStyle(muted).lineLimit(1).minimumScaleFactor(0.75)
        }.privacySensitive()
    }

    @ViewBuilder private func month(_ data: WidgetReading) -> some View {
        if let value = data.currentMonth(at: date) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Month").font(.caption).foregroundStyle(muted)
                Text(value).fontWeight(.semibold).foregroundStyle(accent).privacySensitive()
            }
        }
    }

    private func meter(_ limit: WidgetReading.Limit) -> some View {
        let percent = min(100, max(0, limit.left))
        let category = limit.label.hasPrefix("Codex") ? Color(hex: dark ? 0x64d9ec : 0x007e9e) : accent
        let color = percent < 15 ? warning : category
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Text(limit.label).lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                Spacer(minLength: 0)
                Text(limit.remaining).fontWeight(.bold).fixedSize()
            }.font(widgetFont(11))
            GeometryReader { proxy in
                let shape = RoundedRectangle(cornerRadius: dark ? 2 : 0)
                shape.fill(color.opacity(0.17))
                    .overlay(alignment: .leading) {
                        shape.fill(color).frame(width: proxy.size.width * percent / 100)
                    }
            }.frame(height: 4)
        }
        .privacySensitive()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(limit.label), \(limit.remaining)")
    }
}

#if !KELVIN_PREVIEW
@main
struct KelvinUsage: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetReading.kind, provider: Provider()) { entry in
            UsageEntryView(entry: entry)
        }
        .configurationDisplayName("Token Monitor")
        .description("Today’s token spend and remaining quotas.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct UsageEntryView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family
    var body: some View {
        UsageView(date: entry.date, reading: entry.reading, small: family == .systemSmall)
    }
}
#endif
