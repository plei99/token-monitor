import Darwin
import Foundation

private struct FileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }
}

private struct ConfigurationFile {
    let name: String
    private(set) var value: Record?
    private var stamp: FileStamp?

    init(_ name: String) { self.name = name }

    mutating func reload() -> Bool {
        let url = Storage.original.appendingPathComponent(name)
        let before = FileStamp(url)
        guard stamp != before else { return false }
        value = nil
        stamp = nil
        if let before, let parsed = Storage.read(name), FileStamp(url) == before {
            stamp = before
            value = parsed
        }
        return true
    }
}

// One serial worker per daemon. The Blood loop drives the callbacks below.
// No credential or server response is shared with the menu or widget.
final class Runtime {
    static let shared = Runtime()
    private var preferences = ConfigurationFile("settings.json")
    private var secrets = ConfigurationFile("credentials.json")
    private var settings: Record { preferences.value ?? [:] }
    private var credentials: Record { secrets.value?["credentials"] as? Record ?? [:] }
    private var hubHash: Data?
    private var historyHash: Data?
    private var lastHistoryAt: Int64 = 0
    private var lastOwnHistorySyncAt: Int64 = 0
    private var lastOwnHistoryDay: String?
    private var cachedHistory: TrendHistory?
    private var cachedPerClientHistory: [String: [DailyUsagePoint]] = [:]
    private var quotaHistoryStamp: FileStamp?
    private var cachedQuotaHistory: QuotaHistoryStore?
    private var remoteReady = false
    private var projectionDirty = true
    private var nextExpiry: Int64 = 0
    private var forceNextScan = false
    private var manualRefresh = false
    private var lastHubURL: String?
    private var archiveOffsets = [String: [String: Int64]]()
    private let once = !CommandLine.arguments.contains("--daemon")
    private var lease: CollectorLease?
    private var hub: Hub?
    private var records: [Record] = []
    private var scan: Record?
    private var limits: [Record] = []
    private var verified: String? {
        didSet { if verified != oldValue { projectionDirty = true } }
    }
    private var profileStamp: FileStamp?
    private let profileURL: URL = {
        let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
        }
        return (root ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(".claude.json")
    }()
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

    private func reloadConfiguration() {
        let oldID = id
        let oldMode = localMode
        let settingsChanged = preferences.reload()
        let credentialsChanged = secrets.reload()
        if settingsChanged || credentialsChanged {
            remoteReady = false
            hub = Hub(settings: settings, credentials: credentials)
            hubHash = nil
            historyHash = nil
            lastHistoryAt = 0
            lastOwnHistorySyncAt = 0
            lastOwnHistoryDay = nil
            cachedHistory = nil
            cachedPerClientHistory = [:]
            records = []
            projectionDirty = true
            forceNextScan = true
            localMode = preferences.value != nil && ["local", ""].contains(settings["hubMode"] as? String ?? "")
            let currentHubURL = settings["hubUrl"] as? String
            if currentHubURL != lastHubURL {
                lastHubURL = currentHubURL
                archiveOffsets.removeAll()
            }
            if id != oldID || oldMode != localMode {
                scan = nil
                limits = []
            }
        }
    }

    func acquire() -> Int32 {
        reloadConfiguration()
        if preferences.value == nil || inspection || CommandLine.arguments.contains("--viewer") { return -1 }
        if lease == nil { lease = CollectorLease(directory: Storage.original) }
        return lease == nil ? 0 : 1
    }

    private var claudeEnabled: Bool {
        settings["claudeCliFallbackEnabled"] as? Bool != false &&
        settings["limitsEnabled"] as? Bool != false && selectedQuotaProviders(settings).contains("claude")
    }

    private func verifyClaude() {
        let stamp = FileStamp(profileURL)
        let now = kmClock()
        let ttl: Int64 = verified == nil ? 60 : 1800
        guard stamp != profileStamp || now < verifiedAt || now - verifiedAt >= ttl else { return }
        let key = stamp == nil ? nil : localClaudeAccountKey()
        verified = FileStamp(profileURL) == stamp ? key : nil
        profileStamp = stamp
        verifiedAt = now
    }

    func read() -> Int32 {
        if !claudeEnabled {
            verified = nil
            verifiedAt = 0
        }
        remoteReady = false
        if localMode { return 0 }
        guard let result = try? hub?.devicesIfChanged(previousHash: hubHash) else {
            forceNextScan = true
            return -1
        }
        remoteReady = true
        if case let .changed(fresh, hash) = result {
            records = fresh
            hubHash = hash
            projectionDirty = true
        }
        if claudeEnabled, Bridge.rows(previous).contains(where: {
            $0["provider"] as? String == "claude" && $0["source"] as? String == "cli"
        }) { verifyClaude() }
        return 1
    }

    func collect() -> Int32 {
        let forceFull = once || forceNextScan
        forceNextScan = !localMode && !remoteReady
        let csv = settings["clients"] as? String ?? UsageScan.supported.joined(separator:",")
        let clients = csv.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces).lowercased() }
            .filter { s in var name = s; return name.withUTF8 { kelvin_supports($0.baseAddress,$0.count) == 1 } }
        if clients.isEmpty { return 0 }
#if KELVIN_TEST
        let binary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KELVIN_TEST_SCANNER"]!)
#else
        let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tokscale")
#endif
        guard let result = try? collectUsageIncremental(binary: binary, clients: clients,
                                                        deviceID: id, forceFull: forceFull) else {
            forceNextScan = true
            return -1
        }
        guard case .updated(var data) = result else { return 0 }
        let baseline = localMode ? scan : previous
        if remoteReady, let previous, !reconcileArchive(&data, previous: previous) {
            forceNextScan = true
            return -1
        }
        guard Bridge.permits(data, replacing: baseline) else {
            forceNextScan = true
            return -1
        }
        if remoteReady, let tracked = data["trackedClients"] as? [String] {
            // A newly created device has no archived gap to carry forward.
            for client in tracked where archiveOffsets[id]?[client] == nil {
                archiveOffsets[id, default: [:]][client] = 0
            }
        }
        scan = data
        if localMode { projectionDirty = true }
        return 1
    }

    // Establish a fixed carry-over on the first scan for each client. Remember
    // zero as well, so a later loss cannot silently move the accepted floor.
    private func reconcileArchive(_ data: inout Record, previous: Record) -> Bool {
        let archive = Storage.original.appendingPathComponent("session-usage-archive.sqlite")
        guard previous["deviceId"] as? String == id, data["deviceId"] as? String == id,
              FileManager.default.fileExists(atPath: archive.path),
              let tracked = data["trackedClients"] as? [String] else { return true }
        let old = previous["periods"] as? Record ?? previous
        var periods = data["periods"] as? Record ?? data
        guard var all = periods["allTime"] as? Record, var clients = all["clients"] as? Record,
              var total = all["totalTokens"] as? Int64, total > 0 else { return false }

        func count(_ source: Record, _ period: String, _ client: String) -> Int64 {
            let fields = source[period] as? Record
            return (fields?["clients"] as? Record)?[client] as? Int64 ?? 0
        }
        func key(_ source: Record, _ period: String) -> String? {
            ((source["periodWindows"] as? Record)?[period] as? Record)?["key"] as? String
        }
        for client in tracked where client == "claude" {
            guard let raw = clients[client] as? Int64, raw > 0 else { continue }
            let prior = count(old, "allTime", client)
            if archiveOffsets[id]?[client] == nil {
                var offset: Int64 = 0
                if prior > raw, prior - raw <= prior / 50, ["today", "month"].allSatisfy({ period in
                    key(previous, period) != key(data, period) || count(periods, period, client) >= count(old, period, client)
                }) { offset = prior - raw }
                archiveOffsets[id, default: [:]][client] = offset
            }
            guard let delta = archiveOffsets[id]?[client], delta > 0 else { continue }
            let maxSafe: Int64 = 9_007_199_254_740_991
            guard raw <= maxSafe - delta, total <= maxSafe - delta else { return false }
            clients[client] = raw + delta
            total += delta
        }
        all["clients"] = clients
        all["totalTokens"] = total
        if data["periods"] != nil {
            periods["allTime"] = all
            data["periods"] = periods
        } else { data["allTime"] = all }
        return true
    }

    func fetchLimits() -> Int32 {
        if settings["limitsEnabled"] as? Bool == false { limits = []; return 0 }
        // Each job owns its result until the group joins on the daemon worker.
        final class Batch: @unchecked Sendable { var rows = [Record]() }
        let core = Batch(), additional = Batch()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)
        let settings = self.settings, credentials = self.credentials
        queue.async(group: group) {
            core.rows = autoreleasepool { collectLimits(settings: settings, credentials: credentials) }
        }
        queue.async(group: group) {
            additional.rows = autoreleasepool { collectAdditionalLimits(settings: settings, credentials: credentials) }
        }
        group.wait()
        var fresh = core.rows
        if claudeEnabled, !fresh.contains(where: { $0["provider"] as? String == "claude" }) {
            verifyClaude()
            if let verified, let cli = claudeCLIUsage(accountKey: verified) { fresh.append(cli) }
        }
        fresh += additional.rows
        let prior = localMode ? limits : Bridge.rows(previous)
        var changed = false
        func semanticRow(_ row: Record) -> Data? {
            var stripped = row
            stripped.removeValue(forKey: "updatedAt")
            guard JSONSerialization.isValidJSONObject(stripped) else { return nil }
            return try? JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys])
        }
        var priorByID = [String: Data]()
        for old in prior where old["status"] as? String == "ok" {
            let row = Bridge.identified(old, verified: verified)
            if row["accountKey"] as? String != old["accountKey"] as? String { changed = true }
            if let p = row["provider"] as? String, let k = row["accountKey"] as? String,
               let encoded = semanticRow(row) {
                priorByID["\(p):\(k)"] = encoded
            }
        }
        if !changed {
            for row in fresh {
                guard let p = row["provider"] as? String, let k = row["accountKey"] as? String,
                      let encoded = semanticRow(row), priorByID["\(p):\(k)"] == encoded else {
                    changed = true
                    break
                }
            }
        }
        for old in prior where old["status"] as? String == "ok" {
            let row = Bridge.identified(old, verified: verified)
            if !fresh.contains(where: {
                $0["provider"] as? String == row["provider"] as? String &&
                $0["accountKey"] as? String == row["accountKey"] as? String
            }) { fresh.append(row) }
        }
        if localMode && changed { projectionDirty = true }
        limits = fresh
        return changed ? 1 : 0
    }

    func upload(usage: Int32, quotas: Int32) -> Int32 {
        // A scanner or provider can take minutes. Never post a payload prepared
        // before a settings or credential change, even to the new endpoint.
        reloadConfiguration()
        guard remoteReady, let hub, lease != nil, !inspection else { return 0 }
        var body: Record = usage == 1 ? scan ?? [:] : ["deviceId": id, "limitsOnly": true]
        if usage == 1, !once, !inspection {
            let now = kmClock()
            let todayKey = ((body["periodWindows"] as? Record)?["today"] as? Record)?["key"] as? String
            if lastOwnHistoryDay != todayKey || now - lastOwnHistorySyncAt >= 900 {
                if let existing = try? hub.ownHistory(deviceId: id),
                   let merged = Bridge.mergeTodayIntoOwnHistory(existing, scan: body) {
                    body["history"] = merged
                }
                lastOwnHistorySyncAt = now
                lastOwnHistoryDay = todayKey
            }
        }
        if quotas == 1 && !limits.isEmpty {
            var summary = previous?["limits"] as? Record ?? [:]
            summary["providers"] = limits
            summary["updatedAt"] = Bridge.iso.string(from: Date())
            body["limits"] = summary
        }
        do { try hub.post(body); return 1 } catch {
            if usage == 1 { forceNextScan = true }
            return 0
        }
    }

    // The loop may read devices twice around an upload. Fetch optional history
    // only on final publication, keeping the last good result on failure.
    private func refreshHistory(now: Int64) {
        guard !localMode, !once, !inspection, remoteReady, let hub,
              cachedHistory == nil || manualRefresh || now - lastHistoryAt >= 600 else { return }
        lastHistoryAt = now
        if case let .changed(history, perClient, hash) = try? hub.historyIfChanged(previousHash: historyHash) {
            cachedHistory = history
            cachedPerClientHistory = perClient
            historyHash = hash
            projectionDirty = true
        }
    }

    private func reloadQuotaHistoryIfNeeded() {
        let stamp = FileStamp(Storage.quotaHistory)
        guard stamp != quotaHistoryStamp else { return }
        quotaHistoryStamp = stamp
        cachedQuotaHistory = stamp == nil ? nil : QuotaHistoryStore.load(from: Storage.quotaHistory)
        projectionDirty = true
    }

    private func accumulateUsage(_ accounts: inout [Account], now: Int64) {
        guard !accounts.isEmpty else { return }
        let calendar = Calendar(identifier: .gregorian)
        let date = Date(timeIntervalSince1970: Double(now))
        let format = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        let today = date.formatted(format)
        guard let start = calendar.date(byAdding: .day, value: -13, to: date) else { return }
        let oldest = start.formatted(format)
        let cutoff30 = (calendar.date(byAdding: .day, value: -29, to: date) ?? start).formatted(format)
        var store = cachedQuotaHistory
        var storeChanged = false

        for i in accounts.indices {
            let previous = current.accounts.first { $0.id == accounts[i].id }
            let providerKey = accounts[i].id.split(separator: ":").first.map { String($0).lowercased() }
                ?? accounts[i].name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for j in accounts[i].windows.indices {
                let quota = accounts[i].windows[j]
                let old = previous?.windows.first { $0.name == quota.name }
                let storeKey = QuotaHistoryStore.windowKey(provider: providerKey, window: quota.name)
                let imported = store?.windows[storeKey]

                // Merge imported historical samples that fall inside the current reset cycle.
                let cycle = KelvinFormat.cycle(quota.name)
                if let importedSamples = imported?.samples, !importedSamples.isEmpty,
                   cycle > 0, quota.reset > cycle {
                    let windowStart = quota.reset - cycle
                    var byTime: [Int64: Double] = [:]
                    for s in importedSamples where s.time >= windowStart && s.time <= now {
                        byTime[s.time] = s.left
                    }
                    for s in quota.samples where s.time >= windowStart && s.time <= quota.reset {
                        byTime[s.time] = s.left
                    }
                    let mergedSamples = byTime.keys.sorted().map { Sample(time: $0, left: byTime[$0] ?? quota.left) }
                    if mergedSamples.count > quota.samples.count {
                        accounts[i].windows[j].samples = mergedSamples
                    }
                }

                // Merge daily usage from previous snapshot + persisted quota-history.json.
                let hasImportedPrior = (imported?.dailyUsage.contains { $0.day < today } ?? false)
                let hadOldPrior = (old?.dailyUsage?.contains { $0.day < today } ?? false)
                var byDay: [String: Double] = [:]
                for p in imported?.dailyUsage ?? [] where oldest <= p.day && p.day <= today {
                    byDay[p.day] = max(byDay[p.day] ?? 0, p.used)
                }
                for p in old?.dailyUsage ?? [] where oldest <= p.day && p.day <= today {
                    // If `old` only had a single un-imported seed day while imported history supplies prior days,
                    // replace the over-seeded today value with the imported history + live delta since its last sample.
                    if p.day == today && hasImportedPrior && !hadOldPrior { continue }
                    byDay[p.day] = max(byDay[p.day] ?? 0, p.used)
                }

                var used: Double
                if hasImportedPrior && !hadOldPrior {
                    let baseToday = byDay[today] ?? 0
                    let lastImported = imported?.samples.last
                    let liveSinceImport: Double
                    if let lastImported, lastImported.left > quota.left {
                        liveSinceImport = lastImported.left - quota.left
                    } else {
                        liveSinceImport = 0
                    }
                    used = baseToday + liveSinceImport
                } else if let existingToday = byDay[today] {
                    used = existingToday
                    if let old {
                        if old.reset == 0 || quota.reset == 0 || abs(old.reset - quota.reset) <= 90 {
                            used += max(0, old.left - quota.left)
                        } else if quota.reset > old.reset {
                            used += max(0, 100 - quota.left)
                        }
                    }
                } else if hasImportedPrior {
                    used = 0
                    if let old {
                        if old.reset == 0 || quota.reset == 0 || abs(old.reset - quota.reset) <= 90 {
                            used = max(0, old.left - quota.left)
                        } else if quota.reset > old.reset {
                            used = max(0, 100 - quota.left)
                        }
                    }
                } else {
                    used = 100 - quota.left
                }

                let roundedToday = (max(0, used) * 100).rounded() / 100
                byDay[today] = roundedToday
                let mergedDays = byDay.keys.sorted().map { DailyQuotaPoint(day: $0, used: byDay[$0] ?? 0) }
                accounts[i].windows[j].dailyUsage = mergedDays

                // Keep persisted quota-history.json in sync when live deltas advance.
                if var activeStore = store, !once, !inspection {
                    let prevToday = activeStore.windows[storeKey]?.dailyUsage.first(where: { $0.day == today })?.used ?? -1
                    if roundedToday > prevToday + 0.005 {
                        let incoming = QuotaWindowHistory(
                            dailyUsage: [DailyQuotaPoint(day: today, used: roundedToday)],
                            samples: [Sample(time: now, left: quota.left)]
                        )
                        activeStore.windows[storeKey] = QuotaImporter.merge(
                            existing: activeStore.windows[storeKey],
                            incoming: incoming,
                            cutoffDay: cutoff30,
                            sampleCutoff: now - 8 * 86_400
                        )
                        activeStore.updatedAt = now
                        store = activeStore
                        storeChanged = true
                    }
                }
            }
        }

        if storeChanged, let store, !once, !inspection {
            try? store.save(to: Storage.quotaHistory)
            quotaHistoryStamp = FileStamp(Storage.quotaHistory)
            cachedQuotaHistory = store
        }
    }

    // A byte-identical response can cross a calendar boundary or quota reset.
    // Legacy devices without windows use UTC dates in usage.blood.
    private func expiry(_ devices: [Record], accounts: [Account], now: Int64) -> Int64 {
        var deadline = (now / 86400 + 1) * 86400
        if !accounts.isEmpty, let day = Calendar.current.dateInterval(of: .day, for: Date(timeIntervalSince1970: Double(now))) {
            deadline = min(deadline, Int64(day.end.timeIntervalSince1970))
        }
        for device in devices {
            guard let windows = device["periodWindows"] as? Record else { continue }
            for name in ["today", "month"] {
                let end = Bridge.seconds((windows[name] as? Record)?["endsAt"])
                if end > now { deadline = min(deadline, end) }
            }
        }
        for account in accounts {
            for window in account.windows where window.reset > now { deadline = min(deadline, window.reset) }
        }
        return deadline
    }

    func publish(_ status: Int32) -> Int32 {
        let now = kmClock()
        reloadQuotaHistoryIfNeeded()
        var next = current
        next.status = [-3:"Collector busy", -2:"Scan incomplete", -1:"Offline", 0:"Local",
                       1:"Synced", 2:"Updating"][status] ?? "Connecting"
        let needsProjection = projectionDirty || current.updated <= 0 || now >= nextExpiry || now < current.updated
        // Routine background scans should not pulse Updating/Synced twice when
        // the initial remote projection is already on screen.
        if status == 2, !needsProjection, !forceNextScan, !once, !inspection, current.status == "Synced" { return 0 }
        if status != 2 && status != -1 { refreshHistory(now: now) }
        let runProjection = needsProjection || projectionDirty
        do {
            var deadline = nextExpiry
            let available = status != -1 && status != -3 && (localMode || !records.isEmpty)
            if available {
                if runProjection {
                    var devices = records
                    if localMode {
                        var local = scan ?? ["deviceId": id]
                        local["limits"] = ["providers": limits]
                        devices = [local]
                    }
                    if !localMode || scan != nil {
                        next.periods = try Bridge.project(devices.map { Bridge.compact($0) }, using: kelvin_periods)
                        next.week = Bridge.weekPeriod(devices, now: now)
                    }
                    next.accounts = settings["limitsEnabled"] as? Bool == false ? [] :
                        try Bridge.accounts(devices, local: id, verified: verified, previous: current.accounts,
                                            settings: settings, now: now)
                    accumulateUsage(&next.accounts, now: now)
                    next.providers = Bridge.providerDetails(devices, accounts: next.accounts,
                                                            perClientHistory: cachedPerClientHistory, now: now)
                    deadline = expiry(devices, accounts: next.accounts, now: now)
                }
                next.updated = now
            }
            next.history = Bridge.patchTodayHistory(cachedHistory, today: next.periods.first, now: now)
            let unchanged = next.status == current.status && next.periods == current.periods &&
                next.week == current.week && next.accounts == current.accounts &&
                next.history == current.history && next.providers == current.providers
            if inspection || once || manualRefresh || !unchanged || current.updated <= 0 || now < current.updated || now - current.updated >= 600 {
                if inspection { try Storage.prepare() }
                let data = try JSONEncoder().encode(next)
                try data.write(to: Storage.snapshot, options: .atomic)
                current = next
                if status != 2 { manualRefresh = false }
            }
            if available {
                projectionDirty = false
                nextExpiry = deadline
            }
            if inspection {
                let claude = next.accounts.filter { $0.name == "Claude" }
                print("Status \(next.status), devices \(records.count), periods \(next.periods.count), Claude accounts \(claude.count), windows \(claude.first?.windows.count ?? 0)")
                return status == 1 && next.periods.count == 3 ? 0 : 1
            }
            return 0
        } catch {
            fputs("Token Monitor could not project or save the current snapshot.\n", stderr)
            return 1
        }
    }

    func wait(_ seconds: Int32) -> Int32 {
        let parent = self.parent
        let deadline = DispatchTime.now() + .seconds(Int(max(0, seconds)))
        func command() -> Int32? {
            if let parent, getppid() != parent { return -1 }
            if unlink(Storage.refresh.path) == 0 {
                forceNextScan = true
                manualRefresh = true
                return 1
            }
            return nil
        }
        func fallback() -> Int32 {
            while DispatchTime.now() < deadline {
                if let result = command() { return result }
                sleep(1)
            }
            return command() ?? 0
        }

        if let result = command() { return result }
        let queue = kqueue()
        guard queue >= 0 else { return fallback() }
        defer { close(queue) }
        if let parent {
            var watch = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                               fflags: NOTE_EXIT, data: 0, udata: nil)
            let registered = kevent(queue, &watch, 1, nil, 0, nil)
            if getppid() != parent { return -1 }
            guard registered == 0 else { return fallback() }
        }

        while true {
            let directory = open(Storage.directory.path, O_EVTONLY | O_CLOEXEC)
            guard directory >= 0 else { return fallback() }
            defer { close(directory) }
            var watch = kevent(ident: UInt(directory), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                               fflags: UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_EXTEND | NOTE_DELETE), data: 0, udata: nil)
            guard kevent(queue, &watch, 1, nil, 0, nil) == 0 else { return fallback() }
            if let result = command() { return result }
            while true {
                let now = DispatchTime.now()
                guard now < deadline else { return command() ?? 0 }
                let remaining = Int(deadline.uptimeNanoseconds - now.uptimeNanoseconds)
                var timeout = timespec(tv_sec: remaining / 1_000_000_000, tv_nsec: remaining % 1_000_000_000)
                var event = kevent()
                let count = kevent(queue, nil, 0, &event, 1, &timeout)
                if count < 0 {
                    if errno == EINTR { continue }
                    return fallback()
                }
                if count > 0 && event.filter == EVFILT_PROC { return -1 }
                if let result = command() { return result }
                if count == 0 { return 0 }
                if event.fflags & UInt32(NOTE_RENAME | NOTE_DELETE) != 0 { break }
            }
        }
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
