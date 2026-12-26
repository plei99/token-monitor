import Foundation

// One serial worker per daemon. The Blood loop drives the callbacks below.
// No credential or server response is shared with the menu or widget.
final class Runtime {
    static let shared = Runtime()
    private var settings: Record = [:]
    private var credentials: Record = [:]
    private var lease: CollectorLease?
    private var hub: Hub?
    private var records: [Record] = []
    private var scan: Record?
    private var limits: [Record] = []
    private var verified: String?
    private var verifiedAt: Int64 = 0
    private var current = Storage.current() ?? Snapshot()
    private let inspection = CommandLine.arguments.contains("--inspect")
    private var localMode = false
    private var id: String { settings["deviceId"] as? String ?? ProcessInfo.processInfo.hostName }
    private var previous: Record? { records.first { $0["deviceId"] as? String == id } }
    private var parent: pid_t? {
        guard let index = CommandLine.arguments.firstIndex(of: "--parent"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        return pid_t(CommandLine.arguments[index + 1])
    }
    var interval: Int64 {
        ((settings["limitsRefreshMs"] as? NSNumber)?.int64Value ?? 300_000) / 1000
    }

    func acquire() -> Int32 {
        settings = Storage.read("settings.json") ?? [:]
        credentials = Storage.read("credentials.json")?["credentials"] as? Record ?? [:]
        hub = Hub(settings: settings, credentials: credentials)
        localMode = ["local", ""].contains(settings["hubMode"] as? String ?? "")
        if inspection || CommandLine.arguments.contains("--viewer") { return -1 }
        if lease == nil { lease = CollectorLease(directory: Storage.original) }
        return lease == nil ? 0 : 1
    }

    func read() -> Int32 {
        if localMode { return 0 }
        guard let hub, let fresh = try? hub.devices() else { return -1 }
        records = fresh
        if settings["claudeCliFallbackEnabled"] as? Bool == false || settings["limitsEnabled"] as? Bool == false
            || !selectedQuotaProviders(settings).contains("claude") {
            verified = nil
            verifiedAt = 0
        } else if kmClock() - verifiedAt >= 300, Bridge.rows(previous).contains(where: {
            $0["provider"] as? String == "claude" && $0["source"] as? String == "cli"
        }) {
            verified = localClaudeAccountKey()
            verifiedAt = kmClock()
        }
        return 1
    }

    func collect() -> Int32 {
        let csv = settings["clients"] as? String ?? UsageScan.supported.joined(separator:",")
        let clients = csv.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces).lowercased() }
            .filter { s in var name = s; return name.withUTF8 { kelvin_supports($0.baseAddress,$0.count) == 1 } }
        if clients.isEmpty { return 0 }
#if KELVIN_TEST
        let binary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KELVIN_TEST_SCANNER"]!)
#else
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tokscale")
#endif
        guard let data = try? collectUsage(binary: binary, clients: clients, deviceID: id),
              Bridge.permits(data, replacing: localMode ? scan : previous) else { return -1 }
        scan = data
        return 1
    }

    func fetchLimits() -> Int32 {
        if settings["limitsEnabled"] as? Bool == false { limits = []; return 0 }
        var fresh = collectLimits(settings: settings, credentials: credentials)
        if selectedQuotaProviders(settings).contains("claude"),
           settings["claudeCliFallbackEnabled"] as? Bool != false,
           !fresh.contains(where: { $0["provider"] as? String == "claude" }) {
            if kmClock() - verifiedAt >= 10 {
                verified = localClaudeAccountKey()
                verifiedAt = kmClock()
            }
            if let verified, let cli = claudeCLIUsage(accountKey: verified) { fresh.append(cli) }
        }
        fresh += collectAdditionalLimits(settings: settings, credentials: credentials)
        let prior = localMode ? limits : Bridge.rows(previous)
        var changed = !fresh.isEmpty
        for old in prior where old["status"] as? String == "ok" {
            let row = Bridge.identified(old, verified: verified)
            if row["accountKey"] as? String != old["accountKey"] as? String { changed = true }
            if !fresh.contains(where: {
                $0["provider"] as? String == row["provider"] as? String &&
                $0["accountKey"] as? String == row["accountKey"] as? String
            }) { fresh.append(row) }
        }
        limits = fresh
        return changed ? 1 : 0
    }

    func upload(usage: Int32, quotas: Int32) -> Int32 {
        guard let hub, lease != nil, !inspection else { return 0 }
        var body: Record = usage == 1 ? scan ?? [:] : ["deviceId": id, "limitsOnly": true]
        if quotas == 1 && !limits.isEmpty {
            var summary = previous?["limits"] as? Record ?? [:]
            summary["providers"] = limits
            summary["updatedAt"] = ISO8601DateFormatter().string(from: Date())
            body["limits"] = summary
        }
        do { try hub.post(body); return 1 } catch { return 0 }
    }

    func publish(_ status: Int32) -> Int32 {
        let now = kmClock()
        var next = current
        next.status = [-3:"Collector busy", -2:"Scan incomplete", -1:"Offline", 0:"Local",
                       1:"Synced", 2:"Updating"][status] ?? "Connecting"
        do {
            if status != -1 && status != -3 {
                var devices = records
                if localMode {
                    var local = scan ?? ["deviceId": id]
                    local["limits"] = ["providers": limits]
                    devices = [local]
                }
                if !devices.isEmpty {
                    let compact = devices.map { device in device.filter {
                        ["deviceId","periodWindows","periods","updatedAt","today","month","allTime"].contains($0.key)
                    }}
                    if !localMode || scan != nil {
                        next.periods = try Bridge.project(compact, using: kelvin_periods)
                    }
                    next.accounts = settings["limitsEnabled"] as? Bool == false ? [] :
                        try Bridge.accounts(devices, local: id, verified: verified, previous: current.accounts,
                                            settings: settings, now: now)
                    next.updated = now
                }
            }
            current = next
            if inspection {
                let claude = next.accounts.filter { $0.name == "Claude" }
                print("Status \(next.status), devices \(records.count), periods \(next.periods.count), Claude accounts \(claude.count), windows \(claude.first?.windows.count ?? 0)")
                return status == 1 && next.periods.count == 3 ? 0 : 1
            }
            let data = try JSONEncoder().encode(next)
            try data.write(to: Storage.snapshot, options: .atomic)
            return 0
        } catch {
            fputs("Kelvin could not project or save the current snapshot.\n", stderr)
            return 1
        }
    }

    func wait(_ seconds: Int32) -> Int32 {
        for _ in 0..<seconds {
            if let parent, getppid() != parent { return -1 }
            if (try? FileManager.default.removeItem(at: Storage.refresh)) != nil { return 1 }
            sleep(1)
        }
        return 0
    }
}

@_cdecl("km_clock") func kmClock() -> Int64 { Int64(Date().timeIntervalSince1970) }
@_cdecl("km_wait") func kmWait(_ s: Int32) -> Int32 { Runtime.shared.wait(s) }
@_cdecl("km_interval") func kmInterval() -> Int64 { Runtime.shared.interval }
@_cdecl("km_acquire") func kmAcquire() -> Int32 { autoreleasepool { Runtime.shared.acquire() } }
@_cdecl("km_read_hub") func kmRead() -> Int32 { autoreleasepool { Runtime.shared.read() } }
@_cdecl("km_scan") func kmScan() -> Int32 { autoreleasepool { Runtime.shared.collect() } }
@_cdecl("km_limits") func kmLimits() -> Int32 { autoreleasepool { Runtime.shared.fetchLimits() } }
@_cdecl("km_upload") func kmUpload(_ usage: Int32, _ quotas: Int32) -> Int32 {
    autoreleasepool { Runtime.shared.upload(usage: usage, quotas: quotas) }
}
@_cdecl("km_publish") func kmPublish(_ status: Int32) -> Int32 {
    autoreleasepool { Runtime.shared.publish(status) }
}
