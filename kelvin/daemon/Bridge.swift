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
    static func project<T: Decodable>(_ value: Any, using project: Project) throws -> T {
        let input = try JSONSerialization.data(withJSONObject: value)
        var buffer = Data(count: 2 * 1024 * 1024)
        let count = input.withUnsafeBytes { source in
            buffer.withUnsafeMutableBytes { dest in
                project(source.bindMemory(to: UInt8.self).baseAddress, source.count,
                        dest.bindMemory(to: UInt8.self).baseAddress, dest.count)
            }
        }
        guard count > 0, count <= buffer.count else { throw Failure.invalidProjection }
        return try JSONDecoder().decode(T.self, from: buffer.prefix(Int(count)))
    }

    static func permits(_ record: Record, replacing old: Record?) -> Bool {
        guard let input = try? JSONSerialization.data(withJSONObject: ["previous": old ?? [:], "scan": record])
        else { return false }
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
        let iso = ISO8601DateFormatter(), precise = ISO8601DateFormatter()
        precise.formatOptions.insert(.withFractionalSeconds)
        func seconds(_ value: Any?) -> Int64 {
            guard let text = value as? String, let date = precise.date(from: text) ?? iso.date(from: text) else { return 0 }
            return Int64(date.timeIntervalSince1970)
        }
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
