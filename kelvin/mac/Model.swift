import Foundation

struct Snapshot: Codable, Equatable {
    var updated: Int64 = 0 // Unix seconds
    var status: String = "Connecting"
    var periods: [Period] = [] // today, month, all time
    var week: Period? = nil // rolling last 7 days across all devices
    var accounts: [Account] = []
    var history: TrendHistory? = nil
    var providers: [ProviderDetail]? = nil
}
struct ProviderPeriod: Codable, Equatable {
    var tokens: Int64
    var cost: Double
    var inputTokens: Int64
    var outputTokens: Int64
    var cacheReadTokens: Int64
    var cacheWriteTokens: Int64
    var devices: [UsageRow]
    var models: [UsageRow]
}
struct ProviderDetail: Codable, Identifiable, Equatable {
    var key: String
    var name: String
    var periods: [ProviderPeriod] // today, month, all time
    var weekPeriod: ProviderPeriod? = nil // rolling last 7 days
    var last30DaysTokens: Int64
    var last30DaysCost: Double
    var daily: [DailyUsagePoint] // up to last 30 days
    var id: String { key }
}
struct Period: Codable, Equatable {
    var tokens: Int64
    var cost: Double
    var tools: [UsageRow]
    var devices: [UsageRow]
    var models: [UsageRow]? = nil
}
struct UsageRow: Codable, Identifiable, Equatable {
    var name: String
    var tokens: Int64
    var cost: Double
    var id: String { name }
}
struct DailyUsagePoint: Codable, Identifiable, Equatable {
    var day: String // YYYY-MM-DD or YYYY-MM
    var tokens: Int64
    var cost: Double
    var id: String { day }
}
struct TrendHistory: Codable, Equatable {
    var activeDays: Int
    var daily: [DailyUsagePoint] // up to last 30 days
    var monthly: [DailyUsagePoint] // up to last 12 months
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
    var dailyUsage: [DailyQuotaPoint]? = nil // last 14 days quota % used
    var id: String { name }
}
struct DailyQuotaPoint: Codable, Identifiable, Equatable {
    var day: String // YYYY-MM-DD
    var used: Double // percentage used on that calendar day
    var id: String { day }
}
struct Sample: Codable, Equatable {
    var time: Int64
    var left: Double
}
