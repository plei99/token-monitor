import Foundation

@main
struct HubTests {
    static func main() throws {
        if CommandLine.arguments.last == "--live-read" {
            let folder = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Token Monitor")
            func read(_ name: String) throws -> [String: Any] {
                let data = try Data(contentsOf: folder.appendingPathComponent(name))
                return try JSONSerialization.jsonObject(with: data) as! [String: Any]
            }
            let settings = try read("settings.json")
            let credentials = try read("credentials.json")["credentials"] as! [String: Any]
            guard let client = Hub(settings: settings, credentials: credentials) else {
                throw Hub.Failure.unavailable
            }
            let rows = try client.devices()
            print("Read", rows.count, "devices. Local record present:",
                  rows.contains { $0["deviceId"] as? String == settings["deviceId"] as? String })
            return
        }

        func make(_ url: String, token: String = "fixture") -> Hub? {
            Hub(settings: ["hubMode": "client", "hubUrl": url],
                credentials: ["hub": ["clientSecret": token]])
        }
        for value in ["http://127.0.0.1", "http://[::1]:17321", "https://example.org",
                      "http://100.64.0.0", "http://100.127.255.255", "http://[fd7a:115c:a1e0::12]"] {
            precondition(make(value) != nil, value)
        }
        for value in ["file:///tmp", "http://example.org", "http://100.63.255.255",
                      "http://100.128.0.0", "http://100.64.0.1.example.org",
                      "https://example.org?secret=x", "https://example.org#x",
                      "http://user@127.0.0.1", "http://[2001:db8::1]"] {
            precondition(make(value) == nil, value)
        }
        precondition(make("https://example.org", token: "\r\nInvalid") == nil)
        guard let port = Int(CommandLine.arguments[1]) else { fatalError("Expected local port") }
        let origin = "http://127.0.0.1:\(port)"
        let client = make(origin + "/test/")!
        let rows = try client.devices()
        precondition(rows.count == 1 && rows[0]["deviceId"] as? String == "test")
        try client.post(["deviceId": "test", "today": ["totalTokens": 10]])
        for path in ["bad", "redirect", "unauthorized", "large", "missing"] {
            do {
                _ = try make(origin + "/" + path)!.devices()
                fatalError("Accepted invalid response")
            } catch Hub.Failure.status(302) where path == "redirect" {
            } catch Hub.Failure.status(401) where path == "unauthorized" {
            } catch Hub.Failure.tooLarge where path == "large" {
            } catch Hub.Failure.invalidResponse where path == "bad" || path == "missing" {
            }
        }
        do {
            try client.post(["deviceId": "wrong"])
            fatalError("Acknowledged a different device")
        } catch Hub.Failure.invalidResponse {}
        do {
            try client.post(["deviceId": "large", "payload": String(repeating: "x", count: 2_097_152)])
            fatalError("Sent oversized payload")
        } catch Hub.Failure.tooLarge {}
        print("Hub transport checks passed")
    }
}
