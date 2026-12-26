import Foundation

struct Snapshot: Codable, Equatable {
    var updated: Int64 = 0 // Unix seconds
    var status: String = "Connecting"
    var periods: [Period] = [] // today, month, all time
    var accounts: [Account] = []
}
struct Period: Codable, Equatable {
    var tokens: Int64
    var cost: Double
    var tools: [UsageRow]
    var devices: [UsageRow]
}
struct UsageRow: Codable, Identifiable, Equatable {
    var name: String
    var tokens: Int64
    var cost: Double
    var id: String { name }
}
struct Account: Codable, Identifiable, Equatable {
    var id: String // opaque
    var name: String
    var plan: String
    var updated: Int64
    var windows: [Quota]
    var balance: String? = nil
}
struct Quota: Codable, Identifiable, Equatable {
    var name: String
    var left: Double // 0 ... 100
    var reset: Int64 // Unix seconds, 0 when unknown
    var samples: [Sample]
    var id: String { name }
}
struct Sample: Codable, Equatable {
    var time: Int64
    var left: Double
}
