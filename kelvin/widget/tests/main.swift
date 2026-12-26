import Foundation

// Uses the same Blood display functions as the menu bar and desktop panel.
let now: Int64 = 1_800_000_000
let secret = "private-value"
let tool = UsageRow(name: secret, tokens: 42, cost: 1)
let period = Period(tokens: 1_347_228_011, cost: 547.24, tools: [tool], devices: [tool])
let first = Quota(name: "Session", left: 41.0, reset: now + 60, samples: [Sample(time: now, left: 41)])
let second = Quota(name: "Weekly", left: 85, reset: now + 100, samples: [])
let invalid = Quota(name: "Fable", left: 200, reset: 0, samples: [])
let expired = Quota(name: "Monthly", left: 10, reset: now, samples: [])
let unknown = Quota(name: secret, left: 25, reset: 0, samples: [])
let claude = Account(id: secret, name: "Claude", plan: secret, updated: now,
                     windows: [first, second, invalid, expired, unknown])
let codex = Account(id: "test-b", name: "Codex", plan: secret, updated: now, windows: [second])
let hidden = Account(id: "test-c", name: secret, plan: secret, updated: now, windows: [first])
let data = Snapshot(updated: now, status: secret, periods: [period, period], accounts: [claude, codex, hidden])
let reading = WidgetReading(data)!
precondition(WidgetReading(Snapshot()) == nil)
precondition(reading.tokens == "1.35B" && reading.cost == "$547.24" && reading.month == "1.35B")
precondition(reading.limits.map(\.label) == ["Claude · Session", "Codex · Weekly", "Claude · Weekly"])
precondition(reading.limits.first?.remaining == "41% left")
let encoded = try JSONEncoder().encode(reading)
let json = String(decoding: encoded, as: UTF8.self)
precondition(!json.contains(secret) && !json.contains("samples"))
let roundTrip = try JSONDecoder().decode(WidgetReading.self, from: encoded)
precondition(roundTrip.active(at: Date(timeIntervalSince1970: Double(now + 60))).count == 2)
precondition(roundTrip.active(at: Date(timeIntervalSince1970: Double(now + 100))).isEmpty)
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(secondsFromGMT: 0)!
let midnight = utc.date(from: DateComponents(year: 2027, month: 1, day: 1))!
let old = WidgetReading(Snapshot(updated: Int64(midnight.timeIntervalSince1970) - 10, periods: [period, period]))!
precondition(old.isFresh(at: midnight.addingTimeInterval(-1), calendar: utc))
precondition(!old.isFresh(at: midnight, calendar: utc))
precondition(old.currentMonth(at: midnight, calendar: utc) == nil)
precondition(!reading.isFresh(at: reading.updated.addingTimeInterval(1800), calendar: utc))
print("Widget projection, privacy, Blood formatting, rollover and expiry passed.")
