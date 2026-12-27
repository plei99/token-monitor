import Foundation
import Darwin
import CryptoKit

enum HubDevicesResult {
    case unchanged
    case changed([[String: Any]], Data)
}

/// The desktop client only talks to the configured Hub. Keep the shared
/// secret out of URLs, caches, redirects, log messages and widget snapshots.
final class Hub {
    enum Failure: Error {
        case unavailable, invalidResponse, badPayload, tooLarge, status(Int)
    }

    private let base: URL
    private let token: String
    private let receiver = HubReceiver()
    private let session: URLSession

    init?(settings: [String: Any], credentials: [String: Any]) {
        guard settings["hubMode"] as? String == "client",
              let raw = settings["hubUrl"] as? String,
              let url = URL(string: raw, encodingInvalidCharacters: false),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let host = url.host, !host.isEmpty,
              url.scheme == "https" || (url.scheme == "http" && Self.privateEndpoint(host)),
              let auth = credentials["hub"] as? [String: Any],
              let secret = auth["clientSecret"] as? String, !secret.isEmpty,
              secret.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        base = url
        token = secret
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // No DNS resolution or suffix matching for clear-text transport. Allow
    // loopback and literal Tailscale addresses (100.64/10, fd7a:115c:a1e0::/48).
    private static func privateEndpoint(_ host: String) -> Bool {
        if host == "localhost" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            return ip >> 24 == 127 || ip & 0xffc0_0000 == 0x6440_0000
        }
        let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        return withUnsafeBytes(of: v6) { bytes in
            bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) ||
            (bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1)
        }
    }

    func devices() throws -> [[String: Any]] {
        guard case let .changed(devices, _) = try devicesIfChanged(previousHash: nil)
        else { throw Failure.invalidResponse }
        return devices
    }

    func devicesIfChanged(previousHash: Data?) throws -> HubDevicesResult {
        let url = base.appendingPathComponent("api/devices").appending(queryItems: [
            URLQueryItem(name: "sessions", value: "0")
        ])
        guard let (payload, digest) = try changed(DeviceList.self, at: url, previousHash: previousHash)
        else { return .unchanged }
        return .changed(payload.devices.map(\.record), digest)
    }

    func historyPayloadIfChanged(previousHash: Data?) throws -> (HistoryPayload, Data)? {
        try changed(HistoryPayload.self, at: base.appendingPathComponent("api/history"), previousHash: previousHash)
    }

    /// Fetch the raw `history` object for a single device ID (used rarely to roll
    /// today's live usage into the Hub's persistent daily history without losing prior days).
    func ownHistory(deviceId: String) throws -> [String: Any]? {
        let url = base.appendingPathComponent("api/devices").appending(queryItems: [
            URLQueryItem(name: "sessions", value: "0")
        ])
        let response = try request(URLRequest(url: url))
        guard let root = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any],
              let devices = root["devices"] as? [[String: Any]] else { return nil }
        return devices.first(where: { $0["deviceId"] as? String == deviceId })?["history"] as? [String: Any]
    }

    private func changed<T: Decodable>(_ type: T.Type, at url: URL, previousHash: Data?) throws -> (T, Data)? {
        let response = try request(URLRequest(url: url))
        let digest = Data(SHA256.hash(data: response))
        if digest == previousHash { return nil }
        guard let payload = try? JSONDecoder().decode(type, from: response)
        else { throw Failure.invalidResponse }
        return (payload, digest)
    }

    func post(_ payload: [String: Any]) throws {
        guard let id = payload["deviceId"] as? String, !id.isEmpty,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            throw Failure.badPayload
        }
        guard data.count <= 2 * 1024 * 1024 else { throw Failure.tooLarge }
        var upload = URLRequest(url: base.appendingPathComponent("api/ingest"))
        upload.httpMethod = "POST"
        upload.httpBody = data
        upload.setValue("application/json", forHTTPHeaderField: "Content-Type")
        upload.setValue("minimal", forHTTPHeaderField: "x-token-monitor-response")
        let response = try request(upload)
        guard let receipt = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any],
              receipt["ok"] as? Bool == true, receipt["deviceId"] as? String == id else {
            throw Failure.invalidResponse
        }
    }

    // Called by the daemon worker, never by the main run loop.
    private func request(_ request: URLRequest) throws -> Data {
        var wire = request
        wire.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        wire.setValue("application/json", forHTTPHeaderField: "Accept")
        return try receiver.run(session.dataTask(with: wire))
    }
}

// Decode summary trends plus lightweight per-client daily totals (last 30 days).
struct HistoryPayload: Decodable {
    let activeDays: Int
    let daily: [Row]
    let monthly: [Row]
    let perClientDaily: [String: [Row]]

    private enum Field: String, CodingKey { case daily, dailyTotals, monthly }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let days = try fields.decodeIfPresent([Row].self, forKey: .dailyTotals) ?? []
        let months = try fields.decodeIfPresent([Row].self, forKey: .monthly) ?? []
        let dayKey = #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#
        let monthKey = #/[0-9]{4}-[0-9]{2}/#
        let validDays = days.filter { $0.day.wholeMatch(of: dayKey) != nil }
        let validMonths = months.filter { $0.day.wholeMatch(of: monthKey) != nil }
        activeDays = validDays.reduce(0) { $0 + ($1.tokens > 0 ? 1 : 0) }
        daily = Array(validDays.sorted { $0.day < $1.day }.suffix(30))
        monthly = Array(validMonths.sorted { $0.day < $1.day }.suffix(12))

        let detailed = (try? fields.decodeIfPresent([DetailedDay].self, forKey: .daily)) ?? []
        let validDetailed = detailed.filter { $0.date.wholeMatch(of: dayKey) != nil }
            .sorted { $0.date < $1.date }
            .suffix(30)
        var byClient = [String: [Row]]()
        for entry in validDetailed {
            for (rawKey, stats) in entry.perClient {
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !key.isEmpty, stats.tokens >= 0, stats.cost >= 0 else { continue }
                byClient[key, default: []].append(Row(day: entry.date, tokens: stats.tokens, cost: stats.cost))
            }
        }
        perClientDaily = byClient
    }

    private struct DetailedDay: Decodable {
        let date: String
        let perClient: [String: ClientStats]

        private enum Field: String, CodingKey { case date, perClient }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            date = try fields.decodeIfPresent(String.self, forKey: .date) ?? ""
            perClient = try fields.decodeIfPresent([String: ClientStats].self, forKey: .perClient) ?? [:]
        }
    }

    private struct ClientStats: Decodable {
        let tokens: Int64
        let cost: Double

        private enum Field: String, CodingKey { case tokens, cost }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            cost = try fields.decodeIfPresent(Double.self, forKey: .cost) ?? 0
            if let count = try? fields.decode(Int64.self, forKey: .tokens) {
                tokens = count
            } else {
                let count = try fields.decodeIfPresent(Double.self, forKey: .tokens) ?? 0
                tokens = Int64(count.rounded(.towardZero))
            }
        }
    }

    struct Row: Decodable {
        let day: String
        let tokens: Int64
        let cost: Double

        private enum Field: String, CodingKey { case date, month, tokens, cost }

        init(day: String, tokens: Int64, cost: Double) {
            self.day = day
            self.tokens = tokens
            self.cost = cost
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            day = try fields.decodeIfPresent(String.self, forKey: .date)
                ?? fields.decodeIfPresent(String.self, forKey: .month) ?? ""
            cost = try fields.decodeIfPresent(Double.self, forKey: .cost) ?? 0
            if let count = try? fields.decode(Int64.self, forKey: .tokens) {
                tokens = count
            } else {
                let count = try fields.decodeIfPresent(Double.self, forKey: .tokens) ?? 0
                guard let whole = Int64(exactly: count.rounded(.towardZero)) else { throw Hub.Failure.invalidResponse }
                tokens = whole
            }
            guard tokens >= 0, cost >= 0 else { throw Hub.Failure.invalidResponse }
        }
    }
}

// Only materialize fields used by the projections and the upload guard. Limits
// must round-trip intact, including provider fields this build doesn't know.
private struct DeviceList: Decodable {
    let devices: [Device]

    struct Device: Decodable {
        private enum Field: String, CodingKey {
            case deviceId, updatedAt, receivedAt, periodWindows, limits, trackedClients, history
            case periods, today, month, allTime, totalTokens, costUsd, clients, clientCosts
            case models, modelCosts
            case clientCacheReads, clientCacheWrites, clientOutputs, clientUnclassifiedTokens
            case clientModels, clientModelCosts
        }

        private struct HistorySlice: Decodable {
            let daily: [RecentDay]
            private enum Field: String, CodingKey { case daily }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Field.self)
                let all = (try? c.decodeIfPresent([RecentDay].self, forKey: .daily)) ?? []
                let dayKey = #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#
                daily = Array(all.filter { $0.date.wholeMatch(of: dayKey) != nil }
                    .sorted { $0.date < $1.date }
                    .suffix(10))
            }
        }

        private struct RecentDay: Decodable {
            let date: String
            let tokens: Int64
            let cost: Double
            let perClient: [String: ClientEntry]
            let perModel: [String: ModelEntry]

            private enum Field: String, CodingKey { case date, tokens, cost, perClient, perModel }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Field.self)
                date = (try? c.decodeIfPresent(String.self, forKey: .date)) ?? ""
                cost = max(0, (try? c.decodeIfPresent(Double.self, forKey: .cost)) ?? 0)
                if let t = try? c.decode(Int64.self, forKey: .tokens) {
                    tokens = max(0, t)
                } else {
                    let d = (try? c.decodeIfPresent(Double.self, forKey: .tokens)) ?? 0
                    tokens = max(0, Int64(d.rounded(.towardZero)))
                }
                perClient = (try? c.decodeIfPresent([String: ClientEntry].self, forKey: .perClient)) ?? [:]
                perModel = (try? c.decodeIfPresent([String: ModelEntry].self, forKey: .perModel)) ?? [:]
            }

            var record: [String: Any] {
                var clients = [String: [String: Any]]()
                for (k, v) in perClient {
                    clients[k] = [
                        "tokens": v.tokens,
                        "cost": v.cost,
                        "cacheReadTokens": v.cacheReadTokens,
                        "cacheWriteTokens": v.cacheWriteTokens,
                        "outputTokens": v.outputTokens,
                        "unclassifiedTokens": v.unclassifiedTokens
                    ]
                }
                var models = [String: [String: Any]]()
                for (k, v) in perModel {
                    models[k] = ["tokens": v.tokens, "cost": v.cost]
                }
                return [
                    "date": date,
                    "tokens": tokens,
                    "cost": cost,
                    "perClient": clients,
                    "perModel": models
                ]
            }
        }

        private struct ClientEntry: Decodable {
            let tokens: Int64
            let cost: Double
            let cacheReadTokens: Int64
            let cacheWriteTokens: Int64
            let outputTokens: Int64
            let unclassifiedTokens: Int64

            private enum Field: String, CodingKey {
                case tokens, cost, cacheReadTokens, cacheWriteTokens, outputTokens, unclassifiedTokens
            }

            private static func readInt(_ c: KeyedDecodingContainer<Field>, _ key: Field) -> Int64 {
                if let t = try? c.decode(Int64.self, forKey: key) { return max(0, t) }
                let d = (try? c.decodeIfPresent(Double.self, forKey: key)) ?? 0
                return max(0, Int64(d.rounded(.towardZero)))
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Field.self)
                tokens = Self.readInt(c, .tokens)
                cost = max(0, (try? c.decodeIfPresent(Double.self, forKey: .cost)) ?? 0)
                cacheReadTokens = Self.readInt(c, .cacheReadTokens)
                cacheWriteTokens = Self.readInt(c, .cacheWriteTokens)
                outputTokens = Self.readInt(c, .outputTokens)
                unclassifiedTokens = Self.readInt(c, .unclassifiedTokens)
            }
        }

        private struct ModelEntry: Decodable {
            let tokens: Int64
            let cost: Double

            private enum Field: String, CodingKey { case tokens, cost }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Field.self)
                if let t = try? c.decode(Int64.self, forKey: .tokens) {
                    tokens = max(0, t)
                } else {
                    let d = (try? c.decodeIfPresent(Double.self, forKey: .tokens)) ?? 0
                    tokens = max(0, Int64(d.rounded(.towardZero)))
                }
                cost = max(0, (try? c.decodeIfPresent(Double.self, forKey: .cost)) ?? 0)
            }
        }

        let record: [String: Any]

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Field.self)
            let id = try root.decode(String.self, forKey: .deviceId)
            guard !id.isEmpty else { throw Hub.Failure.invalidResponse }
            var row: [String: Any] = ["deviceId": id]
            for key in [Field.updatedAt, .receivedAt, .periodWindows, .limits, .trackedClients] where root.contains(key) {
                row[key.rawValue] = try root.decode(JSONValue.self, forKey: key).value
            }
            if root.contains(.history), let slice = try? root.decodeIfPresent(HistorySlice.self, forKey: .history), !slice.daily.isEmpty {
                row["recentDaily"] = slice.daily.map(\.record)
            }
            let nested = root.contains(.periods) && ((try? root.decodeNil(forKey: .periods)) != true)
            let source = nested ? try root.nestedContainer(keyedBy: Field.self, forKey: .periods) : root
            var periods = [String: Any]()
            for name in [Field.today, .month, .allTime] where source.contains(name) {
                let period = try source.nestedContainer(keyedBy: Field.self, forKey: name)
                var values = [String: Any]()
                for key in [Field.totalTokens, .costUsd, .clients, .clientCosts] where period.contains(key) {
                    values[key.rawValue] = try period.decode(JSONValue.self, forKey: key).value
                }
                values["models"] = try period.decodeIfPresent([String: Int64].self, forKey: .models)
                values["modelCosts"] = try period.decodeIfPresent([String: Double].self, forKey: .modelCosts)
                values["clientCacheReads"] = try? period.decodeIfPresent([String: Int64].self, forKey: .clientCacheReads)
                values["clientCacheWrites"] = try? period.decodeIfPresent([String: Int64].self, forKey: .clientCacheWrites)
                values["clientOutputs"] = try? period.decodeIfPresent([String: Int64].self, forKey: .clientOutputs)
                values["clientUnclassifiedTokens"] = try? period.decodeIfPresent([String: Int64].self, forKey: .clientUnclassifiedTokens)
                values["clientModels"] = try? period.decodeIfPresent([String: [String: Int64]].self, forKey: .clientModels)
                values["clientModelCosts"] = try? period.decodeIfPresent([String: [String: Double]].self, forKey: .clientModelCosts)
                periods[name.rawValue] = values
            }
            if nested { row["periods"] = periods }
            else { row.merge(periods) { _, value in value } }
            record = row
        }
    }

    private struct JSONValue: Decodable {
        let value: Any

        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            if field.decodeNil() { value = NSNull() }
            else if let text = try? field.decode(String.self) { value = text }
            else if let flag = try? field.decode(Bool.self) { value = flag }
            else if let integer = try? field.decode(Int64.self) { value = integer }
            else if let number = try? field.decode(Double.self) { value = number }
            else if let array = try? field.decode([JSONValue].self) { value = array.map(\.value) }
            else { value = try field.decode([String: JSONValue].self).mapValues(\.value) }
        }
    }
}

// The session serializes delegate callbacks. The worker registers a transfer
// before resume and reads its fields only after the completion signal.
private final class HubReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Transfer {
        let done = DispatchSemaphore(value: 0)
        var data = Data()
        var failure: Hub.Failure?
    }

    private let limit = 16 * 1024 * 1024
    private let lock = NSLock()
    private var transfers = [Int: Transfer]()

    func run(_ task: URLSessionDataTask) throws -> Data {
        let transfer = Transfer()
        lock.withLock { transfers[task.taskIdentifier] = transfer }
        task.resume()
        guard transfer.done.wait(timeout: .now() + 22) == .success else {
            lock.withLock { _ = transfers.removeValue(forKey: task.taskIdentifier) }
            task.cancel()
            throw Hub.Failure.unavailable
        }
        if let failure = transfer.failure { throw failure }
        return transfer.data
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = lock.withLock({ transfers[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 { transfer.failure = .status(http.statusCode) }
            else if response.expectedContentLength > limit { transfer.failure = .tooLarge }
        } else { transfer.failure = .invalidResponse }
        completionHandler(transfer.failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive piece: Data) {
        guard let transfer = lock.withLock({ transfers[dataTask.taskIdentifier] }),
              transfer.failure == nil else { return }
        guard piece.count <= limit - transfer.data.count else {
            transfer.failure = .tooLarge
            dataTask.cancel()
            return
        }
        transfer.data.append(piece)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        if error != nil && transfer.failure == nil { transfer.failure = .unavailable }
        transfer.done.signal()
    }
}
