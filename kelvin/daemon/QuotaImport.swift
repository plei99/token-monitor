import Foundation
import SQLite3

struct QuotaWindowHistory: Codable, Equatable {
    var dailyUsage: [DailyQuotaPoint] = [] // sorted by YYYY-MM-DD, up to last 30 days
    var samples: [Sample] = []             // sorted by Unix seconds, up to last 8 days
}

struct QuotaHistoryStore: Codable, Equatable {
    var version: Int = 1
    var updatedAt: Int64 = 0
    var sources: [String] = []
    var windows: [String: QuotaWindowHistory] = [:] // key: "<providerKey>::<windowName>"

    static func windowKey(provider: String, window: String) -> String {
        "\(provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())::\(window)"
    }

    static func load(from url: URL = Storage.quotaHistory) -> QuotaHistoryStore? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(QuotaHistoryStore.self, from: data)
    }

    func save(to url: URL = Storage.quotaHistory) throws {
        try Storage.prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

struct QuotaImportReport: Equatable {
    var sourcesFound: [String]
    var windowsImported: Int
    var daysImported: Int
    var samplesImported: Int

    var summary: String {
        if windowsImported == 0 {
            return "No CodexBar or legacy quota history found"
        }
        let src = sourcesFound.joined(separator: " + ")
        return "Imported \(windowsImported) windows (\(daysImported)d) from \(src)"
    }
}

enum QuotaImporter {
    private struct RawPoint {
        let time: Int64
        let reset: Int64
        let used: Double
    }

    private struct WindowTarget {
        let key: String
        let cycle: Int64
        let reset: Int64
        let currentUsed: Double?
    }

    private static let isoPrecise: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseISO(_ text: String?) -> Int64? {
        guard let text, !text.isEmpty else { return nil }
        if let d = isoPrecise.date(from: text) ?? isoPlain.date(from: text) {
            return Int64(d.timeIntervalSince1970)
        }
        return nil
    }

    private static func dayKey(_ unixSeconds: Int64, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(unixSeconds))
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private static func round2(_ value: Double) -> Double {
        (max(0, value) * 100).rounded() / 100
    }

    /// Import quota history from CodexBar and legacy Token Monitor SQLite (read-only),
    /// merge monotonically with existing `quota-history.json`, save, and wake the daemon.
    @discardableResult
    static func importAll(
        currentSnapshot: Snapshot? = nil,
        codexBarDirectory: URL? = nil,
        legacySQLiteURL: URL? = nil,
        destination: URL = Storage.quotaHistory,
        triggerRefresh: Bool = true
    ) -> QuotaImportReport {
        let now = Int64(Date().timeIntervalSince1970)
        let calendar = Calendar.current
        let cutoffDay: String = {
            let start = calendar.date(byAdding: .day, value: -29, to: Date(timeIntervalSince1970: Double(now)))
                ?? Date(timeIntervalSince1970: Double(now))
            return dayKey(Int64(start.timeIntervalSince1970), calendar: calendar)
        }()
        let sampleCutoff = now - 8 * 86_400

        var store = QuotaHistoryStore.load(from: destination) ?? QuotaHistoryStore()
        var sourcesFound: [String] = []
        var importedWindowKeys = Set<String>()
        var targets: [WindowTarget] = []

        // Seed target anchors from live snapshot (for matching legacy SQLite streams).
        if let snap = currentSnapshot {
            for account in snap.accounts {
                let providerKey = account.id.split(separator: ":").first.map { String($0).lowercased() }
                    ?? account.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                for quota in account.windows {
                    if providerKey == "antigravity" {
                        let lower = quota.name.lowercased()
                        if lower.contains("claude") || lower.contains("gpt") { continue }
                    }
                    let key = QuotaHistoryStore.windowKey(provider: providerKey, window: quota.name)
                    let cycle = KelvinFormat.cycle(quota.name)
                    if quota.reset > 0 && cycle > 0 {
                        targets.append(WindowTarget(
                            key: key,
                            cycle: cycle,
                            reset: quota.reset,
                            currentUsed: quota.left.isFinite ? max(0, 100 - quota.left) : nil
                        ))
                    }
                }
            }
        }

        // 1. CodexBar history JSONs (strictly read-only).
        let cbDir = codexBarDirectory ?? Storage.support
            .appendingPathComponent("com.steipete.codexbar/history", isDirectory: true)
        let cbResult = readCodexBarHistory(
            directory: cbDir,
            cutoffDay: cutoffDay,
            sampleCutoff: sampleCutoff,
            calendar: calendar
        )
        if !cbResult.windows.isEmpty {
            sourcesFound.append("CodexBar")
            for (key, hist) in cbResult.windows {
                importedWindowKeys.insert(key)
                store.windows[key] = merge(existing: store.windows[key], incoming: hist, cutoffDay: cutoffDay, sampleCutoff: sampleCutoff)
            }
            for target in cbResult.targets where !targets.contains(where: { $0.key == target.key }) {
                targets.append(target)
            }
        }

        // 2. Legacy Electron Token Monitor SQLite (strictly read-only).
        let legacyURL = legacySQLiteURL ?? Storage.original.appendingPathComponent("limits-history.sqlite")
        let legacyWindows = readLegacySQLite(
            url: legacyURL,
            targets: targets,
            cutoffDay: cutoffDay,
            sampleCutoff: sampleCutoff
        )
        if !legacyWindows.isEmpty {
            sourcesFound.append("Legacy Token Monitor")
            for (key, hist) in legacyWindows {
                importedWindowKeys.insert(key)
                store.windows[key] = merge(existing: store.windows[key], incoming: hist, cutoffDay: cutoffDay, sampleCutoff: sampleCutoff)
            }
        }

        if !importedWindowKeys.isEmpty {
            store.updatedAt = now
            var mergedSources = Set(store.sources)
            for s in sourcesFound { mergedSources.insert(s) }
            store.sources = mergedSources.sorted()
            try? store.save(to: destination)
            if triggerRefresh {
                try? Data().write(to: Storage.refresh, options: .atomic)
            }
        }

        var maxDays = 0
        var totalSamples = 0
        for key in importedWindowKeys {
            if let hist = store.windows[key] {
                maxDays = max(maxDays, hist.dailyUsage.count)
                totalSamples += hist.samples.count
            }
        }
        return QuotaImportReport(
            sourcesFound: sourcesFound,
            windowsImported: importedWindowKeys.count,
            daysImported: min(14, maxDays),
            samplesImported: totalSamples
        )
    }

    private struct CodexBarFile: Decodable {
        let accounts: [String: [Series]]?

        struct Series: Decodable {
            let name: String?
            let windowMinutes: Int?
            let entries: [Entry]?
        }

        struct Entry: Decodable {
            let capturedAt: String?
            let resetsAt: String?
            let usedPercent: Double?
        }
    }

    private static func readCodexBarHistory(
        directory: URL,
        cutoffDay: String,
        sampleCutoff: Int64,
        calendar: Calendar
    ) -> (windows: [String: QuotaWindowHistory], targets: [WindowTarget]) {
        let specs: [(file: String, provider: String, map: [String: String])] = [
            ("claude.json", "claude", ["session": "Session", "weekly": "Weekly", "fable": "Fable"]),
            ("codex.json", "codex", ["weekly": "Weekly", "session": "Session"]),
            ("antigravity.json", "antigravity", ["session": "Gemini 5-hour", "weekly": "Gemini weekly"])
        ]

        var windows: [String: QuotaWindowHistory] = [:]
        var targets: [WindowTarget] = []

        for spec in specs {
            let fileURL = directory.appendingPathComponent(spec.file)
            guard let data = try? Data(contentsOf: fileURL),
                  let parsed = try? JSONDecoder().decode(CodexBarFile.self, from: data),
                  let accounts = parsed.accounts else { continue }

            var rawByWindow: [String: [RawPoint]] = [:]
            for (_, seriesList) in accounts {
                for series in seriesList {
                    guard let rawName = series.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          let targetName = spec.map[rawName],
                          let entries = series.entries, !entries.isEmpty else { continue }
                    for entry in entries {
                        guard let ts = parseISO(entry.capturedAt),
                              let used = entry.usedPercent, used.isFinite else { continue }
                        let rst = parseISO(entry.resetsAt) ?? 0
                        rawByWindow[targetName, default: []].append(RawPoint(
                            time: ts,
                            reset: rst,
                            used: min(100, max(0, used))
                        ))
                    }
                }
            }

            for (windowName, var points) in rawByWindow where !points.isEmpty {
                points.sort { a, b in a.time < b.time }
                // Deduplicate identical timestamps across rotated OAuth keys.
                var dedup: [RawPoint] = []
                dedup.reserveCapacity(points.count)
                for p in points {
                    if let last = dedup.last, last.time == p.time {
                        dedup[dedup.count - 1] = p
                    } else {
                        dedup.append(p)
                    }
                }

                var dailyTotals: [String: Double] = [:]
                var prev: RawPoint?
                for p in dedup {
                    let day = dayKey(p.time, calendar: calendar)
                    var delta: Double = 0
                    if let prev {
                        let sameCycle = p.reset == 0 || prev.reset == 0 || abs(p.reset - prev.reset) <= 180
                        if sameCycle && p.used >= prev.used {
                            delta = p.used - prev.used
                        } else if !sameCycle && p.reset > prev.reset + 180 {
                            delta = p.used
                        } else if p.used < prev.used - 2.0 {
                            delta = p.used
                        }
                    }
                    if day >= cutoffDay {
                        dailyTotals[day, default: 0] += max(0, delta)
                    }
                    prev = p
                }

                let recentSamples = thinSamples(
                    dedup.filter { $0.time >= sampleCutoff }.map {
                        Sample(time: $0.time, left: round2(100 - $0.used))
                    },
                    maxCount: 240
                )

                let dailyList = dailyTotals.keys.sorted().map { day in
                    DailyQuotaPoint(day: day, used: round2(dailyTotals[day] ?? 0))
                }
                guard !dailyList.isEmpty || !recentSamples.isEmpty else { continue }

                let key = QuotaHistoryStore.windowKey(provider: spec.provider, window: windowName)
                windows[key] = QuotaWindowHistory(dailyUsage: dailyList, samples: recentSamples)

                if let last = dedup.last, last.reset > 0 {
                    let cycle = KelvinFormat.cycle(windowName)
                    if cycle > 0 {
                        targets.append(WindowTarget(key: key, cycle: cycle, reset: last.reset, currentUsed: last.used))
                    }
                }
            }
        }

        return (windows, targets)
    }

    private static func readLegacySQLite(
        url: URL,
        targets: [WindowTarget],
        cutoffDay: String,
        sampleCutoff: Int64
    ) -> [String: QuotaWindowHistory] {
        guard !targets.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return [:] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }

        struct RunRow {
            let at: Int64
            let until: Int64
            let value: Double
            let reset: Int64
        }

        var runsByStream: [String: [RunRow]] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT stream, at, until, value, COALESCE(reset, 0) FROM runs ORDER BY at ASC", -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
                let stream = String(cString: cStr)
                let at = sqlite3_column_int64(stmt, 1) / 1000
                let until = sqlite3_column_int64(stmt, 2) / 1000
                let val = sqlite3_column_double(stmt, 3)
                let rst = sqlite3_column_int64(stmt, 4) / 1000
                guard val.isFinite else { continue }
                runsByStream[stream, default: []].append(RunRow(at: at, until: until, value: min(100, max(0, val)), reset: rst))
            }
        }

        var dailyByStream: [String: [DailyQuotaPoint]] = [:]
        var dStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT stream, day, COALESCE(value, 0) FROM daily WHERE day >= ? ORDER BY day ASC", -1, &dStmt, nil) == SQLITE_OK, let dStmt {
            defer { sqlite3_finalize(dStmt) }
            sqlite3_bind_text(dStmt, 1, cutoffDay, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(dStmt) == SQLITE_ROW {
                guard let sPtr = sqlite3_column_text(dStmt, 0),
                      let dayPtr = sqlite3_column_text(dStmt, 1) else { continue }
                let stream = String(cString: sPtr)
                let day = String(cString: dayPtr)
                let val = sqlite3_column_double(dStmt, 2)
                guard val.isFinite, val >= 0 else { continue }
                dailyByStream[stream, default: []].append(DailyQuotaPoint(day: day, used: round2(val)))
            }
        }

        func matchTarget(reset: Int64, lastValue: Double) -> WindowTarget? {
            guard reset > 0 else { return nil }
            var candidates: [(WindowTarget, Double)] = []
            for target in targets {
                let diff = target.reset - reset
                let modMatch: Bool
                if abs(diff) <= 300 {
                    modMatch = true
                } else if diff > 0, target.cycle > 0 {
                    let rem = diff % target.cycle
                    modMatch = rem <= 300 || (target.cycle - rem) <= 300
                } else {
                    modMatch = false
                }
                guard modMatch else { continue }
                let valuePenalty = target.currentUsed.map { abs($0 - lastValue) } ?? 10.0
                candidates.append((target, valuePenalty))
            }
            return candidates.min { $0.1 < $1.1 }?.0
        }

        var result: [String: QuotaWindowHistory] = [:]
        for (stream, runs) in runsByStream {
            guard let lastRun = runs.last,
                  let target = matchTarget(reset: lastRun.reset, lastValue: lastRun.value) else { continue }
            let days = dailyByStream[stream] ?? []
            var samples: [Sample] = []
            for r in runs where r.until >= sampleCutoff {
                let left = round2(100 - r.value)
                if r.at >= sampleCutoff {
                    samples.append(Sample(time: r.at, left: left))
                }
                if r.until > r.at {
                    samples.append(Sample(time: r.until, left: left))
                }
            }
            let incoming = QuotaWindowHistory(dailyUsage: days, samples: thinSamples(samples, maxCount: 240))
            result[target.key] = merge(existing: result[target.key], incoming: incoming, cutoffDay: cutoffDay, sampleCutoff: sampleCutoff)
        }
        return result
    }

    static func merge(
        existing: QuotaWindowHistory?,
        incoming: QuotaWindowHistory,
        cutoffDay: String,
        sampleCutoff: Int64
    ) -> QuotaWindowHistory {
        var dayMap: [String: Double] = [:]
        for p in existing?.dailyUsage ?? [] where p.day >= cutoffDay {
            dayMap[p.day] = max(dayMap[p.day] ?? 0, p.used)
        }
        for p in incoming.dailyUsage where p.day >= cutoffDay {
            dayMap[p.day] = max(dayMap[p.day] ?? 0, p.used)
        }
        let mergedDays = dayMap.keys.sorted().map { DailyQuotaPoint(day: $0, used: round2(dayMap[$0] ?? 0)) }

        var sampleMap: [Int64: Double] = [:]
        for s in existing?.samples ?? [] where s.time >= sampleCutoff {
            sampleMap[s.time] = s.left
        }
        for s in incoming.samples where s.time >= sampleCutoff {
            sampleMap[s.time] = s.left
        }
        let sortedSamples = sampleMap.keys.sorted().map { Sample(time: $0, left: sampleMap[$0] ?? 100) }
        return QuotaWindowHistory(
            dailyUsage: mergedDays,
            samples: thinSamples(sortedSamples, maxCount: 240)
        )
    }

    private static func thinSamples(_ sorted: [Sample], maxCount: Int) -> [Sample] {
        guard sorted.count > maxCount, maxCount >= 2 else { return sorted }
        var out: [Sample] = []
        out.reserveCapacity(maxCount)
        let step = Double(sorted.count - 1) / Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = min(sorted.count - 1, Int((Double(i) * step).rounded()))
            if out.last?.time != sorted[idx].time {
                out.append(sorted[idx])
            }
        }
        return out
    }
}
