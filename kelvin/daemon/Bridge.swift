import Foundation

typealias Record = [String: Any]

enum Storage {
#if KELVIN_TEST
    static let support = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KELVIN_TEST_HOME"]!)
#else
    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support", isDirectory: true)
#endif
    static let original = support.appendingPathComponent("Token Monitor", isDirectory: true)
    static let directory = support.appendingPathComponent("Token Monitor Kelvin", isDirectory: true)
    static let snapshot = directory.appendingPathComponent("snapshot.json")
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
        let fields = forPolicy ? ["clients"] : ["totalTokens", "costUsd", "clients", "clientCosts"]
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
                    guard window["kind"] is String else { return nil }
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
}
