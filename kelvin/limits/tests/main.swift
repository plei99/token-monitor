import Foundation

let email = "a@example.test"
let status: [String: Any] = ["loggedIn": true, "authMethod": "claude.ai", "email": "A@example.test", "orgId": "org-a"]
let local: [String: Any] = ["emailAddress": email, "organizationUuid": "org-a", "accountUuid": "alpha"]
let profile = ["account": ["uuid": "alpha"], "organization": ["uuid": "org-a"]]
let usage: [String: Any] = [
    "five_hour": ["utilization": 59, "resets_at": "2026-12-26T14:00:00.000Z"],
    "seven_day": ["utilization": 15],
    "limits": [["kind": "weekly_scoped", "scope": ["model": ["display_name": "Fable"]], "utilization": 0]],
    "cedar_ember": ["grants": [["resets_left": 2, "ends_at": "2099-01-01T00:00:00Z"],
                                ["resets_left": 1, "ends_at": "1999-01-01T00:00:00Z"]]]
]
let claudeKey = "sha256:a67f77502279f6f64c5c36b963c9fe75cbf39237f586a90601b4164b2da27924"
precondition(LiveQuota.confirmedClaudeKey(local, status) == claudeKey)
for (key, value) in [("loggedIn", false as Any), ("authMethod", "oauth"), ("email", "other@example.test"),
                     ("orgId", "org-b"), ("configDirectory", "/tmp/other")] {
    var changed = status
    changed[key] = value
    precondition(LiveQuota.confirmedClaudeKey(local, changed) == nil)
}
precondition(LiveQuota.claudeRecord(usage, [:], "") == nil)
precondition(LiveQuota.claudeRecord(["five_hour": ["utilization": true]], profile, "") == nil)
precondition(LiveQuota.credential(["accessToken": "example", "expiresAt": 1000]) == nil)
let claude = LiveQuota.claudeRecord(usage, profile, "max")!
precondition(claude["accountKey"] as? String == claudeKey)
precondition((claude["resetCredits"] as? [String: Any])?["availableCount"] as? Int == 2)
let windows = claude["windows"] as! [[String: Any]]
precondition(windows.count == 3 && windows[2]["label"] as? String == "Fable")
precondition(windows[0]["remainingPercent"] as? Double == 41)
precondition(windows[0]["resetsAt"] as? String == "2026-12-26T14:00:00Z")
let codexUsage: [String: Any] = [
    "plan_type": "prolite",
    "rate_limit": ["primary_window": ["used_percent": 0.9, "reset_at": 1800000000, "limit_window_seconds": 604800]]
]
let codex = LiveQuota.codexRecord(codexUsage, email: email, workspace: "workspace-1")!
precondition(codex["accountKey"] as? String == "sha256:bdd192760df4a3dd79c61e79ea393b1559a7627bcbc044831982e686d841b3b4")
precondition(codex["planLabel"] as? String == "Pro 100")
precondition((codex["windows"] as? [[String: Any]])?.first?["kind"] as? String == "weekly")
precondition(LiveQuota.codexRecord([:], email: email, workspace: "workspace-1") == nil)
let encoded = String(decoding: try JSONSerialization.data(withJSONObject: [claude, codex]), as: UTF8.self)
precondition(!encoded.contains(email) && !encoded.contains("workspace-1") && !encoded.contains("org-a"))
precondition(collectLimits(settings: ["limitsEnabled": false], credentials: [:]).isEmpty)
precondition(collectLimits(settings: ["limitProviders": ""], credentials: [:]).isEmpty)
print("Quota adapter fixtures passed")
if CommandLine.arguments.contains("--live") {
    print("Local Claude profile verified:", localClaudeAccountKey() != nil)
    for row in collectLimits(settings: ["limitProviders": "claude,codex"], credentials: [:]) {
        print("Read", row["provider"]!, (row["windows"] as! [[String: Any]]).count, "quota windows")
    }
    print("Live probe finished")
}
