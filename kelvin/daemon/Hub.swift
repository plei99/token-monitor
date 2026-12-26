import Foundation
import Darwin

/// The desktop client only talks to the configured Hub. Keep the shared
/// secret out of URLs, caches, redirects, log messages and widget snapshots.
struct Hub {
    enum Failure: Error {
        case unavailable, invalidResponse, badPayload, tooLarge, status(Int)
    }

    private let base: URL
    private let token: String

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
    }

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
        let url = base.appendingPathComponent("api/devices").appending(queryItems: [
            URLQueryItem(name: "sessions", value: "0")
        ])
        let object = try request(URLRequest(url: url))
        guard let devices = object["devices"] as? [[String: Any]],
              devices.allSatisfy({ ($0["deviceId"] as? String)?.isEmpty == false }) else {
            throw Failure.invalidResponse
        }
        return devices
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
        let receipt = try request(upload)
        guard receipt["ok"] as? Bool == true, receipt["deviceId"] as? String == id else {
            throw Failure.invalidResponse
        }
    }

    // Called by the daemon worker, never by the main run loop.
    private func request(_ request: URLRequest) throws -> [String: Any] {
        var wire = request
        wire.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        wire.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        let receiver = HubReceiver()
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: wire).resume()
        let response = try receiver.result()
        guard let object = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any] else {
            throw Failure.invalidResponse
        }
        return object
    }
}

/// One receiver per transaction. URLSession serializes its callbacks; only
/// access the result after the completion callback signals the waiting worker.
private final class HubReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let limit = 16 * 1024 * 1024
    private var data = Data()
    private var failure: Hub.Failure?

    func result() throws -> Data {
        guard done.wait(timeout: .now() + 22) == .success else { throw Hub.Failure.unavailable }
        if let failure { throw failure }
        return data
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 { failure = .status(http.statusCode) }
            else if response.expectedContentLength > limit { failure = .tooLarge }
        } else { failure = .invalidResponse }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive piece: Data) {
        guard piece.count <= limit - data.count else {
            failure = .tooLarge
            dataTask.cancel()
            return
        }
        data.append(piece)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil && failure == nil { failure = .unavailable }
        done.signal()
    }
}
