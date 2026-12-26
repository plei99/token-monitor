import Foundation
import Darwin

// Compile alongside ClaudeCLI.swift. The child path re-enters this fixture,
// never the installed Claude binary.
let key = "sha256:" + String(repeating: "a", count: 64)
let fixture = """
\u{1b}[1mCurrent session\u{1b}[0m: 59% used · resets 12am
Current week (all models): 85% left · resets Jan 2, 7am (UTC)
Current week (Sonnet only): 33% used
Account: fixture@example.invalid
"""

if CommandLine.arguments.count > 1 {
    let args = CommandLine.arguments.dropFirst()
    let prefix = ["--allowed-tools", "", "--setting-sources", "user", "--settings",
                  #"{"disableAllHooks":true,"disableDeepLinkRegistration":"disable"}"#, "--strict-mcp-config"]
    guard args.starts(with: prefix), getenv("CLAUDE_CODE_SKIP_PROMPT_HISTORY") != nil,
          getenv("USER") != nil, getenv("ANTHROPIC_API_KEY") == nil,
          FileManager.default.currentDirectoryPath.contains("/kelvin-claude."),
          (try FileManager.default.attributesOfItem(atPath: ".")[.posixPermissions] as? Int) == 0o700,
          readLine() == nil else { exit(2) }
    switch Array(args.dropFirst(prefix.count)) {
    case ["--version"]: print("2.1.358 (Claude Code)")
    case ["--tools", "", "--no-session-persistence", "-p", "--", "/usage"]:
        switch URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent {
        case "timeout": sleep(10)
        case "overflow": print(String(repeating: "a", count: 70000))
        case "failure": print(fixture); exit(1)
        default: print(fixture)
        }
    default: exit(3)
    }
    exit(0)
}

let now = ISO8601DateFormatter().date(from: "2026-12-26T23:53:00Z")!
func parse(_ text: String) -> [[String: Any]] {
    let row = ClaudeUsageProbe.parse(text, accountKey: key, now: now, zone: TimeZone(secondsFromGMT: 0)!)
    return row?["windows"] as? [[String: Any]] ?? []
}
precondition(!ClaudeUsageProbe.supportsPrint("2.1.177"))
precondition(!ClaudeUsageProbe.supportsPrint("2.1.358-beta"))
precondition(ClaudeUsageProbe.supportsPrint("2.1.178 (Claude Code)"))
let windows = parse(fixture)
precondition(windows.count == 2)
precondition(parse("Current week: 80% left · resets:Jan 2")[0]["resetsAt"] as? String == "2027-01-02T00:00:00.000Z")
precondition(parse("Current session: 80% left · resets 11:59 pm")[0]["resetsAt"] as? String == "2026-12-26T23:59:00.000Z")
precondition(parse("Current week: 80% left · resets Mar 34, 1pm")[0]["resetsAt"] == nil)
precondition(windows[0]["remainingPercent"] as? Double == 41)
precondition(windows[0]["resetsAt"] as? String == "2026-12-27T00:00:00.000Z")
precondition(windows[1]["remainingPercent"] as? Double == 85)
precondition(windows[1]["resetsAt"] as? String == "2027-01-02T07:00:00.000Z")
precondition(parse("Current session\r\n1.5% consumed\nResets 7am")[0]["remainingPercent"] as? Double == 98.5)
precondition(parse("Current week\n70% available")[0]["usedPercent"] as? Double == 30)
precondition(parse("Current session: 100% used")[0]["remainingPercent"] as? Double == 0)
precondition(parse("Current session: 0% used")[0]["remainingPercent"] as? Double == 100)
for input in ["50% used", "Current week (Opus only)\n50% left", "Current session: 40%",
              "Current week\nExtra usage\n50% used", "Current session: 500% left"] {
    precondition(parse(input).isEmpty)
}
let binary = URL(fileURLWithPath: CommandLine.arguments[0])
precondition(ClaudeUsageProbe.read(executable: binary, accountKey: "anonymous") == nil)
let row = ClaudeUsageProbe.read(executable: binary, accountKey: key)!
precondition(row["accountKey"] as? String == key && row["source"] as? String == "cli")
let wire = try JSONSerialization.data(withJSONObject: row)
precondition(!String(decoding: wire, as: UTF8.self).contains("@"))
let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }
for mode in ["overflow", "failure", "timeout"] {
    let child = dir.appendingPathComponent(mode)
    try FileManager.default.copyItem(at: binary, to: child)
    let start = Date()
    precondition(ClaudeUsageProbe.read(executable: child, accountKey: key, timeout: 1) == nil)
    precondition(Date().timeIntervalSince(start) < 4)
}
print("Claude CLI version, runner isolation, fixture quotas, year rollover, errors, size and deadline passed")
