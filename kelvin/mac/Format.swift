import Foundation

/// Keep the C ABI and unit conversions at the native view boundary.
enum KelvinFormat {
    static func text(_ kind: Int32, _ value: Int64) -> String {
        // Includes space for grouped Int64.max, the longest possible result.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 48) { bytes in
            let length = kelvin_format(kind, value, bytes.baseAddress, bytes.count)
            guard length > 0, length <= bytes.count else { return "—" }
            return String(decoding: bytes.prefix(Int(length)), as: UTF8.self)
        }
    }

    static func grouped(_ tokens: Int64) -> String { text(0, tokens) }
    static func compact(_ tokens: Int64) -> String { text(1, tokens) }
    static func usd(_ dollars: Double) -> String {
        guard let cents = Int64(exactly: (dollars * 100).rounded()) else { return "—" }
        return text(2, cents)
    }
    static func reset(_ seconds: Int64) -> String { text(3, seconds) }
    static func age(_ seconds: Int64) -> String { text(4, seconds) }
    static func remaining(_ percent: Double) -> String {
        guard let whole = Int64(exactly: percent.rounded()) else { return "—" }
        return text(5, whole)
    }
    static func status(_ tokens: Int64) -> String { text(6, tokens) }
    static func window(_ code: Int32) -> String { text(7, Int64(code)) }

    static func fraction(_ value: Double, _ maximum: Double) -> Double {
        kelvin_fraction(value, maximum)
    }
    static func pace(_ now: Int64, _ start: Int64, _ end: Int64) -> Double {
        kelvin_pace(now, start, end)
    }
    static func cycle(_ name: String) -> Int64 {
        var label = name
        return label.withUTF8 { kelvin_cycle_seconds($0.baseAddress, $0.count) }
    }
}
