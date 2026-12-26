import Foundation

// Run tests/run.sh from the checkout. Its optional first argument is a vendored scanner path.
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }

let lock = root.appendingPathComponent("data")
do {
    let lease = CollectorLease(directory: lock)!
    withExtendedLifetime(lease) {
        precondition(CollectorLease(directory: lock) == nil)
    }
}
precondition(CollectorLease(directory: lock) != nil)
let marker = lock.appendingPathComponent("agent.pid")
try String(getppid()).write(to: marker, atomically: true, encoding: .utf8)
precondition(CollectorLease(directory: lock) == nil)
try "\(getppid()) sqlite".write(to: marker, atomically: true, encoding: .utf8)
precondition(CollectorLease(directory: lock) != nil)
let symlinkRoot = root.appendingPathComponent("symlink")
try FileManager.default.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
try FileManager.default.createSymbolicLink(at: symlinkRoot.appendingPathComponent("collector-lock.sqlite"),
                                          withDestinationURL: lock.appendingPathComponent("collector-lock.sqlite"))
precondition(CollectorLease(directory: symlinkRoot) == nil)

let zone = TimeZone(identifier: "America/Los_Angeles")!
let date = ISO8601DateFormatter().date(from: "2026-03-08T18:00:00Z")!
let scan = try UsageScan(clients: UsageScan.supported, deviceID: "test", now: date, zone: zone)
let base: [String: Any] = ["input": 7, "output": 4, "cacheRead": 2, "cacheWrite": 1,
                           "reasoning": 2, "model": "MyMODEL", "cost": 0.125]
let entries = ["claude", "codex", "antigravity", "antigravity-cli", "antigravity-extension"].map { id in
    base.merging(["client": id]) { _, new in new }
}
func record(_ rows: [[String: Any]], schema: Int = 1) throws -> [String: Any] {
    let window: [String: Any] = ["groupBy": "client,model", "entries": rows]
    let body: [String: Any] = ["schemaVersion": schema, "windows": ["today": window, "month": window, "allTime": window]]
    return try scan.record(from: JSONSerialization.data(withJSONObject: body))
}
let missing = try record([])
precondition(missing["trackedClients"] as! [String] == [])
let result = try record(entries)
let windows = result["periodWindows"] as! [String: Any]
let today = windows["today"] as! [String: String]
precondition(today["key"] == "2026-03-08" && today["endsAt"] == "2026-03-09T07:00:00.000Z")
precondition((windows["month"] as! [String: String])["endsAt"] == "2026-04-01T07:00:00.000Z")
let totals = result["allTime"] as! [String: Any]
precondition(totals["totalTokens"] as! Int64 == 78)
precondition(totals["costUsd"] as! Double == 0.625)
precondition(totals["models"] as! [String: Int64] == ["mymodel": 78])
precondition(totals["clients"] as! [String: Int64] == ["claude": 14, "codex": 16, "antigravity": 48])
precondition(result["trackedClients"] as! [String] == ["claude", "codex", "antigravity"])
precondition(result["history"] == nil && result["limits"] == nil)
precondition(JSONSerialization.isValidJSONObject(result))
precondition((try? record(entries, schema: 2)) == nil)
for patch: [String: Any] in [["input": -1], ["client": "cursor"], ["input": Int64.max], ["output": 1.2]] {
    precondition((try? record([entries[0].merging(patch) { _, new in new }])) == nil)
}
precondition((try? UsageScan(clients: ["cursor"], deviceID: "test")) == nil)
precondition((try? UsageScan(clients: [], deviceID: "test")) == nil)
precondition((try? scan.run(binary: URL(fileURLWithPath: "/usr/bin/false"), home: root)) == nil)

// Exercise the real scanner on a synthetic home. Never consult real session roots.
let binary = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "node_modules/@tokscale/cli-darwin-arm64/bin/tokscale")
let project = root.appendingPathComponent(".claude/projects/test")
try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
let line = """
{"type":"assistant","timestamp":"2026-03-08T18:00:00Z","sessionId":"sample","requestId":"a","message":{"id":"x","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":20,"output_tokens":4,"cache_read_input_tokens":10,"cache_creation_input_tokens":2}}}
"""
try (line + "\n").write(to: project.appendingPathComponent("sample.jsonl"), atomically: true, encoding: .utf8)
let actual = try scan.run(binary: binary, home: root)
for period in ["today", "month", "allTime"] {
    let values = actual[period] as! [String: Any]
    precondition(values["totalTokens"] as! Int64 == 36)
    precondition(values["clients"] as! [String: Int64] == ["claude": 36])
    precondition(values["costUsd"] as! Double > 0)
}
if let output = CommandLine.arguments.dropFirst(2).first {
    try JSONSerialization.data(withJSONObject: actual).write(to: URL(fileURLWithPath: output))
}
print("Collector tests passed (lease, DST, aliases, malformed rows, all ten filters, native Tokscale)")
