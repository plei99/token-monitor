import Foundation
import CryptoKit
import LocalAuthentication
import Security

func selectedQuotaProviders(_ settings: [String: Any]) -> Set<String> {
    let ids = (settings["limitProviders"] as? String)?.components(separatedBy: ",")
        ?? (settings["limitProviders"] as? [String]) ?? ["claude", "codex"]
    return Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
}

// Called off the UI thread on a quota tick. Missing rows mean "no fresh reading".
// The caller keeps the original timestamp of an earlier good sample.
func collectLimits(settings: [String: Any], credentials _: [String: Any]) -> [[String: Any]] {
    guard settings["limitsEnabled"] as? Bool != false else { return [] }
    let ids = selectedQuotaProviders(settings)
    let wantClaude = ids.contains("claude")
    let wantCodex = ids.contains("codex")
    if wantClaude && wantCodex {
        let group = DispatchGroup()
        let lock = NSLock()
        var claudeRow: [String: Any]?
        var codexRow: [String: Any]?
        let queue = DispatchQueue.global(qos: .utility)
        group.enter()
        queue.async {
            let row = LiveQuota.claude()
            lock.lock()
            claudeRow = row
            lock.unlock()
            group.leave()
        }
        group.enter()
        queue.async {
            let row = LiveQuota.codex()
            lock.lock()
            codexRow = row
            lock.unlock()
            group.leave()
        }
        group.wait()
        var rows: [[String: Any]] = []
        if let claudeRow { rows.append(claudeRow) }
        if let codexRow { rows.append(codexRow) }
        return rows
    }
    var rows: [[String: Any]] = []
    if wantClaude, let row = LiveQuota.claude() { rows.append(row) }
    if wantCodex, let row = LiveQuota.codex() { rows.append(row) }
    return rows
}

// Only useful when reconciling *this device's* anonymous CLI reading. A remote
// machine's CLI account cannot be proven by inspecting this machine's login.
func localClaudeAccountKey() -> String? {
    guard let profile = LiveQuota.claudeProfile(), let status = ClaudeUsageProbe.authStatus() else { return nil }
    return LiveQuota.confirmedClaudeKey(profile, status)
}

enum LiveQuota {
    typealias Object = [String: Any]
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let env = ProcessInfo.processInfo.environment
    private static let claudeRoot = env["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
    private static let keychainLock = NSLock()
    private struct CachedClaudeCred {
        let credential: Object
        let expiresAt: TimeInterval
    }
    private static var cachedClaudeCred: CachedClaudeCred?

    // 60-minute in-memory cache for /api/oauth/profile keyed by SHA256(accessToken).
    private struct CachedProfile {
        let profile: Object
        let expiresAt: TimeInterval
    }
    private static let profileCacheLock = NSLock()
    private static var profileCache = [String: CachedProfile]()

    // Single shared strictly isolated ephemeral URLSession for TLS/connection reuse.
    private static let sessionDelegate = QuotaSessionDelegate()
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 6
        config.timeoutIntervalForRequest = 5
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()

    private static func text(_ value: Any?) -> String {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }
    private static func object(_ data: Data?) -> Object? {
        guard let data, data.count <= 2_097_152 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object
    }
    private static func file(_ url: URL) -> Object? {
        guard let meta = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              meta.isRegularFile == true, let size = meta.fileSize, size <= 2_097_152 else { return nil }
        return object(try? Data(contentsOf: url))
    }
    private static func stamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
    private static func reset(_ raw: Any?) -> Date? {
        if let seconds = number(raw), seconds > 0, seconds < 253_402_300_800 {
            return Date(timeIntervalSince1970: seconds)
        }
        let parser = ISO8601DateFormatter()
        if let exact = parser.date(from: text(raw)) { return exact }
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser.date(from: text(raw))
    }
    private static func sha256Hex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Same NUL-delimited digest as the Hub's hashKey and the fork's Codex
    // workspace-aware account keys. Neither raw email nor OAuth token is sent.
    static func key(_ namespace: String, _ seed: String) -> String {
        let digest = SHA256.hash(data: Data("\(namespace)\0\(seed)\0".utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }
    private static func claudeKey(_ account: String, _ org: String) -> String? {
        guard !account.isEmpty, !org.isEmpty else { return nil }
        return key("claude-account", "account:\(account):organization:\(org)")
    }
    static func claudeProfile() -> Object? {
        file((claudeRoot ?? home).appendingPathComponent(".claude.json"))?["oauthAccount"] as? Object
    }
    static func confirmedClaudeKey(_ profile: Object, _ status: Object) -> String? {
        let email = text(status["email"]).lowercased()
        let org = text(status["orgId"])
        let root = claudeRoot ?? home.appendingPathComponent(".claude")
        if let reported = status["configDirectory"] as? String,
           URL(fileURLWithPath: reported).standardizedFileURL.path != root.standardizedFileURL.path { return nil }
        guard status["loggedIn"] as? Bool == true, text(status["authMethod"]) == "claude.ai",
              !email.isEmpty, email == text(profile["emailAddress"]).lowercased(),
              org == text(profile["organizationUuid"]) else { return nil }
        return claudeKey(text(profile["accountUuid"]), org)
    }

    // Login keychains still use the legacy API on macOS. LAContext alone only
    // protects Data Protection items. Fail closed if either UI guard is unavailable.
    private static func claudeKeychain() -> Object? {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        var old = DarwinBoolean(false)
        guard SecKeychainGetUserInteractionAllowed(&old) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        defer { SecKeychainSetUserInteractionAllowed(old.boolValue) }
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "Claude Code-credentials",
            kSecMatchLimit: kSecMatchLimitOne, kSecReturnData: true,
            kSecUseAuthenticationContext: context
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let parsed = object(result as? Data) {
            return parsed
        }
        return claudeKeychainViaSecurity()
    }

    // Ad-hoc signed builds may be rejected by legacy login-keychain ACLs when
    // interaction is disabled. Fall back to Apple-signed /usr/bin/security with
    // stdin/stderr closed and a short timeout, then cache the token in memory.
    private static func claudeKeychainViaSecurity() -> Object? {
        let binary = "/usr/bin/security"
        guard FileManager.default.isExecutableFile(atPath: binary) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        process.qualityOfService = .utility
        let input = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(input, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        do { try process.run() } catch { return nil }
        defer { pipe.fileHandleForReading.closeFile() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = ProcessInfo.processInfo.systemUptime + 3.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let count = Darwin.read(input, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 65_536 else { break }
                output.append(buffer, count: count)
            } else if count == 0 {
                if !process.isRunning {
                    guard process.terminationStatus == 0 else { return nil }
                    let trimmed = String(data: output, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !trimmed.isEmpty else { return nil }
                    return object(Data(trimmed.utf8))
                }
                usleep(10_000)
            } else if errno == EAGAIN {
                var event = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
                _ = poll(&event, 1, 50)
            } else if errno != EINTR { break }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
        return nil
    }

    static func credential(_ document: Object?, now: Date = Date()) -> Object? {
        guard let data = document?["claudeAiOauth"] as? Object ?? document, !text(data["accessToken"]).isEmpty else { return nil }
        if let expires = number(data["expiresAt"]),
           (expires > 1e12 ? expires / 1000 : expires) <= now.timeIntervalSince1970 { return nil }
        return data
    }

    private static func claudeCredential() -> Object? {
        if let token = env["CLAUDE_CODE_OAUTH_TOKEN"], !token.isEmpty { return ["accessToken": token] }
        let root = claudeRoot ?? home.appendingPathComponent(".claude")
        if let doc = credential(file(root.appendingPathComponent(".credentials.json"))) { return doc }
        guard claudeRoot == nil else { return nil }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        keychainLock.lock()
        if let cached = cachedClaudeCred, nowUptime < cached.expiresAt,
           let valid = credential(cached.credential) {
            keychainLock.unlock()
            return valid
        }
        keychainLock.unlock()
        guard let loaded = credential(claudeKeychain()) else { return nil }
        let ttl: TimeInterval
        if let expires = number(loaded["expiresAt"]) {
            let expSec = expires > 1e12 ? expires / 1000 : expires
            ttl = min(1800, max(30, expSec - Date().timeIntervalSince1970 - 60))
        } else {
            ttl = 900
        }
        keychainLock.lock()
        cachedClaudeCred = CachedClaudeCred(credential: loaded, expiresAt: ProcessInfo.processInfo.systemUptime + ttl)
        keychainLock.unlock()
        return loaded
    }
    private static func cachedClaudeProfile(tokenHash: String, headers: [String: String]) -> Object? {
        let now = ProcessInfo.processInfo.systemUptime
        profileCacheLock.lock()
        if let entry = profileCache[tokenHash], now < entry.expiresAt {
            let hit = entry.profile
            profileCacheLock.unlock()
            return hit
        }
        profileCacheLock.unlock()

        guard let fetched = get("https://api.anthropic.com/api/oauth/profile", headers) else { return nil }

        profileCacheLock.lock()
        if profileCache.count >= 16 {
            profileCache = profileCache.filter { $0.value.expiresAt > now }
            if profileCache.count >= 16 { profileCache.removeAll() }
        }
        profileCache[tokenHash] = CachedProfile(profile: fetched, expiresAt: now + 3600)
        profileCacheLock.unlock()
        return fetched
    }
    static func claude() -> Object? {
        guard let login = claudeCredential() else { return nil }
        let token = text(login["accessToken"])
        let headers = ["Authorization": "Bearer " + token,
                       "User-Agent": "claude-cli/2.1.280 (external, cli)", "anthropic-beta": "oauth-2025-04-20"]
        guard let usage = get("https://api.anthropic.com/api/oauth/usage?cedar_ember=1", headers),
              let profile = cachedClaudeProfile(tokenHash: sha256Hex(token), headers: headers) else { return nil }
        return claudeRecord(usage, profile, text(login["subscriptionType"]))
    }
    static func claudeRecord(_ usage: Object, _ profile: Object, _ subscription: String) -> Object? {
        let account = profile["account"] as? Object
        let org = profile["organization"] as? Object
        guard let identity = claudeKey(text(account?["uuid"] ?? account?["id"] ?? profile["account_uuid"]),
                                       text(org?["uuid"] ?? org?["id"] ?? profile["organization_uuid"])) else { return nil }
        var windows = [Object]()
        for (field, kind, minutes) in [("five_hour", "session", 300), ("seven_day", "weekly", 10080)] {
            if let data = usage[field] as? Object, let w = window(data, kind: kind, minutes: minutes) { windows.append(w) }
        }
        for scope in usage["limits"] as? [Object] ?? [] where text(scope["kind"]) == "weekly_scoped" {
            let model = (scope["scope"] as? Object)?["model"] as? Object
            if text(model?["display_name"]).lowercased() == "fable",
               var w = window(scope, kind: "weekly", minutes: 10080) {
                w["label"] = "Fable"
                windows.append(w)
                break
            }
        }
        guard !windows.isEmpty else { return nil }
        let tier = subscription.isEmpty ? text(org?["organization_type"]) : subscription
        let label = ["max": "Max", "pro": "Pro", "team": "Team", "enterprise": "Enterprise",
                     "claude_max": "Max", "claude_pro": "Pro"][tier.lowercased()] ?? ""
        var row = record("claude", identity, label, windows)
        if let grants = (usage["cedar_ember"] as? Object)?["grants"] as? [Object] {
            var count = 0, expirations = [String]()
            for grant in grants {
                guard let n = number(grant["resets_left"]), n >= 1, n <= 10000 else { continue }
                if let expiry = reset(grant["ends_at"]) {
                    if expiry <= Date() { continue }
                    expirations.append(stamp(expiry))
                }
                count += Int(n)
            }
            if count > 0 {
                var credits: Object = ["availableCount": count, "expirations": expirations.sorted()]
                credits["nextExpiresAt"] = expirations.min()
                row["resetCredits"] = credits
            }
        }
        return row
    }

    private static func claims(_ token: Any?) -> Object {
        let parts = text(token).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return [:] }
        let payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return object(Data(base64Encoded: payload + String(repeating: "=", count: (4 - payload.count % 4) % 4))) ?? [:]
    }
    static func codex() -> Object? {
        let root = env["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? home.appendingPathComponent(".codex")
        guard let auth = file(root.appendingPathComponent("auth.json")) else { return nil }
        let tokens = auth["tokens"] as? Object ?? auth
        let access = text(tokens["access_token"])
        guard !access.isEmpty else { return nil }
        let identity = claims(tokens["id_token"])
        let tenant = identity["https://api.openai.com/auth"] as? Object
        let workspace = text(tokens["account_id"] ?? tenant?["chatgpt_account_id"]).lowercased()
        let email = text(identity["email"] ?? auth["email"]).lowercased()
        guard !workspace.isEmpty, !email.isEmpty else { return nil }
        var headers = ["Authorization": "Bearer " + access, "chatgpt-account-id": workspace]
        if tenant?["chatgpt_account_is_fedramp"] as? Bool == true { headers["x-openai-fedramp"] = "true" }
        guard let usage = get("https://chatgpt.com/backend-api/wham/usage", headers) else { return nil }
        return codexRecord(usage, email: email, workspace: workspace)
    }
    static func codexRecord(_ usage: Object, email: String, workspace: String) -> Object? {
        guard let limits = usage["rate_limit"] as? Object, !email.isEmpty, !workspace.isEmpty else { return nil }
        var windows = [Object]()
        for field in ["primary_window", "secondary_window"] {
            guard let data = limits[field] as? Object else { continue }
            let minutes = (number(data["limit_window_seconds"]) ?? (field == "primary_window" ? 18000 : 604800)) / 60
            guard (1...525600).contains(minutes) else { continue }
            let kind = minutes == 43200 ? "billing" : minutes >= 10080 ? "weekly" : minutes >= 1440 ? "daily" : "session"
            if var w = window(data, kind: kind, minutes: Int(minutes)) {
                w["limitId"] = "codex"
                if kind == "billing" { w["label"] = "Monthly" }
                windows.append(w)
            }
        }
        guard !windows.isEmpty else { return nil }
        let label = ["prolite": "Pro 100", "pro": "Pro 200", "promax": "Pro 500", "plus": "Plus",
                     "team": "Team", "enterprise": "Enterprise", "free": "Free", "business": "Business"][text(usage["plan_type"]).lowercased()] ?? ""
        return record("codex", key("codex", email.lowercased() + "\0" + workspace.lowercased()), label, windows)
    }

    private static func window(_ data: Object, kind: String, minutes: Int) -> Object? {
        guard let used = number(data["used_percent"] ?? data["utilization"] ?? data["percent"]),
              (0...100).contains(used) else { return nil }
        var result: Object = ["kind": kind, "usedPercent": used, "remainingPercent": 100 - used,
                              "windowMinutes": minutes, "showMeter": true]
        if let date = reset(data["resets_at"] ?? data["reset_at"]) { result["resetsAt"] = stamp(date) }
        return result
    }
    private static func record(_ provider: String, _ identity: String, _ plan: String, _ windows: [Object]) -> Object {
        ["provider": provider, "status": "ok", "source": "oauth", "accountKey": identity,
         "accountLabel": plan, "planLabel": plan, "updatedAt": stamp(Date()), "windows": windows]
    }

    // Fixed first-party URLs only. No cookies, redirects, persistent caches,
    // shared credential storage, automatic token renewal, or provider body logs.
    static func get(_ endpoint: String, _ headers: [String: String]) -> Object? {
        guard let url = URL(string: endpoint), url.scheme == "https", url.user == nil, url.password == nil,
              headers.values.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } }) else { return nil }
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let task = sharedSession.dataTask(with: request)
        let state = sessionDelegate.register(taskID: task.taskIdentifier)
        task.resume()
        guard state.finished.wait(timeout: .now() + 7) == .success else {
            task.cancel()
            sessionDelegate.remove(taskID: task.taskIdentifier)
            return nil
        }
        return state.success ? object(state.data) : nil
    }
}

// Thread-safe delegate shared across concurrent requests on LiveQuota.sharedSession.
// Blocks redirects and enforces the 2 MiB response limit per task.
private final class QuotaSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    final class TaskState {
        let finished = DispatchSemaphore(value: 0)
        var data = Data()
        var success = false
        var oversized = false
    }

    private let lock = NSLock()
    private var tasks = [Int: TaskState]()

    func register(taskID: Int) -> TaskState {
        let state = TaskState()
        lock.lock()
        tasks[taskID] = state
        lock.unlock()
        return state
    }

    func remove(taskID: Int) {
        lock.lock()
        tasks.removeValue(forKey: taskID)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive piece: Data) {
        lock.lock()
        guard let state = tasks[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        if state.oversized || state.data.count + piece.count > 2_097_152 {
            state.oversized = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        state.data.append(piece)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = tasks.removeValue(forKey: task.taskIdentifier)
        if let state {
            state.success = !state.oversized && error == nil && (task.response as? HTTPURLResponse)?.statusCode == 200
        }
        lock.unlock()
        state?.finished.signal()
    }
}
