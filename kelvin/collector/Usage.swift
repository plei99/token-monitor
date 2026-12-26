import Foundation
import os

/// The Blood daemon chooses the client list and owns the collector lease.
/// Run the native scanner once. Blood validates and aggregates its report
/// into the Hub wire format. No prompts, session titles or paths leave it.
func collectUsage(binary: URL, clients: [String], deviceID: String) throws -> [String: Any] {
    try UsageScan(clients: clients, deviceID: deviceID).run(binary: binary)
}

struct UsageScan {
    enum Failure: Error {
        case invalidConfiguration, invalidReport, timeout, scannerFailed(Int32), oversized
    }

    static let supported = ["claude", "codex", "opencode", "hermes", "antigravity",
                            "kimi", "copilot", "pi", "zcode", "dsh"]
    private let deviceID: String
    private let clients: [String]
    private let now: Date
    private let calendar: Calendar
    private let dayKey: String
    private let monthKey: String

    init(clients: [String], deviceID: String, now: Date = Date(), zone: TimeZone = .current) throws {
        let requested = Set(clients)
        guard !requested.isEmpty, requested.isSubset(of: Self.supported),
              !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.invalidConfiguration
        }
        self.clients = Self.supported.filter { requested.contains($0) }
        self.deviceID = deviceID
        self.now = now
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.calendar = calendar
        let components = calendar.dateComponents([.year, .month, .day], from: now)
        guard let year = components.year, let month = components.month, let day = components.day else {
            throw Failure.invalidConfiguration
        }
        monthKey = String(format: "%04d-%02d", year, month)
        dayKey = String(format: "%@-%02d", monthKey, day)
    }

    var arguments: [String] {
        let sources = clients.flatMap { client in
            client == "antigravity" ? [client, "antigravity-cli", "antigravity-extension"] : [client]
        }
        return ["--offline", "--bucket-timezone", calendar.timeZone.identifier, "--json",
                "--window", "today:\(dayKey):\(dayKey)", "--window", "month:\(monthKey)-01:\(dayKey)",
                "--window", "allTime:2024-01-01:", "--client", sources.joined(separator: ","),
                "--group-by", "client,model", "--no-spinner"]
    }

    func run(binary: URL, home: URL? = nil, timeout: TimeInterval = 300) throws -> [String: Any] {
        var env = ProcessInfo.processInfo.environment
        env["TOKSCALE_CURSOR_SKIP_DESKTOP_IMPORT"] = "1"
        for key in ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "TOKSCALE_HEADLESS_DIR"]
            where env[key]?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            env.removeValue(forKey: key)
        }
        if let home {
            // Isolate fixture runs from inherited provider overrides and caches.
            env = ["HOME": home.path, "TOKSCALE_CONFIG_DIR": home.appendingPathComponent(".tokscale").path,
                   "TOKSCALE_CURSOR_SKIP_DESKTOP_IMPORT": "1"]
        }
        if env["RAYON_NUM_THREADS"] == nil, env["RAYON_RS_NUM_CPUS"] == nil {
            env["RAYON_NUM_THREADS"] = "4"
        }
        if home == nil && clients.contains("antigravity") {
            refreshIDECache(binary: binary, env: env)
        }
        let args = arguments + (home.map { ["--home", $0.path] } ?? [])
        return try record(from: execute(binary: binary, args: args, env: env, timeout: timeout))
    }

    // Antigravity IDE is a cache-backed source. The separate CLI and extension
    // readers run independently, even when no local language server is active.
    private static let nextRefresh = OSAllocatedUnfairLock(initialState: DispatchTime(uptimeNanoseconds: 0))

    private func refreshIDECache(binary: URL, env: [String: String]) {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
        guard ["antigravity", "antigravity-ide", "antigravity-backup"].contains(where: {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }) else { return }
        let due = Self.nextRefresh.withLock { next in
            guard DispatchTime.now() >= next else { return false }
            next = .now() + 300
            return true
        }
        guard due else { return }
        // Keep scanning the last successful export if the IDE is unavailable.
        _ = try? execute(binary: binary, args: ["antigravity", "sync", "--no-spinner"], env: env, timeout: 30)
    }

    private func execute(binary: URL, args: [String], env: [String: String], timeout: TimeInterval) throws -> Data {
        let process = Process()
        process.executableURL = binary
        process.arguments = args
        process.environment = env
        process.qualityOfService = .utility
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let reader = output.fileHandleForReading
        defer { try? reader.close() }
        try process.run()
        let deadline = DispatchTime.now() + timeout
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline, execute: watchdog)
        defer { watchdog.cancel() }
        var data = Data()
        do {
            while let chunk = try reader.read(upToCount: 65_536), !chunk.isEmpty {
                guard data.count + chunk.count <= 16 * 1024 * 1024 else { throw Failure.oversized }
                data.append(chunk)
            }
        } catch {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            if DispatchTime.now() >= deadline { throw Failure.timeout }
            throw Failure.scannerFailed(process.terminationStatus)
        }
        return data
    }

    func record(from data: Data) throws -> [String: Any] {
        var input = Data(#"{"clients":"#.utf8)
        input.append(try JSONEncoder().encode(clients))
        input.append(contentsOf: #","report":"#.utf8)
        input.append(data)
        input.append(0x7d)
        var output = Data(count: 2 * 1024 * 1024)
        let size = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { dest in
                kelvin_scan(source.bindMemory(to: UInt8.self).baseAddress, source.count,
                            dest.bindMemory(to: UInt8.self).baseAddress, dest.count)
            }
        }
        guard size > 0, size <= output.count,
              let periods = try JSONSerialization.jsonObject(with: output.prefix(Int(size))) as? [String: Any],
              let day = calendar.dateInterval(of: .day, for: now),
              let month = calendar.dateInterval(of: .month, for: now) else { throw Failure.invalidReport }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var body: [String: Any] = [
            "deviceId": deviceID, "platform": "darwin-arm64", "osName": "macOS",
            "osVersion": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            "agentRuntime": "headless-agent", "agentVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.114.0",
            "projectsEnabled": false, "updatedAt": iso.string(from: now),
            "periodWindows": [
                "timeZone": calendar.timeZone.identifier,
                "today": ["key": dayKey, "endsAt": iso.string(from: day.end)],
                "month": ["key": monthKey, "endsAt": iso.string(from: month.end)]
            ] as [String: Any]
        ]
        body.merge(periods) { current, _ in current }
        return body
    }
}
