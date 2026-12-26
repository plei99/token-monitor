import Foundation

struct Snapshot: Codable {
    var updated: Int64 = 0 // Unix seconds
    var status: String = "Connecting"
    var periods: [Period] = [] // today, month, all time
    var accounts: [Account] = []
}
struct Period: Codable {
    var tokens: Int64
    var cost: Double
    var tools: [UsageRow]
    var devices: [UsageRow]
}
struct UsageRow: Codable, Identifiable {
    var name: String
    var tokens: Int64
    var cost: Double
    var id: String { name }
}
struct Account: Codable, Identifiable {
    var id: String // opaque
    var name: String
    var plan: String
    var updated: Int64
    var windows: [Quota]
    var balance: String? = nil
}
struct Quota: Codable, Identifiable {
    var name: String
    var left: Double // 0 ... 100
    var reset: Int64 // Unix seconds, 0 when unknown
    var samples: [Sample]
    var id: String { name }
}
struct Sample: Codable {
    var time: Int64
    var left: Double
}
