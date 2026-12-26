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
        let response = try request(URLRequest(url: url))
        let digest = Data(SHA256.hash(data: response))
        if digest == previousHash { return .unchanged }
        guard let payload = try? JSONDecoder().decode(DeviceList.self, from: response)
        else { throw Failure.invalidResponse }
        return .changed(payload.devices.map(\.record), digest)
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

// Only materialize fields used by the projections and the upload guard. Limits
// must round-trip intact, including provider fields this build doesn't know.
private struct DeviceList: Decodable {
    let devices: [Device]

    struct Device: Decodable {
        private enum Field: String, CodingKey {
            case deviceId, updatedAt, receivedAt, periodWindows, limits, trackedClients
            case periods, today, month, allTime, totalTokens, costUsd, clients, clientCosts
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
            let nested = root.contains(.periods) && ((try? root.decodeNil(forKey: .periods)) != true)
            let source = nested ? try root.nestedContainer(keyedBy: Field.self, forKey: .periods) : root
            var periods = [String: Any]()
            for name in [Field.today, .month, .allTime] where source.contains(name) {
                let period = try source.nestedContainer(keyedBy: Field.self, forKey: name)
                var values = [String: Any]()
                for key in [Field.totalTokens, .costUsd, .clients, .clientCosts] where period.contains(key) {
                    values[key.rawValue] = try period.decode(JSONValue.self, forKey: key).value
                }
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
