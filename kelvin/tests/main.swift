import Foundation

let now: Int64 = 1_800_000_000
let anonymous = LiveQuota.key("claude-cli", "claude-cli")
let verified = LiveQuota.key("claude", "user-1:org-1")
let other = LiveQuota.key("claude", "user-1:org-2")
func device(_ name: String, _ key: String, cli: Bool) -> Record {
    let date = Date(timeIntervalSince1970: Double(now - (cli ? 0 : 30)))
    var windows: [Record] = [["kind":"session","remainingPercent":41], ["kind":"weekly","remainingPercent":85]]
    if !cli { windows.append(["kind":"weekly","label":"Fable","remainingPercent":100]) }
    let row: Record = ["status":"ok","provider":"claude","accountKey":key,"source":cli ? "cli" : "oauth",
                       "windows":windows,"updatedAt":ISO8601DateFormatter().string(from: date)]
    return ["deviceId":name, "limits":["providers":[row]]]
}
func display(_ records: [Record], _ key: String?) throws -> [Account] {
    try Bridge.accounts(records, local: "book", verified: key, previous: [], settings: [:], now: now)
}
let cli = device("book", anonymous, cli: true)
let api = device("mini", verified, cli: false)
let unified = try display([cli, api], verified)
precondition(unified.count == 1 && Set(unified[0].windows.map(\.name)) == ["Session","Weekly","Fable"])
let unverified = try display([cli, api], nil)
let different = try display([cli, api], other)
let remote = try display([device("other", anonymous, cli: true), api], verified)
precondition(unverified.count == 2 && different.count == 2 && remote.count == 2)
print("Verified local CLI + OAuth identity, Fable retention, separate organizations and remote CLI isolation.")
