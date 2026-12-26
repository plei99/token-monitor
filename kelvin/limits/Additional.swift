import Foundation
import Darwin

// The daemon already owns refresh cadence. Missing or malformed responses produce
// no update so the Hub can retain a previous successful observation.
func collectAdditionalLimits(settings: [String: Any], credentials: [String: Any]) -> [[String: Any]] {
    AdditionalQuotas.collect(settings, credentials, ProcessInfo.processInfo.environment,
                             fetch: { endpoint, token in
                                 LiveQuota.get(endpoint.rawValue, ["Authorization": "Bearer " + token])
                             }, cli: AdditionalQuotas.runAgy)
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

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite { return n.doubleValue }
        if let s = value as? String, let n = Double(s), n.isFinite { return n }
        return nil
    }

    private static func iso(_ value: Any?) -> String? {
        let format = ISO8601DateFormatter()
        if let timestamp = number(value), timestamp > 0, timestamp < 100_000_000_000_000 {
            return format.string(from: Date(timeIntervalSince1970: timestamp >= 1e11 ? timestamp / 1000 : timestamp))
        }
        guard let s = value as? String else { return nil }
        if let date = format.date(from: s) { return format.string(from: date) }
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: s).map { format.string(from: $0) }
    }

    private static func meter(_ kind: String, _ label: String, _ used: Double, _ reset: Any?, _ minutes: Double? = nil) -> Object {
        let percent = min(100, max(0, used))
        var row: Object = ["kind": kind, "label": label, "usedPercent": percent,
                           "remainingPercent": 100 - percent, "showMeter": true]
        row["resetsAt"] = iso(reset)
        row["windowMinutes"] = minutes
        return row
    }

    static func collect(_ settings: Object, _ credentials: Object, _ environment: [String: String],
                        fetch: Fetch, cli: CLI) -> [Object] {
        guard settings["limitsEnabled"] as? Bool != false else { return [] }
        let enabled = selectedQuotaProviders(settings)
        let stored = credentials["providers"] as? Object ?? [:]
        var results = [Object]()
        if enabled.contains("antigravity"), settings["antigravityQuotaSource"] as? String != "oauth",
           let reading = antigravity(cli) { results.append(reading) }
        let providers = [
            ("kimi", ["KIMI_CODE_API_KEY"]),
            ("deepseek", ["DEEPSEEK_API_KEY", "DEEPSEEK_KEY"]),
            ("zai", ["ZAI_API_KEY", "Z_AI_API_KEY", "GLM_API_KEY", "ZHIPU_API_KEY"]),
            ("openrouter", ["TOKEN_MONITOR_OPENROUTER_API_KEY", "OPENROUTER_API_KEY"])
        ]
        let deadline = Date().addingTimeInterval(24)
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
            for (token, region) in keys where Date() < deadline {
                var windows = [Object]()
                switch provider {
                case "kimi":
                    if let body = fetch(.kimi, token) { windows = kimi(body) }
                case "deepseek":
                    if let body = fetch(.deepseek, token), let balance = deepseek(body) { windows = [balance] }
                case "zai":
                    let cn: Bool
                    switch region.lowercased() {
                    case "global", "api.z.ai", "https://api.z.ai": cn = false
                    case "bigmodel-cn", "bigmodel", "cn", "china", "open.bigmodel.cn", "https://open.bigmodel.cn": cn = true
                    default: continue // Never reroute an unrecognized regional credential.
                    }
                    if let body = fetch(cn ? .bigmodel : .zai, token) { windows = zai(body) }
                    if let body = fetch(cn ? .bigmodelBalance : .zaiBalance, token),
                       let data = body["data"] as? Object, let amount = number(data["availableBalance"]) {
                        windows.append(["kind":"billing", "label":"Balance", "metric":"credits",
                                        "remaining":max(0, amount), "currency":cn ? "CNY" : "USD"])
                    }
                case "openrouter":
                    windows = openRouter(fetch(.openRouterKey, token), fetch(.openRouterCredits, token))
                default: break
                }
                guard !windows.isEmpty else { continue }
                var row: Object = ["provider":provider, "source":"api", "status":"ok", "accountKey":LiveQuota.key(provider, token),
                                   "updatedAt":ISO8601DateFormatter().string(from: Date()), "windows":windows]
                if let credit = windows.first(where: { $0["metric"] as? String == "credits" }),
                   let amount = credit["remaining"] as? Double, let currency = credit["currency"] as? String {
                    row["balance"] = ["amount":amount, "currency":currency] as Object
                }
                results.append(row)
            }
        }
        return results
    }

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

    // Explicit usage subcommand only. Older builds can turn a slash command into
    // a paid model request. Likewise never run interactive login.
    private static func antigravity(_ cli: CLI) -> Object? {
        guard let version = cli(["--version"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil,
              version.compare("1.5.22", options:.numeric) != .orderedAscending,
              let help = cli(["help","login"]),
              help.range(of: #"(?m)^\s*--status\b"#, options:.regularExpression) != nil,
              let auth = cli(["login","--status"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              auth.range(of: #"^Signed in as [^@\s]+@[^@\s]+ \(Google OAuth\)\.?$"#, options: .regularExpression) != nil,
              let output = cli(["usage","--json"]),
              let response = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? Object,
              response["status"] as? String == "SUCCESS", number(response["num_turns"]) == 0,
              (response["conversation_id"] as? String ?? "").isEmpty,
              let command = response["command"] as? Object, let data = command["data"] as? Object,
              let groups = data["groups"] as? [Object] else { return nil }
        var windows = [Object]()
        for group in groups {
            let rawName = group["name"] as? String ?? "Quota"
            let clean = rawName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " +._/-".contains($0)) }
            let label = clean == "Gemini Models" ? "Gemini" : String(clean.prefix(25))
            for bucket in group["buckets"] as? [Object] ?? [] {
                guard bucket["disabled"] as? Bool != true, let fraction = number(bucket["remaining_fraction"]),
                      let type = (bucket["window"] ?? bucket["id"]) as? String else { continue }
                let kind = type.lowercased().replacingOccurrences(of: "_", with: "-")
                let weekly = kind == "weekly" || kind.hasSuffix("-weekly")
                guard weekly || ["session","5h","5-hour","five-hour"].contains(where: { kind == $0 || kind.hasSuffix("-" + $0) }) else { continue }
                windows.append(meter(weekly ? "weekly" : "session", label + (weekly ? " weekly" : " 5-hour"),
                                     (1 - fraction) * 100, bucket["reset_time"], weekly ? 10080 : 300))
            }
        }
        guard !windows.isEmpty else { return nil }
        return ["provider":"antigravity", "accountKey":LiveQuota.key("antigravity", auth.split(separator: " ")[3].lowercased()),
                "updatedAt":ISO8601DateFormatter().string(from: Date()), "windows":windows,
                "source":"cli", "sourceDetail":"cli", "status":"ok"]
    }

    static func runAgy(_ arguments: [String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let executable = [home + "/.local/bin/agy","/opt/homebrew/bin/agy","/usr/local/bin/agy"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = ["HOME":home, "PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                               "AGY_CLI_DISABLE_AUTO_UPDATE":"true", "LANG":"en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = arguments.first == "help" ? pipe : FileHandle.nullDevice
        process.standardOutput = pipe
        let input = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(input, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        do { try process.run() } catch { return nil }
        defer { pipe.fileHandleForReading.closeFile() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = ProcessInfo.processInfo.systemUptime + (arguments.first == "usage" ? 15 : 4)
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
