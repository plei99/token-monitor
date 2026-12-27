import Foundation
import Darwin

// The daemon already owns refresh cadence. Missing or malformed responses produce
// no update so the Hub can retain a previous successful observation.
func collectAdditionalLimits(settings: [String: Any], credentials: [String: Any]) -> [[String: Any]] {
    AdditionalQuotas.collect(settings, credentials, ProcessInfo.processInfo.environment,
                             fetch: { endpoint, token in
                                 LiveQuota.get(endpoint.rawValue, ["Authorization": "Bearer " + token])
                             }, cli: AdditionalQuotas.runAgy, useCache: true)
}

enum AdditionalQuotas {
    typealias Object = [String: Any]
    typealias Fetch = (Endpoint, String) -> Object?
    typealias CLI = ([String]) -> String?

    enum Endpoint: String {
        case kimi = "https://api.kimi.com/coding/v1/usages"
        case deepseek = "https://api.deepseek.com/user/balance"
        case zai = "https://api.z.ai/api/monitor/usage/quota/limit"
        case bigmodel = "https://open.bigmodel.cn/api/monitor/usage/quota/limit"
        case zaiBalance = "https://api.z.ai/api/biz/account/query-customer-account-report"
        case bigmodelBalance = "https://open.bigmodel.cn/api/biz/account/query-customer-account-report"
        case openRouterKey = "https://openrouter.ai/api/v1/key"
        case openRouterCredits = "https://openrouter.ai/api/v1/credits"
    }

    // MARK: - Agy Caching & Activity Tracking

    private struct BinaryIdentity: Equatable, Hashable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func read(_ rawPath: String) -> BinaryIdentity? {
            let resolved = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
            var st = stat()
            guard stat(resolved, &st) == 0 else { return nil }
            return BinaryIdentity(
                path: resolved,
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private struct AgyCapability {
        let capable: Bool
        let supportsLogFile: Bool
    }

    private struct AgyEmailEntry {
        let binary: BinaryIdentity
        let authFingerprint: String
        let email: String
        let expiresAt: TimeInterval
    }

    private struct AgyUsageCacheEntry {
        let binary: BinaryIdentity
        let authFingerprint: String
        let activityEventToken: UInt64
        let activityStatFingerprint: String
        let fetchedAtUptime: TimeInterval
        let earliestFutureReset: Date?
        let reading: Object
    }

    private static let agyCacheLock = NSLock()
    private static var agyCapabilityCache = [BinaryIdentity: AgyCapability]()
    private static var agyEmailCache: AgyEmailEntry?
    private static var agyUsageCache: AgyUsageCacheEntry?
    private static var antigravityEventToken: UInt64 = 0
    private static var lastAgyPollEndUptime: TimeInterval = 0

    // Subscribe once to FSEvent-driven Antigravity activity notifications emitted by ClientActivityWatcher
    // (if compiled in the same binary) without creating a compile-time dependency across targets.
    // Ignore delayed FSEvents (1s latency) triggered by our own `agy usage --json` execution.
    private static let activityObserver: NSObjectProtocol = {
        NotificationCenter.default.addObserver(
            forName: Notification.Name("kelvin.antigravity.activity"),
            object: nil,
            queue: nil
        ) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            agyCacheLock.lock()
            if now - lastAgyPollEndUptime >= 3.0 {
                antigravityEventToken &+= 1
            }
            agyCacheLock.unlock()
        }
    }()

    private static func currentAntigravityEventToken() -> UInt64 {
        _ = activityObserver
        agyCacheLock.lock()
        let token = antigravityEventToken
        agyCacheLock.unlock()
        return token
    }

    private static func statToken(_ path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0 else { return "-" }
        return "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    private static func agyAuthFingerprint() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cliRoot = home + "/.gemini/antigravity-cli"
        let paths = [
            cliRoot + "/settings.json",
            cliRoot + "/cache/acp-auth-state.json",
            cliRoot + "/installation_id",
            cliRoot + "/jetski_state.pbtxt",
            cliRoot + "/antigravity-oauth-token"
        ]
        return paths.map { statToken($0) }.joined(separator: "|")
    }

    private static func antigravityActivityFingerprint() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var parts = [
            statToken(home + "/.config/tokscale/antigravity-cache"),
            statToken(home + "/.gemini/antigravity/conversations"),
            statToken(home + "/.gemini/antigravity-cli/conversations"),
            statToken(home + "/.gemini/antigravity-cli/conversation_summaries.db-wal"),
            statToken(home + "/.gemini/antigravity-cli/conversation_summaries.db")
        ]
        let t3Root = home + "/.t3/userdata/providers/antigravity"
        parts.append(statToken(t3Root))
        if let subdirs = try? FileManager.default.contentsOfDirectory(atPath: t3Root) {
            for sub in subdirs.sorted() where !sub.hasPrefix(".") {
                let acp = t3Root + "/" + sub + "/antigravity-acp"
                parts.append(sub + "=" + statToken(acp + "/conversations"))
                parts.append(sub + ".wal=" + statToken(acp + "/conversation_summaries.db-wal"))
                parts.append(sub + ".db=" + statToken(acp + "/conversation_summaries.db"))
            }
        }
        return parts.joined(separator: "|")
    }

    private static func resolveAgyExecutable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    private static func cachedSupportsLogFile(for identity: BinaryIdentity?) -> Bool {
        guard let identity else { return false }
        agyCacheLock.lock()
        let supported = agyCapabilityCache[identity]?.supportsLogFile ?? false
        agyCacheLock.unlock()
        return supported
    }

    // MARK: - Formatting & Parsing Helpers

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite { return n.doubleValue }
        if let s = value as? String, let n = Double(s), n.isFinite { return n }
        return nil
    }

    private static func parseISO(_ value: Any?) -> Date? {
        let format = ISO8601DateFormatter()
        if let timestamp = number(value), timestamp > 0, timestamp < 100_000_000_000_000 {
            return Date(timeIntervalSince1970: timestamp >= 1e11 ? timestamp / 1000 : timestamp)
        }
        guard let s = value as? String else { return nil }
        if let date = format.date(from: s) { return date }
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: s)
    }

    private static func iso(_ value: Any?) -> String? {
        parseISO(value).map { ISO8601DateFormatter().string(from: $0) }
    }

    private static func meter(_ kind: String, _ label: String, _ used: Double, _ reset: Any?, _ minutes: Double? = nil) -> Object {
        let percent = min(100, max(0, used))
        var row: Object = ["kind": kind, "label": label, "usedPercent": percent,
                           "remainingPercent": 100 - percent, "showMeter": true]
        row["resetsAt"] = iso(reset)
        row["windowMinutes"] = minutes
        return row
    }

    // MARK: - Collection

    static func collect(_ settings: Object, _ credentials: Object, _ environment: [String: String],
                        fetch: @escaping Fetch, cli: @escaping CLI, useCache: Bool = false) -> [Object] {
        guard settings["limitsEnabled"] as? Bool != false else { return [] }
        let enabled = selectedQuotaProviders(settings)
        let stored = credentials["providers"] as? Object ?? [:]
        // Shared monotonic deadline enforced before Antigravity and before every HTTP fetch.
        let deadline = ProcessInfo.processInfo.systemUptime + 26

        var tasks = [() -> [Object]]()

        if enabled.contains("antigravity"), settings["antigravityQuotaSource"] as? String != "oauth" {
            tasks.append {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return [] }
                if let reading = antigravity(cli, useCache: useCache, deadline: deadline) {
                    return [reading]
                }
                return []
            }
        }

        let providers = [
            ("kimi", ["KIMI_CODE_API_KEY"]),
            ("deepseek", ["DEEPSEEK_API_KEY", "DEEPSEEK_KEY"]),
            ("zai", ["ZAI_API_KEY", "Z_AI_API_KEY", "GLM_API_KEY", "ZHIPU_API_KEY"]),
            ("openrouter", ["TOKEN_MONITOR_OPENROUTER_API_KEY", "OPENROUTER_API_KEY"])
        ]

        for (provider, names) in providers where enabled.contains(provider) {
            let config = stored[provider] as? Object ?? [:]
            var keys = [(String, String)]()
            var seen = Set<String>()
            func add(_ value: Any?, _ region: Any? = nil, enabled: Bool = true) {
                guard let raw = value as? String else { return }
                let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, key.utf8.count <= 4096,
                      key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), seen.insert(key).inserted, enabled else { return }
                keys.append((key, region as? String ?? "global"))
            }
            for slot in (config["accountSlots"] as? [Object] ?? []).prefix(21) {
                guard let values = slot["values"] as? Object else { continue }
                add(values[provider + "ApiKey"], values["zaiApiRegion"], enabled: slot["enabled"] as? Bool != false)
            }
            if provider == "openrouter", let profiles = config["profiles"] as? [String: Object] {
                for name in profiles.keys.sorted().prefix(21) {
                    add(profiles[name]?["apiKey"], enabled: profiles[name]?["enabled"] as? Bool != false)
                }
            }
            add(config["apiKey"], settings["zaiApiRegion"])
            let region = ["TOKEN_MONITOR_ZAI_API_REGION","ZAI_API_REGION","Z_AI_API_REGION","Z_AI_API_HOST","ZAI_API_HOST"]
                .compactMap { environment[$0] }.first(where: { !$0.isEmpty })
            add(names.compactMap { environment[$0] }.first(where: { !$0.isEmpty }), region)

            let capturedKeys = keys
            tasks.append {
                var rows = [Object]()
                for (token, region) in capturedKeys where ProcessInfo.processInfo.systemUptime < deadline {
                    var windows = [Object]()
                    switch provider {
                    case "kimi":
                        if ProcessInfo.processInfo.systemUptime < deadline, let body = fetch(.kimi, token) {
                            windows = kimi(body)
                        }
                    case "deepseek":
                        if ProcessInfo.processInfo.systemUptime < deadline, let body = fetch(.deepseek, token),
                           let balance = deepseek(body) {
                            windows = [balance]
                        }
                    case "zai":
                        let cn: Bool
                        switch region.lowercased() {
                        case "global", "api.z.ai", "https://api.z.ai": cn = false
                        case "bigmodel-cn", "bigmodel", "cn", "china", "open.bigmodel.cn", "https://open.bigmodel.cn": cn = true
                        default: continue // Never reroute an unrecognized regional credential.
                        }
                        if ProcessInfo.processInfo.systemUptime < deadline, let body = fetch(cn ? .bigmodel : .zai, token) {
                            windows = zai(body)
                        }
                        if ProcessInfo.processInfo.systemUptime < deadline,
                           let body = fetch(cn ? .bigmodelBalance : .zaiBalance, token),
                           let data = body["data"] as? Object, let amount = number(data["availableBalance"]) {
                            windows.append(["kind":"billing", "label":"Balance", "metric":"credits",
                                            "remaining":max(0, amount), "currency":cn ? "CNY" : "USD"])
                        }
                    case "openrouter":
                        let keyBody = ProcessInfo.processInfo.systemUptime < deadline ? fetch(.openRouterKey, token) : nil
                        let creditsBody = ProcessInfo.processInfo.systemUptime < deadline ? fetch(.openRouterCredits, token) : nil
                        windows = openRouter(keyBody, creditsBody)
                    default: break
                    }
                    guard !windows.isEmpty else { continue }
                    var row: Object = ["provider":provider, "source":"api", "status":"ok", "accountKey":LiveQuota.key(provider, token),
                                       "updatedAt":ISO8601DateFormatter().string(from: Date()), "windows":windows]
                    if let credit = windows.first(where: { $0["metric"] as? String == "credits" }),
                       let amount = credit["remaining"] as? Double, let currency = credit["currency"] as? String {
                        row["balance"] = ["amount":amount, "currency":currency] as Object
                    }
                    rows.append(row)
                }
                return rows
            }
        }

        guard !tasks.isEmpty else { return [] }

        // Run providers concurrently in production (useCache == true, thread-safe LiveQuota.get/runAgy).
        // Keep unit tests with non-Sendable fixture closures (useCache == false) free of data races.
        if useCache && tasks.count > 1 {
            let group = DispatchGroup()
            let slotLock = NSLock()
            var slots = Array(repeating: [Object](), count: tasks.count)
            let queue = DispatchQueue.global(qos: .utility)
            for (index, work) in tasks.enumerated() {
                group.enter()
                queue.async {
                    let result = work()
                    slotLock.lock()
                    slots[index] = result
                    slotLock.unlock()
                    group.leave()
                }
            }
            group.wait()
            return slots.flatMap { $0 }
        }

        return tasks.flatMap { $0() }
    }

    // MARK: - Provider Parsers

    private static func deepseek(_ body: Object) -> Object? {
        let values = (body["balance_infos"] as? [Object] ?? []).compactMap { row -> (String, Double)? in
            guard let currency = row["currency"] as? String, currency.range(of: "^[A-Z]{3}$", options:.regularExpression) != nil,
                  let amount = number(row["total_balance"]), let _ = number(row["topped_up_balance"]) else { return nil }
            return (currency, amount)
        }
        guard let best = values.filter({ $0.1 > 0 }).sorted(by: { a,b in
            a.1 != b.1 ? a.1 > b.1 : a.0 == "USD" && b.0 != "USD"
        }).first ?? values.first(where: { $0.0 == "USD" }) ?? values.first else { return nil }
        return ["kind":"billing", "label":"Balance", "metric":"credits", "remaining":best.1, "currency":best.0]
    }

    private static func openRouter(_ key: Object?, _ credits: Object?) -> [Object] {
        var windows = [Object]()
        if let info = key?["data"] as? Object, let cap = number(info["limit"]), cap > 0 {
            let period = info["limit_reset"] as? String ?? ""
            let field = ["monthly", "weekly", "daily"].contains(period) ? "usage_" + period : "usage"
            var used: Double?
            if let left = number(info["limit_remaining"]) { used = max(0, cap - left) }
            else if let amount = number(info[field]), let extra = info["include_byok_in_limit"] as? Bool == true
                        ? number(info["byok_" + field]) : 0 { used = max(0, amount) + max(0, extra) }
            if let used, used.isFinite {
                let kind = period == "daily" ? "session" : period == "weekly" ? "weekly" : "billing"
                let name = field == "usage" ? "API key limit" : period.capitalized + " limit"
                var row = meter(kind, name, 100 * used / cap, nil)
                row["limit"] = cap; row["used"] = used; row["remaining"] = max(0, cap - used)
                windows.append(row)
            }
        }
        if let info = credits?["data"] as? Object, let amount = number(info["total_credits"]), amount >= 0,
           let spent = number(info["total_usage"]), spent >= 0 {
            windows.append(["kind":"billing", "metric":"credits", "label":"Credits", "currency":"USD",
                            "used":spent, "limit":amount, "remaining":max(0, amount - spent)])
        }
        return windows
    }

    private static func zai(_ body: Object) -> [Object] {
        guard let data = body["data"] as? Object, let limits = data["limits"] as? [Object] else { return [] }
        if let code = number(body["code"]), code != 200 && code != 0 { return [] }
        var token = [(Double, Double, String?)]()
        var windows = [Object]()
        for limit in limits {
            let type = (limit["type"] ?? limit["limit_type"]) as? String
            let reset = iso(limit["nextResetTime"] ?? limit["next_reset_time"])
            var percent = number(limit["percentage"] ?? limit["usedPercent"] ?? limit["used_percent"])
            if let cap = number(limit["usage"]), cap > 0 {
                let used = number(limit["currentValue"] ?? limit["current_value"])
                let remaining = number(limit["remaining"])
                if used != nil || remaining != nil {
                    percent = 100 * max(used ?? 0, cap - (remaining ?? cap)) / cap
                }
            }
            guard let percent else { continue }
            if type == "TIME_LIMIT" { windows.append(meter("billing", "MCP", percent, reset)) }
            if type == "CREDIT_LIMIT" || type == "TOKENS_LIMIT" {
                let unit = number(limit["unit"]) ?? 0
                let minutes = (number(limit["number"]) ?? 0) * ([1.0:1440.0, 3:60, 5:1, 6:10080][unit] ?? 0)
                token.append((minutes > 0 ? minutes : .infinity, percent, reset))
            }
        }
        token.sort { $0.0 < $1.0 }
        if let last = token.last, token.count > 1 || last.0 > 360 {
            windows.insert(meter("weekly", "Weekly", last.1, last.2, last.0.isFinite ? last.0 : nil), at: 0)
        }
        if let first = token.first, token.count > 1 || first.0 <= 360 {
            windows.insert(meter("session", "5-hour", first.1, first.2, first.0.isFinite ? first.0 : nil), at: 0)
        }
        return windows
    }

    private static func kimi(_ response: Object) -> [Object] {
        let body = response["data"] as? Object ?? response
        var windows = [Object]()
        var seen = Set<String>()
        func append(_ row: Object, _ kind: String, _ minutes: Double?, ratio: Bool = false) {
            var used: Double?
            if ratio {
                if let fraction = number(row["used_ratio"] ?? row["usedRatio"]), fraction >= 0 { used = fraction * 100 }
            } else {
                let cap = number(row["limit"] ?? row["total"] ?? row["quota"])
                if let cap, cap > 0, let amount = number(row["used"] ?? row["usedValue"] ?? row["currentValue"]) {
                    used = 100 * amount / cap
                } else if let cap, cap > 0, let left = number(row["remaining"]) {
                    used = 100 * (cap - left) / cap
                } else {
                    used = number(row["usedPercent"] ?? row["used_percent"] ?? row["percentage"] ?? row["percent"])
                }
            }
            guard let used, seen.insert(kind).inserted else { return }
            let label = kind == "session" ? "5-hour" : kind == "weekly" ? "Weekly" : "Monthly"
            let reset = row["reset_time"] ?? row["resetTime"] ?? row["reset_at"] ?? row["resetAt"]
            windows.append(meter(kind, label, used, reset, minutes))
        }
        if let usage = body["usage"] as? Object {
            let hourly = ((usage["name"] as? String) ?? "").lowercased().contains("hour")
            append(usage, hourly ? "session" : "weekly", hourly ? 300 : 10080)
        }
        for item in body["limits"] as? [Object] ?? [] {
            let window = item["window"] as? Object ?? [:]
            let unit = ((window["timeUnit"] ?? window["time_unit"]) as? String ?? "").uppercased()
            let factor: Double = unit.contains("MIN") ? 1 : unit.contains("HOUR") ? 60 : unit.contains("DAY") ? 1440 : 0
            let minutes = (number(window["duration"]) ?? 0) * factor
            append(item["detail"] as? Object ?? item, minutes > 0 && minutes <= 360 ? "session" : "weekly",
                   minutes > 0 ? minutes : nil)
        }
        if let pools = body["usages"] as? [String: Object] {
            if let row = pools["limit_5h"] { append(row, "session", 300, ratio: true) }
            if let row = pools["limit_month_total"] { append(row, "billing", nil, ratio: true) }
        }
        return windows
    }

    // MARK: - Antigravity CLI

    private static func parseVerifiedAgyEmail(_ authOutput: String?) -> String? {
        guard let auth = authOutput?.trimmingCharacters(in: .whitespacesAndNewlines),
              auth.range(of: #"^Signed in as [^@\s]+@[^@\s]+ \(Google OAuth\)\.?$"#, options: .regularExpression) != nil else {
            return nil
        }
        let parts = auth.split(separator: " ")
        guard parts.count >= 4 else { return nil }
        return parts[3].lowercased()
    }

    private static func parseAgyUsage(_ output: String, email: String) -> (reading: Object, earliestFutureReset: Date?)? {
        guard let response = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? Object,
              response["status"] as? String == "SUCCESS", number(response["num_turns"]) == 0,
              (response["conversation_id"] as? String ?? "").isEmpty,
              let command = response["command"] as? Object, let data = command["data"] as? Object,
              let groups = data["groups"] as? [Object] else { return nil }
        var windows = [Object]()
        let now = Date()
        var earliestFutureReset: Date?
        for group in groups {
            let rawName = group["name"] as? String ?? "Quota"
            let clean = rawName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " +._/-".contains($0)) }
            let lowerName = clean.lowercased()
            if lowerName.contains("claude") || lowerName.contains("gpt") { continue }
            let label = clean == "Gemini Models" ? "Gemini" : String(clean.prefix(25))
            for bucket in group["buckets"] as? [Object] ?? [] {
                guard bucket["disabled"] as? Bool != true, let fraction = number(bucket["remaining_fraction"]),
                      let type = (bucket["window"] ?? bucket["id"]) as? String else { continue }
                let kind = type.lowercased().replacingOccurrences(of: "_", with: "-")
                let weekly = kind == "weekly" || kind.hasSuffix("-weekly")
                guard weekly || ["session","5h","5-hour","five-hour"].contains(where: { kind == $0 || kind.hasSuffix("-" + $0) }) else { continue }
                if let resetDate = parseISO(bucket["reset_time"]), resetDate > now {
                    if earliestFutureReset == nil || resetDate < earliestFutureReset! {
                        earliestFutureReset = resetDate
                    }
                }
                windows.append(meter(weekly ? "weekly" : "session", label + (weekly ? " weekly" : " 5-hour"),
                                     (1 - fraction) * 100, bucket["reset_time"], weekly ? 10080 : 300))
            }
        }
        guard !windows.isEmpty else { return nil }
        let reading: Object = [
            "provider": "antigravity",
            "accountKey": LiveQuota.key("antigravity", email),
            "updatedAt": ISO8601DateFormatter().string(from: now),
            "windows": windows,
            "source": "cli",
            "sourceDetail": "cli",
            "status": "ok"
        ]
        return (reading, earliestFutureReset)
    }

    // Explicit usage subcommand only. Older builds can turn a slash command into
    // a paid model request. Likewise never run interactive login.
    private static func antigravity(_ cli: @escaping CLI, useCache: Bool, deadline: TimeInterval) -> Object? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }

        if !useCache {
            guard let version = cli(["--version"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil,
                  version.compare("1.5.22", options: .numeric) != .orderedAscending,
                  let help = cli(["help", "login"]),
                  help.range(of: #"(?m)^\s*--status\b"#, options: .regularExpression) != nil,
                  let email = parseVerifiedAgyEmail(cli(["login", "--status"])),
                  let output = cli(["usage", "--json"]) else { return nil }
            return parseAgyUsage(output, email: email)?.reading
        }

        // Cached production path: gate on binary identity, auth fingerprint, and Antigravity activity.
        guard let executablePath = resolveAgyExecutable(),
              let binaryIdentity = BinaryIdentity.read(executablePath) else { return nil }

        let authFP = agyAuthFingerprint()
        let eventToken = currentAntigravityEventToken()
        let activityFP = antigravityActivityFingerprint()
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let nowWall = Date()

        // 1. Activity-gated usage cache (15 min TTL while idle and before any window reset).
        agyCacheLock.lock()
        let cachedUsage = agyUsageCache
        let cachedCap = agyCapabilityCache[binaryIdentity]
        let cachedEmailEntry = agyEmailCache
        agyCacheLock.unlock()

        if let entry = cachedUsage,
           entry.binary == binaryIdentity,
           entry.authFingerprint == authFP,
           nowUptime - entry.fetchedAtUptime < 900,
           entry.activityEventToken == eventToken,
           entry.activityStatFingerprint == activityFP,
           (entry.earliestFutureReset == nil || nowWall < entry.earliestFutureReset!) {
            return entry.reading
        }

        // 2. Binary capability check (cached per resolved executable stat).
        let capability: AgyCapability
        if let cachedCap {
            capability = cachedCap
        } else {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            guard let version = cli(["--version"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else { return nil }
            let versionOK = version.compare("1.5.22", options: .numeric) != .orderedAscending
            var statusOK = false
            var logFileOK = false
            if versionOK {
                guard let help = cli(["help", "login"]) else { return nil }
                statusOK = help.range(of: #"(?m)^\s*--status\b"#, options: .regularExpression) != nil
                if statusOK, let globalHelp = cli(["--help"]) {
                    logFileOK = globalHelp.range(of: #"(?m)^\s*--log-file\b"#, options: .regularExpression) != nil
                }
            }
            let probed = AgyCapability(capable: versionOK && statusOK, supportsLogFile: logFileOK)
            agyCacheLock.lock()
            if agyCapabilityCache.count >= 8 { agyCapabilityCache.removeAll() }
            agyCapabilityCache[binaryIdentity] = probed
            agyCacheLock.unlock()
            capability = probed
        }
        guard capability.capable else { return nil }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }

        // 3. Cached verified email (60 min TTL). Always confirm Google OAuth sign-in
        // BEFORE invoking `usage --json` so signed-out hosts never spawn the usage probe.
        let cachedEmail: String? = {
            guard let entry = cachedEmailEntry,
                  entry.binary == binaryIdentity,
                  entry.authFingerprint == authFP,
                  nowUptime < entry.expiresAt else { return nil }
            return entry.email
        }()

        let verifiedEmail: String
        if let cachedEmail {
            verifiedEmail = cachedEmail
        } else {
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  let verified = parseVerifiedAgyEmail(cli(["login", "--status"])) else { return nil }
            verifiedEmail = verified
            agyCacheLock.lock()
            agyEmailCache = AgyEmailEntry(
                binary: binaryIdentity,
                authFingerprint: authFP,
                email: verified,
                expiresAt: ProcessInfo.processInfo.systemUptime + 3600
            )
            agyCacheLock.unlock()
        }

        guard ProcessInfo.processInfo.systemUptime < deadline,
              let output = cli(["usage", "--json"]),
              let parsed = parseAgyUsage(output, email: verifiedEmail) else {
            agyCacheLock.lock()
            lastAgyPollEndUptime = ProcessInfo.processInfo.systemUptime
            agyCacheLock.unlock()
            return nil
        }

        // Snapshot activity AFTER `agy usage --json` finishes and record completion time
        // so delayed FSEvents from `agy`'s own DB/log writes do not self-invalidate the cache.
        let pollEndUptime = ProcessInfo.processInfo.systemUptime
        agyCacheLock.lock()
        lastAgyPollEndUptime = pollEndUptime
        let postEventToken = antigravityEventToken
        agyCacheLock.unlock()
        let postActivityFP = antigravityActivityFingerprint()
        let postAuthFP = agyAuthFingerprint()

        agyCacheLock.lock()
        agyUsageCache = AgyUsageCacheEntry(
            binary: binaryIdentity,
            authFingerprint: postAuthFP,
            activityEventToken: postEventToken,
            activityStatFingerprint: postActivityFP,
            fetchedAtUptime: ProcessInfo.processInfo.systemUptime,
            earliestFutureReset: parsed.earliestFutureReset,
            reading: parsed.reading
        )
        agyCacheLock.unlock()

        return parsed.reading
    }

    static func runAgy(_ arguments: [String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let executable = resolveAgyExecutable() else { return nil }
        let identity = BinaryIdentity.read(executable)

        let effectiveArgs: [String]
        if (arguments.first == "usage" || arguments.first == "login"), cachedSupportsLogFile(for: identity) {
            effectiveArgs = ["--log-file", "/dev/null"] + arguments
        } else {
            effectiveArgs = arguments
        }

        let timeoutSeconds: TimeInterval
        switch arguments.first {
        case "usage": timeoutSeconds = 25
        case "login": timeoutSeconds = 12
        default: timeoutSeconds = 4
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = effectiveArgs
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = ["HOME":home, "PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                               "AGY_CLI_DISABLE_AUTO_UPDATE":"true", "LANG":"en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = (arguments.first == "help" || arguments.first == "--help") ? pipe : FileHandle.nullDevice
        process.standardOutput = pipe
        let input = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(input, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        do { try process.run() } catch { return nil }
        defer { pipe.fileHandleForReading.closeFile() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            let count = Darwin.read(input, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 262144 else { break }
                output.append(buffer, count: count)
            } else if count == 0 {
                if !process.isRunning {
                    return process.terminationStatus == 0 ? String(data: output, encoding: .utf8) : nil
                }
                usleep(20_000)
            } else if errno == EAGAIN {
                var event = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
                _ = poll(&event, 1, 100)
            } else if errno != EINTR { break }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return nil
    }
}
