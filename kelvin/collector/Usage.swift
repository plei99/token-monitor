import CoreServices
import Darwin
import Foundation
import os

/// The Blood daemon chooses the client list and owns the collector lease.
/// Run the native scanner once. Blood validates and aggregates its report
/// into the Hub wire format. No prompts, session titles or paths leave it.
func collectUsage(binary: URL, clients: [String], deviceID: String) throws -> [String: Any] {
    try UsageScan(clients: clients, deviceID: deviceID).run(binary: binary)
}

enum UsageCollectResult {
    case unchanged
    case updated([String: Any])
}

func collectUsageIncremental(binary: URL, clients: [String], deviceID: String, forceFull: Bool) throws -> UsageCollectResult {
    try UsageIncrementalCollector.shared.collect(binary: binary, clients: clients, deviceID: deviceID, forceFull: forceFull)
}

// MARK: - File Stat & Fingerprinting

private struct UsageFileStat: Equatable {
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int

    static func read(_ path: String) -> UsageFileStat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return UsageFileStat(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }
}

private enum PricingFingerprint {
    struct Entry: Equatable {
        let name: String
        let stat: UsageFileStat
    }

    static func current(env: [String: String] = ProcessInfo.processInfo.environment) -> [Entry] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let configDir: String
        if let custom = env["TOKSCALE_CONFIG_DIR"], custom.hasPrefix("/") {
            configDir = custom
        } else if let xdg = env["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            configDir = xdg + "/tokscale"
        } else {
            configDir = home + "/.config/tokscale"
        }
        var entries = [Entry]()
        let settingsPath = configDir + "/settings.json"
        if let st = UsageFileStat.read(settingsPath) {
            entries.append(Entry(name: "settings.json", stat: st))
        }
        let cacheDir = configDir + "/cache"
        if let items = try? FileManager.default.contentsOfDirectory(atPath: cacheDir) {
            for name in items.sorted() where name.hasPrefix("pricing-") && name.hasSuffix(".json") {
                if let st = UsageFileStat.read(cacheDir + "/" + name) {
                    entries.append(Entry(name: "cache/" + name, stat: st))
                }
            }
        }
        return entries
    }
}

// MARK: - ClientActivityWatcher

final class ClientActivityWatcher {
    static let shared = ClientActivityWatcher()
    static let antigravityActivityNotification = Notification.Name("kelvin.antigravity.activity")

    private struct State {
        var watchedClients: [String] = []
        var watchedRoots: [(prefix: String, client: String)] = []
        var pricingCachePrefix: String = ""
        var pricingSettingsPath: String = ""
        var dirtyClients: Set<String> = []
        var pricingDirty: Bool = false
        var mustRescan: Bool = false
        var walStats: [String: UsageFileStat] = [:]
        var walInitialized: Bool = false
        var antigravityGeneration: UInt64 = 0
        var stream: FSEventStreamRef?
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "kelvin.collector.fsevents", qos: .utility)
    private var state = State()

    private init() {}

    static func antigravityDirtySince(_ token: UInt64) -> (dirty: Bool, token: UInt64) {
        shared.checkAntigravityDirtySince(token)
    }

    func configure(clients: [String]) {
        let normalized = UsageScan.supported.filter { clients.contains($0) }
        var streamToStop: FSEventStreamRef?
        var shouldStart = false
        var watchPaths = [String]()

        lock.lock()
        if state.watchedClients != normalized || state.stream == nil {
            streamToStop = state.stream
            state.stream = nil
            state.watchedClients = normalized
            let (roots, paths, cachePrefix, settingsPath) = Self.buildWatchConfig(for: normalized)
            state.watchedRoots = roots
            state.pricingCachePrefix = cachePrefix
            state.pricingSettingsPath = settingsPath
            watchPaths = paths
            shouldStart = !paths.isEmpty
            // Seed WAL snapshot on initial setup so the first tick reflects baseline cleanly.
            if !state.walInitialized {
                state.walStats = Self.snapshotWALStats(for: UsageScan.supported)
                state.walInitialized = true
            }
        }
        lock.unlock()

        if let old = streamToStop {
            FSEventStreamStop(old)
            FSEventStreamInvalidate(old)
            FSEventStreamRelease(old)
        }

        guard shouldStart else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagUseCFTypes
        )
        let cfPaths = watchPaths as CFArray
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, numEvents, eventPaths, eventFlags, _ in
                guard let info else { return }
                let watcher = Unmanaged<ClientActivityWatcher>.fromOpaque(info).takeUnretainedValue()
                let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
                watcher.handleEvents(count: numEvents, paths: paths, flags: eventFlags)
            },
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(created, queue)
        let started = FSEventStreamStart(created)

        lock.lock()
        if started && state.watchedClients == normalized && state.stream == nil {
            state.stream = created
            lock.unlock()
        } else {
            lock.unlock()
            FSEventStreamStop(created)
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    func consumeDirty(for clients: [String]) -> (dirtyClients: Set<String>, pricingDirty: Bool, mustRescan: Bool) {
        let currentWALs = Self.snapshotWALStats(for: clients)
        var notifyAntigravity = false

        lock.lock()
        let allowed = Set(clients)
        if state.walInitialized {
            let walDirty = Self.diffWALStats(previous: &state.walStats, current: currentWALs)
            for client in walDirty where allowed.contains(client) {
                state.dirtyClients.insert(client)
                if client == "antigravity" {
                    state.antigravityGeneration &+= 1
                    notifyAntigravity = true
                }
            }
        } else {
            state.walStats = currentWALs
            state.walInitialized = true
        }
        let dirty = state.dirtyClients.intersection(allowed)
        state.dirtyClients.subtract(allowed)
        let pricing = state.pricingDirty
        state.pricingDirty = false
        let rescan = state.mustRescan
        state.mustRescan = false
        lock.unlock()

        if notifyAntigravity {
            NotificationCenter.default.post(name: Self.antigravityActivityNotification, object: nil)
        }
        return (dirty, pricing, rescan)
    }

    func remarkDirty(_ clients: Set<String>) {
        guard !clients.isEmpty else { return }
        lock.lock()
        state.dirtyClients.formUnion(clients)
        lock.unlock()
    }

    private func checkAntigravityDirtySince(_ token: UInt64) -> (dirty: Bool, token: UInt64) {
        let currentWALs = Self.snapshotWALStats(for: ["antigravity"])
        var notifyAntigravity = false

        lock.lock()
        if state.walInitialized {
            let walDirty = Self.diffWALStats(previous: &state.walStats, current: currentWALs, prefixFilter: "antigravity:")
            if walDirty.contains("antigravity") {
                state.dirtyClients.insert("antigravity")
                state.antigravityGeneration &+= 1
                notifyAntigravity = true
            }
        } else {
            for (k, v) in currentWALs { state.walStats[k] = v }
        }
        let gen = state.antigravityGeneration
        lock.unlock()

        if notifyAntigravity {
            NotificationCenter.default.post(name: Self.antigravityActivityNotification, object: nil)
        }
        return (gen != token, gen)
    }

    private func handleEvents(count: Int, paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>) {
        guard count > 0 else { return }
        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagRootChanged
        )
        var notifyAntigravity = false

        lock.lock()
        let roots = state.watchedRoots
        let cachePrefix = state.pricingCachePrefix
        let settingsPath = state.pricingSettingsPath

        for i in 0..<min(count, paths.count) {
            let path = Self.normalizePath(paths[i])
            let eventFlag = flags[i]

            if (eventFlag & rescanMask) != 0 {
                state.mustRescan = true
                for c in state.watchedClients { state.dirtyClients.insert(c) }
                if state.watchedClients.contains("antigravity") {
                    state.antigravityGeneration &+= 1
                    notifyAntigravity = true
                }
                continue
            }

            if path == settingsPath {
                state.pricingDirty = true
                continue
            }
            if !cachePrefix.isEmpty, path.hasPrefix(cachePrefix) {
                let fileName = (path as NSString).lastPathComponent
                if fileName.hasPrefix("pricing-") && fileName.hasSuffix(".json") {
                    state.pricingDirty = true
                }
                continue
            }

            // Ignore noisy Antigravity log/crash/updater writes so CLI logs never cause false scans.
            if path.contains("/antigravity-cli/log/") || path.contains("/antigravity-acp/log/") ||
               path.contains("/antigravity-cli/crashes/") || path.contains("/antigravity-acp/crashes/") ||
               path.contains("/antigravity-cli/updater/") || path.hasSuffix("/cli.log") {
                continue
            }

            for (prefix, client) in roots {
                if path == prefix || path.hasPrefix(prefix + "/") {
                    state.dirtyClients.insert(client)
                    if client == "antigravity" {
                        state.antigravityGeneration &+= 1
                        notifyAntigravity = true
                    }
                    break
                }
            }
        }
        lock.unlock()

        if notifyAntigravity {
            NotificationCenter.default.post(name: Self.antigravityActivityNotification, object: nil)
        }
    }

    private static func normalizePath(_ path: String) -> String {
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func buildWatchConfig(
        for clients: [String],
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> (roots: [(prefix: String, client: String)], watchPaths: [String], pricingCachePrefix: String, pricingSettingsPath: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let claudeHome = env["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (home + "/.claude")
        let codexHome = env["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (home + "/.codex")
        let xdgData = env["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (home + "/.local/share")
        let xdgConfig = env["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (home + "/.config")
        let tokscaleConfig = env["TOKSCALE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (xdgConfig + "/tokscale")
        let headlessDir = env["TOKSCALE_HEADLESS_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }

        var codexPaths = [
            codexHome + "/sessions",
            codexHome + "/archived_sessions",
            home + "/.config/tokscale/headless/codex",
            home + "/Library/Application Support/tokscale/headless/codex"
        ]
        if let headlessDir { codexPaths.append(headlessDir + "/codex") }

        let clientPaths: [String: [String]] = [
            "claude": [
                claudeHome + "/projects",
                claudeHome + "/transcripts",
                home + "/Library/Application Support/Claude/local-agent-mode-sessions"
            ],
            "codex": codexPaths,
            "opencode": [
                xdgData + "/opencode",
                home + "/.local/share/opencode"
            ],
            "hermes": [
                home + "/.hermes"
            ],
            "antigravity": [
                home + "/.config/tokscale/antigravity-cache",
                home + "/.gemini/antigravity/conversations",
                home + "/.gemini/antigravity-ide/conversations",
                home + "/.gemini/antigravity-backup/conversations",
                home + "/.gemini/antigravity-cli/conversations",
                home + "/.t3/userdata/providers/antigravity"
            ],
            "kimi": [
                home + "/.kimi/sessions",
                home + "/.kimi-code/sessions",
                home + "/Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home/sessions"
            ],
            "copilot": [
                home + "/.copilot",
                home + "/Library/Application Support/Code/User/workspaceStorage"
            ],
            "pi": [
                home + "/.pi/agent/sessions"
            ],
            "zcode": [
                home + "/.zcode"
            ],
            "dsh": [
                home + "/.dsh/sessions"
            ]
        ]

        var roots = [(prefix: String, client: String)]()
        var watchSet = Set<String>()
        var watchList = [String]()
        func addWatch(_ raw: String, client: String?) {
            let p = normalizePath(raw)
            if let client {
                roots.append((prefix: p, client: client))
                let resolved = normalizePath(URL(fileURLWithPath: p).resolvingSymlinksInPath().path)
                if resolved != p {
                    roots.append((prefix: resolved, client: client))
                    if watchSet.insert(resolved).inserted {
                        watchList.append(resolved)
                    }
                }
            }
            if watchSet.insert(p).inserted {
                watchList.append(p)
            }
        }

        for client in clients {
            for path in clientPaths[client] ?? [] {
                addWatch(path, client: client)
            }
        }

        let cacheDir = normalizePath(tokscaleConfig + "/cache")
        let settingsPath = normalizePath(tokscaleConfig + "/settings.json")
        addWatch(cacheDir, client: nil)
        addWatch(normalizePath(tokscaleConfig), client: nil)

        // Sort longest prefix first so nested paths match their most specific owner.
        roots.sort { $0.prefix.count > $1.prefix.count }
        return (roots, watchList, cacheDir + "/", settingsPath)
    }

    private static func snapshotWALStats(
        for clients: [String],
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: UsageFileStat] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let xdgData = env["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (home + "/.local/share")
        var snapshot = [String: UsageFileStat]()
        let clientSet = Set(clients)

        func record(_ client: String, _ path: String) {
            if let st = UsageFileStat.read(path) {
                snapshot["\(client):\(path)"] = st
            }
        }

        if clientSet.contains("opencode") {
            record("opencode", xdgData + "/opencode/opencode.db-wal")
            record("opencode", xdgData + "/opencode/opencode.db")
            if xdgData != home + "/.local/share" {
                record("opencode", home + "/.local/share/opencode/opencode.db-wal")
                record("opencode", home + "/.local/share/opencode/opencode.db")
            }
        }
        if clientSet.contains("hermes") {
            record("hermes", home + "/.hermes/state.db-wal")
            record("hermes", home + "/.hermes/state.db")
        }
        if clientSet.contains("copilot") {
            record("copilot", home + "/.copilot/data.db-wal")
            record("copilot", home + "/.copilot/data.db")
            record("copilot", home + "/.copilot/session-store.db-wal")
            record("copilot", home + "/.copilot/session-store.db")
        }
        if clientSet.contains("zcode") {
            record("zcode", home + "/.zcode/cli/db/db.sqlite-wal")
            record("zcode", home + "/.zcode/cli/db/db.sqlite")
        }
        if clientSet.contains("antigravity") {
            record("antigravity", home + "/.config/tokscale/antigravity-cache")
            record("antigravity", home + "/.gemini/antigravity/conversations")
            record("antigravity", home + "/.gemini/antigravity-cli/conversations")
            record("antigravity", home + "/.gemini/antigravity-cli/conversation_summaries.db-wal")
            record("antigravity", home + "/.gemini/antigravity-cli/conversation_summaries.db")
            let t3Root = home + "/.t3/userdata/providers/antigravity"
            record("antigravity", t3Root)
            if let subdirs = try? FileManager.default.contentsOfDirectory(atPath: t3Root) {
                for sub in subdirs where !sub.hasPrefix(".") {
                    let base = t3Root + "/" + sub
                    record("antigravity", base)
                    let acp = base + "/antigravity-acp"
                    record("antigravity", acp)
                    record("antigravity", acp + "/conversations")
                    record("antigravity", acp + "/conversation_summaries.db-wal")
                    record("antigravity", acp + "/conversation_summaries.db")
                }
            }
        }
        return snapshot
    }

    private static func diffWALStats(
        previous: inout [String: UsageFileStat],
        current: [String: UsageFileStat],
        prefixFilter: String? = nil
    ) -> Set<String> {
        var dirty = Set<String>()
        for (key, stat) in current {
            if previous[key] != stat {
                if let client = key.split(separator: ":", maxSplits: 1).first {
                    dirty.insert(String(client))
                }
                previous[key] = stat
            }
        }
        let existingKeys = Array(previous.keys)
        for key in existingKeys where current[key] == nil {
            if let prefixFilter, !key.hasPrefix(prefixFilter) { continue }
            if let client = key.split(separator: ":", maxSplits: 1).first {
                // Only treat disappearance as dirty if that client was included in this snapshot scope.
                if prefixFilter != nil || current.keys.contains(where: { $0.hasPrefix("\(client):") }) {
                    dirty.insert(String(client))
                    previous.removeValue(forKey: key)
                }
            }
        }
        return dirty
    }
}

// MARK: - Incremental Delta Model & Collector

private struct ModelBucket: Equatable {
    var tokens: Int64 = 0
    var cost: Double = 0.0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var output: Int64 = 0
    var unpriced: Int64 = 0
}

private struct PeriodAggregate {
    static let maxSafeInt: Int64 = 9_007_199_254_740_991

    var totalTokens: Int64 = 0
    var costUsd: Double = 0.0
    var cacheReadTokens: Int64 = 0
    var cacheWriteTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var unpricedTokens: Int64 = 0
    var clients: [String: Int64] = [:]
    var models: [String: Int64] = [:]
    var clientCosts: [String: Double] = [:]
    var modelCosts: [String: Double] = [:]
    var clientModels: [String: [String: Int64]] = [:]
    var clientModelCosts: [String: [String: Double]] = [:]
    var clientCacheReads: [String: Int64] = [:]
    var modelCacheReads: [String: Int64] = [:]
    var clientCacheWrites: [String: Int64] = [:]
    var modelCacheWrites: [String: Int64] = [:]
    var clientOutputs: [String: Int64] = [:]
    var modelOutputs: [String: Int64] = [:]
    var clientUnpricedTokens: [String: Int64] = [:]
    var modelUnpricedTokens: [String: Int64] = [:]
    var clientModelUnpricedTokens: [String: [String: Int64]] = [:]

    static func fromDictionary(_ dict: [String: Any]) -> PeriodAggregate? {
        func int64(_ v: Any?) -> Int64? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            guard d.isFinite, d >= 0, d.rounded() == d, d <= Double(maxSafeInt) else { return nil }
            return n.int64Value
        }
        func dbl(_ v: Any?) -> Double? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        func intMap(_ v: Any?) -> [String: Int64]? {
            guard let raw = v as? [String: Any] else { return nil }
            var out = [String: Int64](minimumCapacity: raw.count)
            for (k, val) in raw {
                guard let parsed = int64(val) else { return nil }
                out[k] = parsed
            }
            return out
        }
        func dblMap(_ v: Any?) -> [String: Double]? {
            guard let raw = v as? [String: Any] else { return nil }
            var out = [String: Double](minimumCapacity: raw.count)
            for (k, val) in raw {
                guard let parsed = dbl(val) else { return nil }
                out[k] = parsed
            }
            return out
        }
        func nestedIntMap(_ v: Any?) -> [String: [String: Int64]]? {
            guard let raw = v as? [String: Any] else { return nil }
            var out = [String: [String: Int64]](minimumCapacity: raw.count)
            for (k, val) in raw {
                guard let sub = intMap(val) else { return nil }
                out[k] = sub
            }
            return out
        }
        func nestedDblMap(_ v: Any?) -> [String: [String: Double]]? {
            guard let raw = v as? [String: Any] else { return nil }
            var out = [String: [String: Double]](minimumCapacity: raw.count)
            for (k, val) in raw {
                guard let sub = dblMap(val) else { return nil }
                out[k] = sub
            }
            return out
        }

        guard let totalTokens = int64(dict["totalTokens"]),
              let costUsd = dbl(dict["costUsd"]),
              let cacheReadTokens = int64(dict["cacheReadTokens"]),
              let cacheWriteTokens = int64(dict["cacheWriteTokens"]),
              let outputTokens = int64(dict["outputTokens"]),
              let unpricedTokens = int64(dict["unpricedTokens"]),
              let clients = intMap(dict["clients"]),
              let models = intMap(dict["models"]),
              let clientCosts = dblMap(dict["clientCosts"]),
              let modelCosts = dblMap(dict["modelCosts"]),
              let clientModels = nestedIntMap(dict["clientModels"]),
              let clientModelCosts = nestedDblMap(dict["clientModelCosts"]),
              let clientCacheReads = intMap(dict["clientCacheReads"]),
              let modelCacheReads = intMap(dict["modelCacheReads"]),
              let clientCacheWrites = intMap(dict["clientCacheWrites"]),
              let modelCacheWrites = intMap(dict["modelCacheWrites"]),
              let clientOutputs = intMap(dict["clientOutputs"]),
              let modelOutputs = intMap(dict["modelOutputs"]),
              let clientUnpricedTokens = intMap(dict["clientUnpricedTokens"]),
              let modelUnpricedTokens = intMap(dict["modelUnpricedTokens"]),
              let clientModelUnpricedTokens = nestedIntMap(dict["clientModelUnpricedTokens"]) else {
            return nil
        }

        return PeriodAggregate(
            totalTokens: totalTokens,
            costUsd: costUsd,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            outputTokens: outputTokens,
            unpricedTokens: unpricedTokens,
            clients: clients,
            models: models,
            clientCosts: clientCosts,
            modelCosts: modelCosts,
            clientModels: clientModels,
            clientModelCosts: clientModelCosts,
            clientCacheReads: clientCacheReads,
            modelCacheReads: modelCacheReads,
            clientCacheWrites: clientCacheWrites,
            modelCacheWrites: modelCacheWrites,
            clientOutputs: clientOutputs,
            modelOutputs: modelOutputs,
            clientUnpricedTokens: clientUnpricedTokens,
            modelUnpricedTokens: modelUnpricedTokens,
            clientModelUnpricedTokens: clientModelUnpricedTokens
        )
    }

    mutating func applyDelta(client: String, model: String, delta: ModelBucket) -> Bool {
        guard delta.tokens >= 0, delta.cacheRead >= 0, delta.cacheWrite >= 0,
              delta.output >= 0, delta.unpriced >= 0, delta.cost >= 0.0, delta.cost.isFinite else {
            return false
        }
        guard delta.tokens <= Self.maxSafeInt - totalTokens,
              delta.cacheRead <= Self.maxSafeInt - cacheReadTokens,
              delta.cacheWrite <= Self.maxSafeInt - cacheWriteTokens,
              delta.output <= Self.maxSafeInt - outputTokens,
              delta.unpriced <= Self.maxSafeInt - unpricedTokens,
              (costUsd + delta.cost).isFinite else {
            return false
        }

        totalTokens += delta.tokens
        costUsd += delta.cost
        cacheReadTokens += delta.cacheRead
        cacheWriteTokens += delta.cacheWrite
        outputTokens += delta.output
        unpricedTokens += delta.unpriced

        if delta.tokens > 0 {
            clients[client] = (clients[client] ?? 0) + delta.tokens
            models[model] = (models[model] ?? 0) + delta.tokens
            var cm = clientModels[client] ?? [:]
            cm[model] = (cm[model] ?? 0) + delta.tokens
            clientModels[client] = cm

            // Match scanner.blood: component maps are populated for every active client/model.
            clientCacheReads[client] = (clientCacheReads[client] ?? 0) + delta.cacheRead
            modelCacheReads[model] = (modelCacheReads[model] ?? 0) + delta.cacheRead
            clientCacheWrites[client] = (clientCacheWrites[client] ?? 0) + delta.cacheWrite
            modelCacheWrites[model] = (modelCacheWrites[model] ?? 0) + delta.cacheWrite
            clientOutputs[client] = (clientOutputs[client] ?? 0) + delta.output
            modelOutputs[model] = (modelOutputs[model] ?? 0) + delta.output
        } else {
            if delta.cacheRead > 0 {
                clientCacheReads[client] = (clientCacheReads[client] ?? 0) + delta.cacheRead
                modelCacheReads[model] = (modelCacheReads[model] ?? 0) + delta.cacheRead
            }
            if delta.cacheWrite > 0 {
                clientCacheWrites[client] = (clientCacheWrites[client] ?? 0) + delta.cacheWrite
                modelCacheWrites[model] = (modelCacheWrites[model] ?? 0) + delta.cacheWrite
            }
            if delta.output > 0 {
                clientOutputs[client] = (clientOutputs[client] ?? 0) + delta.output
                modelOutputs[model] = (modelOutputs[model] ?? 0) + delta.output
            }
        }

        if delta.cost > 0.0 {
            clientCosts[client] = (clientCosts[client] ?? 0.0) + delta.cost
            modelCosts[model] = (modelCosts[model] ?? 0.0) + delta.cost
            var cmc = clientModelCosts[client] ?? [:]
            cmc[model] = (cmc[model] ?? 0.0) + delta.cost
            clientModelCosts[client] = cmc
        }

        if delta.unpriced > 0 {
            clientUnpricedTokens[client] = (clientUnpricedTokens[client] ?? 0) + delta.unpriced
            modelUnpricedTokens[model] = (modelUnpricedTokens[model] ?? 0) + delta.unpriced
            var cmu = clientModelUnpricedTokens[client] ?? [:]
            cmu[model] = (cmu[model] ?? 0) + delta.unpriced
            clientModelUnpricedTokens[client] = cmu
        }

        return true
    }

    func toDictionary() -> [String: Any] {
        [
            "totalTokens": totalTokens,
            "costUsd": costUsd,
            "cacheReadTokens": cacheReadTokens,
            "cacheWriteTokens": cacheWriteTokens,
            "outputTokens": outputTokens,
            "unpricedTokens": unpricedTokens,
            "capabilities": ["tokenComponents": true, "throughput": false] as [String: Any],
            "clients": clients,
            "models": models,
            "clientCosts": clientCosts,
            "modelCosts": modelCosts,
            "clientModels": clientModels,
            "clientModelCosts": clientModelCosts,
            "clientCacheReads": clientCacheReads,
            "modelCacheReads": modelCacheReads,
            "clientCacheWrites": clientCacheWrites,
            "modelCacheWrites": modelCacheWrites,
            "clientOutputs": clientOutputs,
            "modelOutputs": modelOutputs,
            "clientUnpricedTokens": clientUnpricedTokens,
            "modelUnpricedTokens": modelUnpricedTokens,
            "clientModelUnpricedTokens": clientModelUnpricedTokens
        ]
    }
}

private final class UsageIncrementalCollector {
    static let shared = UsageIncrementalCollector()

    private struct IncrementalAnchor {
        let dayKey: String
        let monthKey: String
        let timeZoneID: String
        let clients: [String]
        let deviceID: String
        let binaryStat: UsageFileStat?
        let pricingStat: [PricingFingerprint.Entry]
        let fullScanUptime: TimeInterval
        var todayBuckets: [String: [String: ModelBucket]]
        var today: PeriodAggregate
        var month: PeriodAggregate
        var allTime: PeriodAggregate
    }

    private let lock = NSLock()
    private var anchor: IncrementalAnchor?

    private init() {}

    func collect(binary: URL, clients: [String], deviceID: String, forceFull: Bool) throws -> UsageCollectResult {
        let scan = try UsageScan(clients: clients, deviceID: deviceID)
        ClientActivityWatcher.shared.configure(clients: scan.normalizedClients)

        let binaryStat = UsageFileStat.read(binary.resolvingSymlinksInPath().path)
        let pricingStat = PricingFingerprint.current()
        let (dirtyClients, pricingDirty, mustRescan) = ClientActivityWatcher.shared.consumeDirty(for: scan.normalizedClients)

        lock.lock()
        let currentAnchor = anchor
        lock.unlock()

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let anchorValid: Bool = {
            guard !forceFull, !pricingDirty, !mustRescan, let a = currentAnchor else { return false }
            guard a.dayKey == scan.dayKey,
                  a.monthKey == scan.monthKey,
                  a.timeZoneID == scan.timeZoneID,
                  a.clients == scan.normalizedClients,
                  a.deviceID == deviceID,
                  a.binaryStat == binaryStat,
                  a.pricingStat == pricingStat,
                  nowUptime - a.fullScanUptime < 3600 else { return false }
            return true
        }()

        // Case A: Idle skip — zero spawns, zero CPU.
        if anchorValid && dirtyClients.isEmpty {
            return .unchanged
        }

        // Case B: Targeted today-only incremental scan for dirty clients.
        if anchorValid, var nextAnchor = currentAnchor, !dirtyClients.isEmpty {
            let orderedDirty = scan.normalizedClients.filter { dirtyClients.contains($0) }
            if let incrementalResult = tryIncremental(scan: scan, binary: binary, dirtyClients: orderedDirty, anchor: &nextAnchor) {
                lock.lock()
                anchor = nextAnchor
                lock.unlock()
                return incrementalResult
            }
            // Fall through to full 3-window scan on any negative delta, failure, or schema mismatch.
        }

        // Case C: Full 3-window scan.
        do {
            let (body, periods, rawData) = try scan.runFullDetailed(binary: binary)
            if let todayDict = periods["today"] as? [String: Any],
               let monthDict = periods["month"] as? [String: Any],
               let allTimeDict = periods["allTime"] as? [String: Any],
               let todayAgg = PeriodAggregate.fromDictionary(todayDict),
               let monthAgg = PeriodAggregate.fromDictionary(monthDict),
               let allTimeAgg = PeriodAggregate.fromDictionary(allTimeDict),
               let todayBuckets = Self.parseTodayBuckets(from: rawData, allowedClients: Set(scan.normalizedClients)) {
                let newAnchor = IncrementalAnchor(
                    dayKey: scan.dayKey,
                    monthKey: scan.monthKey,
                    timeZoneID: scan.timeZoneID,
                    clients: scan.normalizedClients,
                    deviceID: deviceID,
                    binaryStat: binaryStat,
                    pricingStat: pricingStat,
                    fullScanUptime: ProcessInfo.processInfo.systemUptime,
                    todayBuckets: todayBuckets,
                    today: todayAgg,
                    month: monthAgg,
                    allTime: allTimeAgg
                )
                lock.lock()
                anchor = newAnchor
                lock.unlock()
            } else {
                lock.lock()
                anchor = nil
                lock.unlock()
            }
            return .updated(body)
        } catch {
            ClientActivityWatcher.shared.remarkDirty(dirtyClients)
            throw error
        }
    }

    private func tryIncremental(
        scan: UsageScan,
        binary: URL,
        dirtyClients: [String],
        anchor: inout IncrementalAnchor
    ) -> UsageCollectResult? {
        guard let rawData = try? scan.runTodayOnly(binary: binary, dirtyClients: dirtyClients),
              let newBuckets = Self.parseTodayBuckets(from: rawData, allowedClients: Set(dirtyClients)) else {
            return nil
        }

        var nextToday = anchor.today
        var nextMonth = anchor.month
        var nextAllTime = anchor.allTime
        var anyChange = false

        for client in dirtyClients {
            let oldModels = anchor.todayBuckets[client] ?? [:]
            let newModels = newBuckets[client] ?? [:]
            let allModelKeys = Set(oldModels.keys).union(newModels.keys)

            for model in allModelKeys {
                let old = oldModels[model] ?? ModelBucket()
                let cur = newModels[model] ?? ModelBucket()
                let dTokens = cur.tokens - old.tokens
                let dCacheRead = cur.cacheRead - old.cacheRead
                let dCacheWrite = cur.cacheWrite - old.cacheWrite
                let dOutput = cur.output - old.output
                let dUnpriced = cur.unpriced - old.unpriced
                let rawDCost = cur.cost - old.cost

                // Safety fallback: any negative counter (e.g. deleted transcript) forces a full scan.
                if dTokens < 0 || dCacheRead < 0 || dCacheWrite < 0 || dOutput < 0 || dUnpriced < 0 || rawDCost < -1e-9 || !rawDCost.isFinite {
                    return nil
                }
                let dCost = rawDCost <= 1e-9 ? 0.0 : rawDCost

                if dTokens == 0 && dCacheRead == 0 && dCacheWrite == 0 && dOutput == 0 && dUnpriced == 0 && dCost == 0.0 {
                    continue
                }
                anyChange = true

                let delta = ModelBucket(
                    tokens: dTokens,
                    cost: dCost,
                    cacheRead: dCacheRead,
                    cacheWrite: dCacheWrite,
                    output: dOutput,
                    unpriced: dUnpriced
                )
                guard nextToday.applyDelta(client: client, model: model, delta: delta),
                      nextMonth.applyDelta(client: client, model: model, delta: delta),
                      nextAllTime.applyDelta(client: client, model: model, delta: delta) else {
                    return nil
                }
            }
        }

        if !anyChange {
            return .unchanged
        }

        // Verify monotonicity invariant matching scanner.blood: today <= month <= allTime per client.
        for client in anchor.clients {
            let d = nextToday.clients[client] ?? 0
            let m = nextMonth.clients[client] ?? 0
            let a = nextAllTime.clients[client] ?? 0
            guard d <= m && m <= a else { return nil }
        }

        for client in dirtyClients {
            if let models = newBuckets[client], !models.isEmpty {
                anchor.todayBuckets[client] = models
            } else {
                anchor.todayBuckets.removeValue(forKey: client)
            }
        }
        anchor.today = nextToday
        anchor.month = nextMonth
        anchor.allTime = nextAllTime

        let trackedClients = anchor.clients.filter { (nextAllTime.clients[$0] ?? 0) > 0 }
        let periods: [String: Any] = [
            "today": nextToday.toDictionary(),
            "month": nextMonth.toDictionary(),
            "allTime": nextAllTime.toDictionary(),
            "trackedClients": trackedClients
        ]
        guard let body = try? scan.assembleBody(periods: periods) else { return nil }
        return .updated(body)
    }

    private static let reasoningClients: Set<String> = ["antigravity", "codex", "dsh", "zcode", "opencode", "hermes"]

    private static func parseTodayBuckets(
        from data: Data,
        allowedClients: Set<String>
    ) -> [String: [String: ModelBucket]]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let schema = exactNonNegativeInt64(root["schemaVersion"]), schema == 1,
              let windows = root["windows"] as? [String: Any],
              let today = windows["today"] as? [String: Any],
              today["groupBy"] as? String == "client,model",
              let entries = today["entries"] as? [[String: Any]] else {
            return nil
        }

        var buckets = [String: [String: ModelBucket]]()
        var runningTotal: Int64 = 0
        var runningCost: Double = 0.0

        for row in entries {
            guard let rawClient = row["client"] as? String,
                  let rawModel = row["model"] as? String,
                  let input = exactNonNegativeInt64(row["input"]),
                  let output = exactNonNegativeInt64(row["output"]),
                  let cacheRead = exactNonNegativeInt64(row["cacheRead"]),
                  let cacheWrite = exactNonNegativeInt64(row["cacheWrite"]),
                  let rawReasoning = exactNonNegativeInt64(row["reasoning"]),
                  let cost = finiteNonNegativeDouble(row["cost"]) else {
                return nil
            }
            let client: String
            switch rawClient {
            case "antigravity-cli", "antigravity-extension": client = "antigravity"
            default: client = rawClient
            }
            let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard allowedClients.contains(client), !model.isEmpty else { return nil }

            let reasoning = reasoningClients.contains(client) ? rawReasoning : 0
            var tokens: Int64 = 0
            for part in [input, output, cacheRead, cacheWrite, reasoning] {
                guard part <= PeriodAggregate.maxSafeInt - runningTotal - tokens else { return nil }
                tokens += part
            }

            let unpriced: Int64
            if let rawUnpriced = row["unpricedTokens"], !(rawUnpriced is NSNull) {
                guard let parsed = exactNonNegativeInt64(rawUnpriced) else { return nil }
                unpriced = parsed
            } else {
                unpriced = 0
            }
            guard unpriced <= tokens, (runningCost + cost).isFinite else { return nil }
            if tokens == 0 { continue }

            runningTotal += tokens
            runningCost += cost

            var clientMap = buckets[client] ?? [:]
            var bucket = clientMap[model] ?? ModelBucket()
            bucket.tokens += tokens
            bucket.cost += cost
            bucket.cacheRead += cacheRead
            bucket.cacheWrite += cacheWrite
            bucket.output += output + reasoning
            bucket.unpriced += unpriced
            clientMap[model] = bucket
            buckets[client] = clientMap
        }
        return buckets
    }

    private static func exactNonNegativeInt64(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d >= 0, d.rounded() == d, d <= Double(PeriodAggregate.maxSafeInt) else { return nil }
        return n.int64Value
    }

    private static func finiteNonNegativeDouble(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d >= 0.0 else { return nil }
        return d
    }
}

// MARK: - UsageScan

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
    let dayKey: String
    let monthKey: String

    var normalizedClients: [String] { clients }
    var timeZoneID: String { calendar.timeZone.identifier }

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

    private static func expandSources(_ list: [String]) -> [String] {
        list.flatMap { client in
            client == "antigravity" ? [client, "antigravity-cli", "antigravity-extension"] : [client]
        }
    }

    var arguments: [String] {
        let sources = Self.expandSources(clients)
        return ["--offline", "--bucket-timezone", calendar.timeZone.identifier, "--json",
                "--window", "today:\(dayKey):\(dayKey)", "--window", "month:\(monthKey)-01:\(dayKey)",
                "--window", "allTime:2024-01-01:", "--client", sources.joined(separator: ","),
                "--group-by", "client,model", "--no-spinner"]
    }

    private func todayOnlyArguments(for dirtyClients: [String]) -> [String] {
        let sources = Self.expandSources(dirtyClients)
        return ["--offline", "--bucket-timezone", calendar.timeZone.identifier, "--json",
                "--window", "today:\(dayKey):\(dayKey)",
                "--client", sources.joined(separator: ","),
                "--group-by", "client,model", "--no-spinner"]
    }

    private func buildEnvironment(home: URL?) -> [String: String] {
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
            env["RAYON_NUM_THREADS"] = "2"
        }
        return env
    }

    func run(binary: URL, home: URL? = nil, timeout: TimeInterval = 300) throws -> [String: Any] {
        let env = buildEnvironment(home: home)
        if home == nil && clients.contains("antigravity") {
            refreshIDECache(binary: binary, env: env)
        }
        let args = arguments + (home.map { ["--home", $0.path] } ?? [])
        return try record(from: execute(binary: binary, args: args, env: env, timeout: timeout))
    }

    func runFullDetailed(binary: URL, timeout: TimeInterval = 300) throws -> ([String: Any], [String: Any], Data) {
        let env = buildEnvironment(home: nil)
        if clients.contains("antigravity") {
            refreshIDECache(binary: binary, env: env)
        }
        let rawData = try execute(binary: binary, args: arguments, env: env, timeout: timeout)
        let periods = try decodePeriods(from: rawData)
        let body = try assembleBody(periods: periods)
        return (body, periods, rawData)
    }

    func runTodayOnly(binary: URL, dirtyClients: [String], timeout: TimeInterval = 120) throws -> Data {
        let env = buildEnvironment(home: nil)
        if dirtyClients.contains("antigravity") {
            refreshIDECache(binary: binary, env: env)
        }
        return try execute(binary: binary, args: todayOnlyArguments(for: dirtyClients), env: env, timeout: timeout)
    }

    // Antigravity IDE is a cache-backed source. The separate CLI and extension
    // readers run independently, even when no local language server is active.
    private static let nextRefresh = OSAllocatedUnfairLock(initialState: DispatchTime(uptimeNanoseconds: 0))

    private static func isAntigravityDesktopLanguageServerRunning() -> Bool {
        let countBytes = proc_listallpids(nil, 0)
        guard countBytes > 0 else { return false }
        let estimatedCount = Int(countBytes) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: estimatedCount)
        let actualBytes = pids.withUnsafeMutableBufferPointer { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count * MemoryLayout<pid_t>.size))
        }
        guard actualBytes > 0 else { return false }
        let pidCount = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.size)
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard length > 0 else { continue }
            let path = String(cString: pathBuffer).lowercased()
            if path.contains("language_server"),
               !path.contains("antigravity-cli"),
               !path.contains("antigravity-acp"),
               !path.contains("/.t3/"),
               (path.contains("antigravity.app") ||
                path.contains("/antigravity/") ||
                path.contains("/.antigravity/") ||
                path.contains("antigravity-ide")) {
                return true
            }
        }
        return false
    }

    private func refreshIDECache(binary: URL, env: [String: String]) {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
        guard ["antigravity", "antigravity-ide", "antigravity-backup"].contains(where: {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }) else { return }
        // Fast in-process gate (<0.5 ms): skip spawning `tokscale antigravity sync` unless
        // a desktop/IDE Antigravity language server is actually running.
        guard Self.isAntigravityDesktopLanguageServerRunning() else { return }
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

    private static let scanScratchLock = NSLock()
    private static var scanScratch = Data(count: 64 * 1024)

    private func decodePeriods(from data: Data) throws -> [String: Any] {
        var input = Data(#"{"clients":"#.utf8)
        input.append(try JSONEncoder().encode(clients))
        input.append(contentsOf: #","report":"#.utf8)
        input.append(data)
        input.append(0x7d)
        let encoded: Data? = Self.scanScratchLock.withLock {
            while true {
                let capacity = Self.scanScratch.count
                let size = input.withUnsafeBytes { source in
                    Self.scanScratch.withUnsafeMutableBytes { dest in
                        kelvin_scan(source.bindMemory(to: UInt8.self).baseAddress, source.count,
                                    dest.bindMemory(to: UInt8.self).baseAddress, dest.count)
                    }
                }
                if size > 0 && size <= capacity {
                    return Self.scanScratch.prefix(Int(size))
                }
                guard capacity < 2 * 1024 * 1024 else { return nil }
                Self.scanScratch = Data(count: min(2 * 1024 * 1024, capacity * 2))
            }
        }
        guard let encoded,
              let periods = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw Failure.invalidReport
        }
        return periods
    }

    func assembleBody(periods: [String: Any]) throws -> [String: Any] {
        guard let day = calendar.dateInterval(of: .day, for: now),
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

    func record(from data: Data) throws -> [String: Any] {
        try assembleBody(periods: decodePeriods(from: data))
    }
}
