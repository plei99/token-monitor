// No traffic or real credentials. Exercise both transport boundaries with fixtures.
import Foundation

typealias Record = [String: Any]
let base: Record = ["limitProviders":"kimi,antigravity,deepseek,zai,openrouter"]
let records: Record = ["providers":[
    "kimi":[
        "apiKey":"test-value",
        "accountSlots":[
            ["id":"default", "values":["kimiApiKey":"test-value"]],
            ["id":"paused", "enabled":false, "values":["kimiApiKey":"skip"]],
            ["id":"invalid", "values":["kimiApiKey":"bad\r\nvalue"]]
        ]
    ],
    "deepseek":["apiKey":"deepseek-test"],
    "zai":["accountSlots":[["id":"a", "values":["zaiApiKey":"zai-test","zaiApiRegion":"bigmodel-cn"]]]],
    "openrouter":["profiles":["one":["apiKey":"router-test"], "two":["apiKey":"paused","enabled":false]]]
]]
var traffic = [AdditionalQuotas.Endpoint]()
func fakeFetch(_ endpoint: AdditionalQuotas.Endpoint, _ key: String) -> Record? {
    traffic.append(endpoint)
    switch endpoint {
    case .kimi:
        precondition(key == "test-value")
        return ["usages":["limit_5h":["used_ratio":0.25, "reset_time":1_800_000_000_000],
                          "limit_month_code":["used_ratio":0.05], "limit_month_total":["usedRatio":"0.14"]]]
    case .deepseek:
        precondition(key == "deepseek-test")
        return ["balance_infos":[["currency":"USD","total_balance":"0","topped_up_balance":"0"],
                                 ["currency":"CNY","total_balance":"43.85","topped_up_balance":"42"]]]
    case .bigmodel:
        precondition(key == "zai-test")
        return ["data":["limits":[
            ["type":"CREDIT_LIMIT","unit":6,"number":1,"percentage":20],
            ["type":"TOKENS_LIMIT","unit":3,"number":5,"usage":100,"remaining":54,"currentValue":70],
            ["type":"TIME_LIMIT","percentage":10]
        ]]]
    case .bigmodelBalance:
        precondition(key == "zai-test")
        return ["data":["availableBalance":23.5]]
    case .openRouterKey:
        precondition(key == "router-test")
        return ["data":["limit":20, "limit_reset":"weekly", "limit_remaining":9, "usage_weekly":1]]
    case .openRouterCredits:
        precondition(key == "router-test")
        return ["data":["total_credits":45, "total_usage":2.5]]
    default: fatalError("Unexpected destination")
    }
}

func fakeCLI(_ args: [String]) -> String? {
    switch args {
    case ["--version"]: return "1.5.22"
    case ["help","login"]: return "Login to Antigravity\n  --status    Show status"
    case ["login","--status"]: return "Signed in as sample@example.test (Google OAuth)."
    case ["usage","--json"]:
        return """
            {"status":"SUCCESS","num_turns":0,"command":{"data":{"groups":[
                {"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.76},
                      {"window":"5h","remaining_fraction":0.14,"disabled":true}]},
                {"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":1.0},
                      {"window":"5h","remaining_fraction":1.0}]}
            ]}}}
            """
    default: fatalError("unexpected CLI arguments")
    }
}

func windows(_ provider: String, _ rows: [Record]) -> [Record] {
    rows.first(where: { $0["provider"] as? String == provider })!["windows"] as! [Record]
}

let rows = AdditionalQuotas.collect(base, records, ["KIMI_CODE_API_KEY":"test-value"], fetch:fakeFetch, cli:fakeCLI)
precondition(rows.count == 5 && traffic.count == 6)
let kim = rows.first { $0["provider"] as? String == "kimi" }!
precondition(kim["accountKey"] as? String == "sha256:b29b95340620fda3fbc743fcddbd83c14188483cf98899696df1c22faeef9826")
let kw = windows("kimi", rows)
precondition(kw.count == 2 && kw[0]["remainingPercent"] as? Double == 75 && kw[1]["remainingPercent"] as? Double == 86)
precondition(kw[0]["resetsAt"] as? String == "2027-01-15T08:00:00Z")
let ds = windows("deepseek", rows)[0]
precondition(ds["metric"] as? String == "credits" && ds["currency"] as? String == "CNY")
precondition(ds["remaining"] as? Double == 43.85 && ds["usedPercent"] == nil)
let zai = windows("zai", rows)
precondition(zai.compactMap { $0["remainingPercent"] as? Double } == [30,80,90])
precondition(zai.last?["currency"] as? String == "CNY")
let or = windows("openrouter", rows)
precondition(or[0]["remaining"] as? Double == 9 && or[1]["remaining"] as? Double == 42.5)
let ag = windows("antigravity", rows)
precondition(ag.count == 1 && ag[0]["remainingPercent"] as? Double == 76)
let wire = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
for value in ["sample@", "test-value", "router-test", "deepseek-test", "zai-test"] { precondition(!wire.contains(value)) }
let none: AdditionalQuotas.CLI = { _ in fatalError("CLI must be disabled") }
let noHTTP: AdditionalQuotas.Fetch = { _,_ in fatalError("HTTP must be disabled") }
let disabled = AdditionalQuotas.collect(["limitsEnabled":false,"limitProviders":"kimi"], records, [:], fetch:noHTTP, cli:none)
precondition(disabled.isEmpty)
let old = AdditionalQuotas.collect(["limitProviders":"antigravity"], [:], [:], fetch:noHTTP) { args in
    precondition(args == ["--version"])
    return "1.5.21"
}
precondition(old.isEmpty)
let legacy = AdditionalQuotas.collect(["limitProviders":"kimi"], [:], ["KIMI_CODE_API_KEY":"dummy"], fetch:{ _,_ in
    ["usage":["used":50,"limit":200], "limits":[["detail":["remaining":20, "limit":100],
          "window":["duration":300, "timeUnit":"TIME_UNIT_MINUTE"]]]]
}, cli:none)
precondition(windows("kimi",legacy).compactMap { $0["remainingPercent"] as? Double } == [75,20])
let unknown = AdditionalQuotas.collect(["limitProviders":["zai"]], [:],
    ["ZAI_API_HOST":"https://example.invalid","ZAI_API_KEY":"test-value"], fetch:noHTTP, cli:none)
precondition(unknown.isEmpty)
let malformed = AdditionalQuotas.collect(["limitProviders":"kimi,deepseek,zai,openrouter"], records, [:], fetch:{ _,_ in
    ["data":["limit":true, "limit_remaining":4, "availableBalance":false, "usage":["limit":2,"used":"NaN"]]]
}, cli:none)
precondition(malformed.isEmpty)
print("5 native additional provider fixtures passed. No outbound traffic.")
