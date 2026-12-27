import Foundation

typealias Record = [String: Any]

enum HubHistoryResult {
    case unchanged
    case changed(TrendHistory, [String: [DailyUsagePoint]], Data)
}

// Keep the Hub transport independent of the app's snapshot types.
extension Hub {
    func historyIfChanged(previousHash: Data?) throws -> HubHistoryResult {
        guard let (payload, digest) = try historyPayloadIfChanged(previousHash: previousHash)
        else { return .unchanged }
        func point(_ row: HistoryPayload.Row) -> DailyUsagePoint {
            DailyUsagePoint(day: row.day, tokens: row.tokens, cost: row.cost)
        }
        let history = TrendHistory(activeDays: payload.activeDays, daily: payload.daily.map(point),
                                   monthly: payload.monthly.map(point))
        let perClient = payload.perClientDaily.mapValues { $0.map(point) }
        return .changed(history, perClient, digest)
    }
}

enum Storage {
#if KELVIN_TEST
    static let support = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KELVIN_TEST_HOME"]!)
#else
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support", isDirectory: true)
#endif
    static let original = support.appendingPathComponent("Token Monitor", isDirectory: true)
    static let directory = support.appendingPathComponent("Token Monitor Native", isDirectory: true)
    static let snapshot = directory.appendingPathComponent("snapshot.json")
    static let quotaHistory = directory.appendingPathComponent("quota-history.json")
    static let refresh = directory.appendingPathComponent("refresh")
    static func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
    static func read(_ file: String) -> Record? {
        guard let data = try? Data(contentsOf: original.appendingPathComponent(file)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? Record
    }
    static func current() -> Snapshot? {
        guard let data = try? Data(contentsOf: snapshot) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }
}

enum Bridge {
    enum Failure: Error { case invalidProjection }
    typealias Project = (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UInt8>?, Int) -> UInt64
    static let iso = ISO8601DateFormatter()
    private static let precise: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    static func seconds(_ value: Any?) -> Int64 {
        guard let text = value as? String, let date = precise.date(from: text) ?? iso.date(from: text) else { return 0 }
        return Int64(date.timeIntervalSince1970)
    }

    // Both Blood exports return zero for a short buffer or an invalid projection.
    private static var scratch = Data(count: 64 * 1024)
    private static let lock = NSLock()

    static func project<T: Decodable>(_ value: Any, using project: Project) throws -> T {
        let input = try JSONSerialization.data(withJSONObject: value)
        return try lock.withLock {
            while true {
                let count = input.withUnsafeBytes { source in
                    scratch.withUnsafeMutableBytes { dest in
                        project(source.bindMemory(to: UInt8.self).baseAddress, source.count,
                                dest.bindMemory(to: UInt8.self).baseAddress, dest.count)
                    }
                }
                if count > 0, count <= scratch.count {
                    return try JSONDecoder().decode(T.self, from: scratch.prefix(Int(count)))
                }
                guard scratch.count < 2 * 1024 * 1024 else { throw Failure.invalidProjection }
                scratch.count *= 2
            }
        }
    }

    // Keep malformed field values intact so the policy can reject them. Flatten
    // valid nested periods with the same precedence used by the Blood cursors.
    static func compact(_ record: Record, forPolicy: Bool = false) -> Record {
        var result = Record()
        result["deviceId"] = record["deviceId"]
        if forPolicy {
            result["trackedClients"] = record["trackedClients"]
            if let windows = record["periodWindows"] as? Record {
                var keys = Record()
                for name in ["today", "month"] {
                    if let window = windows[name] as? Record {
                        keys[name] = window.filter { $0.key == "key" }
                    } else { keys[name] = windows[name] }
                }
                result["periodWindows"] = keys
            } else { result["periodWindows"] = record["periodWindows"] }
        } else {
            for key in ["updatedAt", "receivedAt", "periodWindows"] { result[key] = record[key] }
        }
        if let nested = record["periods"], !(nested is Record) {
            result["periods"] = nested
            return result
        }
        let source = record["periods"] as? Record ?? record
        let fields = forPolicy ? ["clients"] : ["totalTokens", "costUsd", "clients", "clientCosts", "models", "modelCosts"]
        for name in ["today", "month", "allTime"] {
            if let period = source[name] as? Record {
                var values = Record()
                for field in fields { values[field] = period[field] }
                result[name] = values
            } else { result[name] = source[name] }
        }
        return result
    }

    static func permits(_ record: Record, replacing old: Record?) -> Bool {
        let pair = ["previous": compact(old ?? [:], forPolicy: true), "scan": compact(record, forPolicy: true)]
        guard let input = try? JSONSerialization.data(withJSONObject: pair) else { return false }
        return input.withUnsafeBytes {
            kelvin_permits_upload($0.bindMemory(to: UInt8.self).baseAddress, $0.count) == 1
        }
    }

    static func rows(_ device: Record?) -> [Record] {
        (device?["limits"] as? Record)?["providers"] as? [Record] ?? []
    }

    // A local login cannot prove the identity behind another device's CLI.
    static func identified(_ observation: Record, verified: String?) -> Record {
        guard let verified, observation["provider"] as? String == "claude",
              observation["source"] as? String == "cli",
              observation["accountKey"] as? String == LiveQuota.key("claude-cli", "claude-cli")
        else { return observation }
        var result = observation
        result["accountKey"] = verified
        return result
    }

    static func accounts(_ records: [Record], local: String, verified: String?, previous: [Account],
                         settings: Record, now: Int64) throws -> [Account] {
        var rows = [Record]()
        for record in records {
            guard let device = record["deviceId"] as? String else { continue }
            for (index, raw) in self.rows(record).enumerated() {
                guard let provider = raw["provider"] as? String, raw["status"] as? String == "ok",
                      let windows = raw["windows"] as? [Record] else { continue }
                let item = identified(raw, verified: device == local ? verified : nil)
                var key = item["accountKey"] as? String ?? ""
                if key.isEmpty || key == LiveQuota.key("claude-cli", "claude-cli") {
                    key = LiveQuota.key("anonymous", "\(device):\(provider):\(index)")
                }
                let presentation = (settings["limitAccountPresentation"] as? Record)?[provider] as? Record
                let plan = (presentation?["planLabels"] as? Record)?[key] as? String
                    ?? item["planLabel"] as? String ?? item["plan"] as? String ?? ""
                let normalized: [Record] = windows.compactMap { window in
                    guard let kind = window["kind"] as? String else { return nil }
                    if provider == "antigravity" {
                        let label = (window["label"] as? String ?? "").lowercased()
                        let kindLower = kind.lowercased()
                        if label.contains("claude") || label.contains("gpt") || kindLower.contains("claude") || kindLower.contains("gpt") {
                            return nil
                        }
                    }
                    var row = window.filter { ["kind","label","remainingPercent","usedPercent","metric","windowMinutes","remaining","currency"].contains($0.key) }
                    row["resetsAt"] = seconds(window["resetsAt"])
                    return row
                }
                rows.append(["provider":provider, "accountKey":LiveQuota.key("display", key),
                             "status":"ok", "source":item["source"] as? String ?? "",
                             "updatedAt":seconds(item["updatedAt"]), "planLabel":plan, "balance":item["balance"] ?? NSNull(),
                             "balanceUsd":item["balanceUsd"] ?? NSNull(), "windows":normalized])
            }
        }
        let history = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous))
        return try project(["providers":rows, "previous":history, "now":now] as Record, using: kelvin_accounts)
    }

    private static func providerDisplayName(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "opencode": return "OpenCode"
        case "hermes": return "Hermes"
        case "antigravity": return "Antigravity"
        case "kimi": return "Kimi"
        case "copilot": return "GitHub Copilot"
        case "pi": return "Pi"
        case "zcode": return "ZCode"
        case "dsh": return "DeepSeek Harness"
        case "openrouter": return "OpenRouter"
        case "gemini": return "Gemini"
        case "mimo": return "MiMo"
        default: return id
        }
    }

    private static func deviceDisplayName(_ id: String) -> String {
        if id == "tikz-bench-runs" { return "tikz-bench runs" }
        if id == "tikz-bench-judging" { return "tikz-bench judging" }
        if id.hasSuffix("macbook-pro") { return "MacBook Pro" }
        if id.hasSuffix("mac-mini") { return "Mac mini" }
        return id
    }

    private static func int64Value(_ raw: Any?) -> Int64 {
        if let v = raw as? Int64 { return max(0, v) }
        if let v = raw as? Int { return max(0, Int64(v)) }
        if let n = raw as? NSNumber { return max(0, n.int64Value) }
        return 0
    }

    private static func doubleValue(_ raw: Any?) -> Double {
        if let v = raw as? Double, v.isFinite { return max(0, v) }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? max(0, d) : 0
        }
        return 0
    }

    private static func periodExpired(_ device: Record, key: String, now: Int64) -> Bool {
        if key == "allTime" { return false }
        if let windows = device["periodWindows"] as? Record,
           let window = windows[key] as? Record,
           let endsAt = window["endsAt"] as? String, !endsAt.isEmpty {
            let until = seconds(endsAt)
            return until <= 0 || now >= until
        }
        let stamp = (device["updatedAt"] as? String) ?? (device["receivedAt"] as? String) ?? ""
        if stamp.isEmpty { return false }
        let ts = seconds(stamp)
        guard ts > 0 else { return true }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let d1 = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(ts)))
        let d2 = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(now)))
        return d1.year != d2.year || d1.month != d2.month || (key == "today" && d1.day != d2.day)
    }

    private static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private static func dayKeyAdding(_ days: Int, to key: String) -> String? {
        let parts = key.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d
        guard let base = cal.date(from: comps),
              let shifted = cal.date(byAdding: .day, value: days, to: base) else { return nil }
        return dayKey(shifted, calendar: cal)
    }

    private static func sevenDayWindow(for device: Record, now: Int64) -> (startKey: String, todayKey: String) {
        let fallbackToday = dayKey(Date(timeIntervalSince1970: Double(now)))
        let todayKey: String
        if !periodExpired(device, key: "today", now: now),
           let windows = device["periodWindows"] as? Record,
           let todayWin = windows["today"] as? Record,
           let key = todayWin["key"] as? String,
           key.count == 10 {
            todayKey = key
        } else {
            todayKey = fallbackToday
        }
        let startKey = dayKeyAdding(-6, to: todayKey) ?? todayKey
        return (startKey, todayKey)
    }

    private static func sortedUsageRows(_ map: [String: (Int64, Double)], limit: Int? = nil) -> [UsageRow] {
        var rows: [UsageRow] = []
        rows.reserveCapacity(map.count)
        for (name, stats) in map {
            rows.append(UsageRow(name: name, tokens: stats.0, cost: stats.1))
        }
        rows.sort { a, b in
            a.tokens == b.tokens ? a.name < b.name : a.tokens > b.tokens
        }
        if let limit, rows.count > limit { return Array(rows.prefix(limit)) }
        return rows
    }

    /// Compute the rolling 7-day period (today - 6 days through today inclusive) across all devices.
    /// Uses `recentDaily` (last 6 prior days) plus live `periods.today` for today.
    static func weekPeriod(_ records: [Record], now: Int64) -> Period {
        var totalTokens: Int64 = 0
        var totalCost: Double = 0
        var deviceTotals: [String: (Int64, Double)] = [:]
        var toolTotals: [String: (Int64, Double)] = [:]
        var modelTotals: [String: (Int64, Double)] = [:]

        var seenDeviceIds = Set<String>()
        var seenLabels = Set<String>()

        for device in records {
            guard let id = device["deviceId"] as? String, !id.isEmpty,
                  seenDeviceIds.insert(id).inserted else { continue }
            let baseLabel = deviceDisplayName(id)
            var label = baseLabel
            var ordinal = 1
            while !seenLabels.insert(label).inserted {
                ordinal += 1
                label = "\(baseLabel) \(ordinal)"
            }

            let (startKey, todayKey) = sevenDayWindow(for: device, now: now)
            var devTokens: Int64 = 0
            var devCost: Double = 0
            var historyToday: Record?

            if let recent = device["recentDaily"] as? [Record] {
                for entry in recent {
                    guard let date = entry["date"] as? String else { continue }
                    if date == todayKey {
                        historyToday = entry
                        continue
                    }
                    guard date >= startKey && date < todayKey else { continue }
                    let tok = int64Value(entry["tokens"])
                    let cst = doubleValue(entry["cost"])
                    devTokens += tok
                    devCost += cst
                    if let perClient = entry["perClient"] as? Record {
                        for (rawClient, rawVal) in perClient {
                            guard let dict = rawVal as? Record else { continue }
                            let cTok = int64Value(dict["tokens"])
                            let cCost = doubleValue(dict["cost"])
                            guard cTok > 0 || cCost > 0 else { continue }
                            let name = providerDisplayName(rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                            let prev = toolTotals[name] ?? (0, 0)
                            toolTotals[name] = (prev.0 + cTok, prev.1 + cCost)
                        }
                    }
                    if let perModel = entry["perModel"] as? Record {
                        for (modelName, rawVal) in perModel {
                            guard let dict = rawVal as? Record else { continue }
                            let mTok = int64Value(dict["tokens"])
                            let mCost = doubleValue(dict["cost"])
                            guard mTok > 0 || mCost > 0 else { continue }
                            let prev = modelTotals[modelName] ?? (0, 0)
                            modelTotals[modelName] = (prev.0 + mTok, prev.1 + mCost)
                        }
                    }
                }
            }

            // Add today from live `periods.today` (preferred when non-expired and >= historyToday).
            let stats = (device["periods"] as? Record) ?? device
            let liveToday = periodExpired(device, key: "today", now: now) ? nil : (stats["today"] as? Record)
            let liveTokens = int64Value(liveToday?["totalTokens"])
            let histTodayTokens = int64Value(historyToday?["tokens"])

            if let liveToday, liveTokens >= histTodayTokens {
                let cst = doubleValue(liveToday["costUsd"])
                devTokens += liveTokens
                devCost += cst
                if let clients = liveToday["clients"] as? Record {
                    let costs = liveToday["clientCosts"] as? Record ?? [:]
                    for (rawClient, rawTok) in clients {
                        let cTok = int64Value(rawTok)
                        let cCost = doubleValue(costs[rawClient])
                        guard cTok > 0 || cCost > 0 else { continue }
                        let name = providerDisplayName(rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        let prev = toolTotals[name] ?? (0, 0)
                        toolTotals[name] = (prev.0 + cTok, prev.1 + cCost)
                    }
                }
                if let models = liveToday["models"] as? Record {
                    let costs = liveToday["modelCosts"] as? Record ?? [:]
                    for (modelName, rawTok) in models {
                        let mTok = int64Value(rawTok)
                        let mCost = doubleValue(costs[modelName])
                        guard mTok > 0 || mCost > 0 else { continue }
                        let prev = modelTotals[modelName] ?? (0, 0)
                        modelTotals[modelName] = (prev.0 + mTok, prev.1 + mCost)
                    }
                }
            } else if let historyToday {
                devTokens += histTodayTokens
                devCost += doubleValue(historyToday["cost"])
                if let perClient = historyToday["perClient"] as? Record {
                    for (rawClient, rawVal) in perClient {
                        guard let dict = rawVal as? Record else { continue }
                        let cTok = int64Value(dict["tokens"])
                        let cCost = doubleValue(dict["cost"])
                        guard cTok > 0 || cCost > 0 else { continue }
                        let name = providerDisplayName(rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        let prev = toolTotals[name] ?? (0, 0)
                        toolTotals[name] = (prev.0 + cTok, prev.1 + cCost)
                    }
                }
                if let perModel = historyToday["perModel"] as? Record {
                    for (modelName, rawVal) in perModel {
                        guard let dict = rawVal as? Record else { continue }
                        let mTok = int64Value(dict["tokens"])
                        let mCost = doubleValue(dict["cost"])
                        guard mTok > 0 || mCost > 0 else { continue }
                        let prev = modelTotals[modelName] ?? (0, 0)
                        modelTotals[modelName] = (prev.0 + mTok, prev.1 + mCost)
                    }
                }
            }

            deviceTotals[label] = (devTokens, devCost)
            totalTokens += devTokens
            totalCost += devCost
        }

        return Period(
            tokens: totalTokens,
            cost: totalCost,
            tools: sortedUsageRows(toolTotals),
            devices: sortedUsageRows(deviceTotals),
            models: sortedUsageRows(modelTotals, limit: 30)
        )
    }

    static func patchTodayHistory(_ history: TrendHistory?, today: Period?, now: Int64) -> TrendHistory? {
        guard var history, let today, today.tokens > 0 else { return history }
        let todayKey = dayKey(Date(timeIntervalSince1970: Double(now)))
        if let idx = history.daily.firstIndex(where: { $0.day == todayKey }) {
            if today.tokens > history.daily[idx].tokens || today.cost > history.daily[idx].cost {
                history.daily[idx] = DailyUsagePoint(
                    day: todayKey,
                    tokens: max(history.daily[idx].tokens, today.tokens),
                    cost: max(history.daily[idx].cost, today.cost)
                )
            }
        } else {
            history.daily.append(DailyUsagePoint(day: todayKey, tokens: today.tokens, cost: today.cost))
            history.daily.sort { $0.day < $1.day }
            if history.daily.count > 30 { history.daily = Array(history.daily.suffix(30)) }
            history.activeDays += 1
        }
        return history
    }

    static func mergeTodayIntoOwnHistory(_ existing: Record, scan: Record) -> Record? {
        guard let windows = scan["periodWindows"] as? Record,
              let todayWin = windows["today"] as? Record,
              let todayKey = todayWin["key"] as? String, todayKey.count == 10,
              let periods = scan["periods"] as? Record,
              let today = periods["today"] as? Record else { return nil }
        let todayTokens = int64Value(today["totalTokens"])
        guard todayTokens > 0 else { return nil }
        let todayCost = doubleValue(today["costUsd"])

        var daily = existing["daily"] as? [Record] ?? []
        if let existingIdx = daily.firstIndex(where: { $0["date"] as? String == todayKey }) {
            let prevTok = int64Value(daily[existingIdx]["tokens"])
            let prevCost = doubleValue(daily[existingIdx]["cost"])
            if todayTokens <= prevTok && todayCost <= prevCost + 0.0001 {
                return nil
            }
        }

        // Build perClient and perModel maps from today's scan.
        let clients = today["clients"] as? Record ?? [:]
        let clientCosts = today["clientCosts"] as? Record ?? [:]
        let cacheReads = today["clientCacheReads"] as? Record ?? [:]
        let cacheWrites = today["clientCacheWrites"] as? Record ?? [:]
        let outputs = today["clientOutputs"] as? Record ?? [:]
        let unclassified = today["clientUnclassifiedTokens"] as? Record ?? [:]
        var perClient: Record = [:]
        for (client, rawTok) in clients {
            let tok = int64Value(rawTok)
            guard tok > 0 else { continue }
            var row: Record = [
                "tokens": tok,
                "cost": doubleValue(clientCosts[client]),
                "cacheReadTokens": int64Value(cacheReads[client]),
                "outputTokens": int64Value(outputs[client]),
                "unclassifiedTokens": int64Value(unclassified[client])
            ]
            let cw = int64Value(cacheWrites[client])
            if cw > 0 { row["cacheWriteTokens"] = cw }
            perClient[client] = row
        }
        let models = today["models"] as? Record ?? [:]
        let modelCosts = today["modelCosts"] as? Record ?? [:]
        let modelCacheReads = today["modelCacheReads"] as? Record ?? [:]
        let modelCacheWrites = today["modelCacheWrites"] as? Record ?? [:]
        let modelOutputs = today["modelOutputs"] as? Record ?? [:]
        let modelUnclassified = today["modelUnclassifiedTokens"] as? Record ?? [:]
        var perModel: Record = [:]
        for (model, rawTok) in models {
            let tok = int64Value(rawTok)
            guard tok > 0 else { continue }
            var row: Record = [
                "tokens": tok,
                "cost": doubleValue(modelCosts[model]),
                "cacheReadTokens": int64Value(modelCacheReads[model]),
                "outputTokens": int64Value(modelOutputs[model]),
                "unclassifiedTokens": int64Value(modelUnclassified[model])
            ]
            let cw = int64Value(modelCacheWrites[model])
            if cw > 0 { row["cacheWriteTokens"] = cw }
            perModel[model] = row
        }

        var next = existing
        var dayEntry: Record = daily.first(where: { $0["date"] as? String == todayKey }) ?? ["date": todayKey]
        dayEntry["date"] = todayKey
        dayEntry["tokens"] = max(int64Value(dayEntry["tokens"]), todayTokens)
        dayEntry["cost"] = max(doubleValue(dayEntry["cost"]), todayCost)
        dayEntry["cacheReadTokens"] = max(int64Value(dayEntry["cacheReadTokens"]), int64Value(today["cacheReadTokens"]))
        dayEntry["cacheWriteTokens"] = max(int64Value(dayEntry["cacheWriteTokens"]), int64Value(today["cacheWriteTokens"]))
        dayEntry["outputTokens"] = max(int64Value(dayEntry["outputTokens"]), int64Value(today["outputTokens"]))
        dayEntry["unclassifiedTokens"] = int64Value(today["unclassifiedTokens"])
        dayEntry["tokenComponentsAvailable"] = true
        dayEntry["perClient"] = perClient
        dayEntry["perModel"] = perModel

        var addedDay = false
        if let idx = daily.firstIndex(where: { $0["date"] as? String == todayKey }) {
            daily[idx] = dayEntry
        } else {
            daily.append(dayEntry)
            daily.sort { ($0["date"] as? String ?? "") < ($1["date"] as? String ?? "") }
            addedDay = true
        }
        next["daily"] = daily

        if var dailyTotals = existing["dailyTotals"] as? [Record] {
            var dt: Record = dailyTotals.first(where: { $0["date"] as? String == todayKey }) ?? ["date": todayKey]
            dt["date"] = todayKey
            dt["tokens"] = dayEntry["tokens"]
            dt["cost"] = dayEntry["cost"]
            if let idx = dailyTotals.firstIndex(where: { $0["date"] as? String == todayKey }) {
                dailyTotals[idx] = dt
            } else {
                dailyTotals.append(dt)
                dailyTotals.sort { ($0["date"] as? String ?? "") < ($1["date"] as? String ?? "") }
            }
            next["dailyTotals"] = dailyTotals
        }

        if let monthWin = windows["month"] as? Record,
           let monthKey = monthWin["key"] as? String, monthKey.count == 7,
           let month = periods["month"] as? Record,
           var monthly = existing["monthly"] as? [Record] {
            let mTok = int64Value(month["totalTokens"])
            let mCost = doubleValue(month["costUsd"])
            if mTok > 0 {
                var mEntry: Record = monthly.first(where: { $0["month"] as? String == monthKey }) ?? ["month": monthKey]
                mEntry["month"] = monthKey
                mEntry["tokens"] = max(int64Value(mEntry["tokens"]), mTok)
                mEntry["cost"] = max(doubleValue(mEntry["cost"]), mCost)
                if let idx = monthly.firstIndex(where: { $0["month"] as? String == monthKey }) {
                    monthly[idx] = mEntry
                } else {
                    monthly.append(mEntry)
                    monthly.sort { ($0["month"] as? String ?? "") < ($1["month"] as? String ?? "") }
                }
                next["monthly"] = monthly
            }
        }

        if var summary = existing["summary"] as? Record {
            if addedDay {
                summary["activeDays"] = int64Value(summary["activeDays"]) + 1
            }
            if let allTime = periods["allTime"] as? Record {
                summary["totalTokens"] = max(int64Value(summary["totalTokens"]), int64Value(allTime["totalTokens"]))
                summary["totalCost"] = max(doubleValue(summary["totalCost"]), doubleValue(allTime["costUsd"]))
            }
            summary["peakDayTokens"] = max(int64Value(summary["peakDayTokens"]), int64Value(dayEntry["tokens"]))
            next["summary"] = summary
        }

        return next
    }

    static func providerDetails(_ records: [Record], accounts: [Account],
                                perClientHistory: [String: [DailyUsagePoint]], now: Int64) -> [ProviderDetail] {
        struct PeriodAcc {
            var tokens: Int64 = 0
            var cost: Double = 0
            var cacheRead: Int64 = 0
            var cacheWrite: Int64 = 0
            var output: Int64 = 0
            var unclassified: Int64 = 0
            var devices: [String: (Int64, Double)] = [:]
            var models: [String: (Int64, Double)] = [:]
        }

        let periodKeys = ["today", "month", "allTime"]
        var accumulators: [String: [PeriodAcc]] = [:]
        var weekAccs: [String: PeriodAcc] = [:]
        var seenDeviceIds = Set<String>()
        var seenLabels = Set<String>()

        for device in records {
            guard let id = device["deviceId"] as? String, !id.isEmpty,
                  seenDeviceIds.insert(id).inserted else { continue }
            let baseLabel = deviceDisplayName(id)
            var label = baseLabel
            var ordinal = 1
            while !seenLabels.insert(label).inserted {
                ordinal += 1
                label = "\(baseLabel) \(ordinal)"
            }
            let stats = (device["periods"] as? Record) ?? device

            // Build unambiguous model -> client lookup from this device's month/allTime clientModels
            var modelOwners: [String: Set<String>] = [:]
            for key in ["month", "allTime", "today"] {
                if let p = stats[key] as? Record, let cm = p["clientModels"] as? Record {
                    for (rawClient, rawModels) in cm {
                        let ck = rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !ck.isEmpty, let mMap = rawModels as? Record else { continue }
                        for modelName in mMap.keys {
                            modelOwners[modelName, default: []].insert(ck)
                        }
                    }
                }
            }

            for (pIndex, key) in periodKeys.enumerated() {
                guard !periodExpired(device, key: key, now: now),
                      let period = stats[key] as? Record,
                      let clients = period["clients"] as? Record else { continue }
                let clientCosts = period["clientCosts"] as? Record ?? [:]
                let cacheReads = period["clientCacheReads"] as? Record ?? [:]
                let cacheWrites = period["clientCacheWrites"] as? Record ?? [:]
                let outputs = period["clientOutputs"] as? Record ?? [:]
                let unclassified = period["clientUnclassifiedTokens"] as? Record ?? [:]
                let clientModels = period["clientModels"] as? Record ?? [:]
                let clientModelCosts = period["clientModelCosts"] as? Record ?? [:]

                for (rawClient, rawTokens) in clients {
                    let clientKey = rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !clientKey.isEmpty else { continue }
                    let tok = int64Value(rawTokens)
                    let cst = doubleValue(clientCosts[rawClient])
                    guard tok > 0 || cst > 0 else { continue }
                    var list = accumulators[clientKey] ?? [PeriodAcc(), PeriodAcc(), PeriodAcc()]
                    var acc = list[pIndex]
                    acc.tokens += tok
                    acc.cost += cst
                    acc.cacheRead += int64Value(cacheReads[rawClient])
                    acc.cacheWrite += int64Value(cacheWrites[rawClient])
                    acc.output += int64Value(outputs[rawClient])
                    acc.unclassified += int64Value(unclassified[rawClient])
                    let prevDev = acc.devices[label] ?? (0, 0)
                    acc.devices[label] = (prevDev.0 + tok, prevDev.1 + cst)

                    if let mMap = clientModels[rawClient] as? Record {
                        let mCostMap = clientModelCosts[rawClient] as? Record ?? [:]
                        for (modelName, rawMTok) in mMap {
                            let mTok = int64Value(rawMTok)
                            let mCost = doubleValue(mCostMap[modelName])
                            guard mTok > 0 || mCost > 0 else { continue }
                            let prevMod = acc.models[modelName] ?? (0, 0)
                            acc.models[modelName] = (prevMod.0 + mTok, prevMod.1 + mCost)
                        }
                    }
                    list[pIndex] = acc
                    accumulators[clientKey] = list
                }
            }

            // Rolling 7-day accumulation per provider for this device
            let (startKey, todayKey) = sevenDayWindow(for: device, now: now)
            var historyToday: Record?

            func accumulateHistoryDay(_ entry: Record) {
                var activeClients = Set<String>()
                if let perClient = entry["perClient"] as? Record {
                    for (rawClient, rawVal) in perClient {
                        guard let dict = rawVal as? Record else { continue }
                        let ck = rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !ck.isEmpty else { continue }
                        let tok = int64Value(dict["tokens"])
                        let cst = doubleValue(dict["cost"])
                        guard tok > 0 || cst > 0 else { continue }
                        activeClients.insert(ck)
                        var acc = weekAccs[ck] ?? PeriodAcc()
                        acc.tokens += tok
                        acc.cost += cst
                        acc.cacheRead += int64Value(dict["cacheReadTokens"])
                        acc.cacheWrite += int64Value(dict["cacheWriteTokens"])
                        acc.output += int64Value(dict["outputTokens"])
                        acc.unclassified += int64Value(dict["unclassifiedTokens"])
                        let prevDev = acc.devices[label] ?? (0, 0)
                        acc.devices[label] = (prevDev.0 + tok, prevDev.1 + cst)
                        weekAccs[ck] = acc
                    }
                }
                if let perModel = entry["perModel"] as? Record {
                    for (modelName, rawVal) in perModel {
                        guard let dict = rawVal as? Record else { continue }
                        let mTok = int64Value(dict["tokens"])
                        let mCost = doubleValue(dict["cost"])
                        guard mTok > 0 || mCost > 0 else { continue }
                        let owners = (modelOwners[modelName] ?? []).intersection(activeClients)
                        let owner: String?
                        if owners.count == 1 {
                            owner = owners.first
                        } else if activeClients.count == 1 {
                            owner = activeClients.first
                        } else {
                            owner = nil
                        }
                        if let owner {
                            var acc = weekAccs[owner] ?? PeriodAcc()
                            let prevMod = acc.models[modelName] ?? (0, 0)
                            acc.models[modelName] = (prevMod.0 + mTok, prevMod.1 + mCost)
                            weekAccs[owner] = acc
                        }
                    }
                }
            }

            if let recent = device["recentDaily"] as? [Record] {
                for entry in recent {
                    guard let date = entry["date"] as? String else { continue }
                    if date == todayKey {
                        historyToday = entry
                        continue
                    }
                    guard date >= startKey && date < todayKey else { continue }
                    accumulateHistoryDay(entry)
                }
            }

            let liveToday = periodExpired(device, key: "today", now: now) ? nil : (stats["today"] as? Record)
            let liveTokens = int64Value(liveToday?["totalTokens"])
            let histTodayTokens = int64Value(historyToday?["tokens"])
            if let liveToday, liveTokens >= histTodayTokens,
               let clients = liveToday["clients"] as? Record {
                let clientCosts = liveToday["clientCosts"] as? Record ?? [:]
                let cacheReads = liveToday["clientCacheReads"] as? Record ?? [:]
                let cacheWrites = liveToday["clientCacheWrites"] as? Record ?? [:]
                let outputs = liveToday["clientOutputs"] as? Record ?? [:]
                let unclassified = liveToday["clientUnclassifiedTokens"] as? Record ?? [:]
                let clientModels = liveToday["clientModels"] as? Record ?? [:]
                let clientModelCosts = liveToday["clientModelCosts"] as? Record ?? [:]
                for (rawClient, rawTokens) in clients {
                    let ck = rawClient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !ck.isEmpty else { continue }
                    let tok = int64Value(rawTokens)
                    let cst = doubleValue(clientCosts[rawClient])
                    guard tok > 0 || cst > 0 else { continue }
                    var acc = weekAccs[ck] ?? PeriodAcc()
                    acc.tokens += tok
                    acc.cost += cst
                    acc.cacheRead += int64Value(cacheReads[rawClient])
                    acc.cacheWrite += int64Value(cacheWrites[rawClient])
                    acc.output += int64Value(outputs[rawClient])
                    acc.unclassified += int64Value(unclassified[rawClient])
                    let prevDev = acc.devices[label] ?? (0, 0)
                    acc.devices[label] = (prevDev.0 + tok, prevDev.1 + cst)
                    if let mMap = clientModels[rawClient] as? Record {
                        let mCostMap = clientModelCosts[rawClient] as? Record ?? [:]
                        for (modelName, rawMTok) in mMap {
                            let mTok = int64Value(rawMTok)
                            let mCost = doubleValue(mCostMap[modelName])
                            guard mTok > 0 || mCost > 0 else { continue }
                            let prevMod = acc.models[modelName] ?? (0, 0)
                            acc.models[modelName] = (prevMod.0 + mTok, prevMod.1 + mCost)
                        }
                    }
                    weekAccs[ck] = acc
                }
            } else if let historyToday {
                accumulateHistoryDay(historyToday)
            }
        }

        // Also ensure every provider that has an active account appears even if 0 usage yet.
        var accountKeys = Set<String>()
        for account in accounts {
            let prefix = account.id.split(separator: ":").first.map { String($0).lowercased() } ?? account.name.lowercased()
            guard !prefix.isEmpty else { continue }
            accountKeys.insert(prefix)
            if accumulators[prefix] == nil {
                accumulators[prefix] = [PeriodAcc(), PeriodAcc(), PeriodAcc()]
            }
        }

        func buildPeriod(_ acc: PeriodAcc) -> ProviderPeriod {
            let accounted = acc.cacheRead + acc.cacheWrite + acc.output + acc.unclassified
            let input = acc.tokens > accounted ? acc.tokens - accounted : 0
            return ProviderPeriod(
                tokens: acc.tokens,
                cost: acc.cost,
                inputTokens: input,
                outputTokens: acc.output,
                cacheReadTokens: acc.cacheRead,
                cacheWriteTokens: acc.cacheWrite,
                devices: sortedUsageRows(acc.devices),
                models: sortedUsageRows(acc.models, limit: 20)
            )
        }

        let todayKey = dayKey(Date(timeIntervalSince1970: Double(now)))
        var details: [ProviderDetail] = []
        for (key, list) in accumulators {
            let builtPeriods = list.map(buildPeriod)
            let builtWeek = buildPeriod(weekAccs[key] ?? list[0])

            var daily = perClientHistory[key] ?? []
            if builtPeriods[0].tokens > 0 {
                if let idx = daily.firstIndex(where: { $0.day == todayKey }) {
                    daily[idx] = DailyUsagePoint(
                        day: todayKey,
                        tokens: max(daily[idx].tokens, builtPeriods[0].tokens),
                        cost: max(daily[idx].cost, builtPeriods[0].cost)
                    )
                } else if !daily.isEmpty {
                    daily.append(DailyUsagePoint(day: todayKey, tokens: builtPeriods[0].tokens, cost: builtPeriods[0].cost))
                    daily.sort { $0.day < $1.day }
                    if daily.count > 30 { daily = Array(daily.suffix(30)) }
                }
            }

            let last30Tokens: Int64
            let last30Cost: Double
            if !daily.isEmpty {
                last30Tokens = daily.reduce(0) { $0 + $1.tokens }
                last30Cost = daily.reduce(0) { $0 + $1.cost }
            } else {
                last30Tokens = builtPeriods[1].tokens
                last30Cost = builtPeriods[1].cost
            }
            details.append(ProviderDetail(
                key: key,
                name: providerDisplayName(key),
                periods: builtPeriods,
                weekPeriod: builtWeek,
                last30DaysTokens: last30Tokens,
                last30DaysCost: last30Cost,
                daily: daily
            ))
        }

        return details.sorted { a, b in
            let aHasAcc = accountKeys.contains(a.key)
            let bHasAcc = accountKeys.contains(b.key)
            if aHasAcc != bHasAcc { return aHasAcc }
            if a.periods[1].tokens != b.periods[1].tokens { return a.periods[1].tokens > b.periods[1].tokens }
            if a.periods[2].tokens != b.periods[2].tokens { return a.periods[2].tokens > b.periods[2].tokens }
            return a.name < b.name
        }
    }
}
