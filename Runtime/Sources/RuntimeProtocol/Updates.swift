import Foundation

public struct RuntimeSchedule: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case manual, scheduled, automatic }
    public var mode: Mode = .manual
    public var timeZone = TimeZone.current.identifier
    public var weekdays: Set<Int> = [1]
    public var startHour = 3
    public var endHour = 5
    public init() {}

    public var valid: Bool {
        TimeZone(identifier: timeZone) != nil && !weekdays.isEmpty && weekdays.isSubset(of: 1...7)
            && (0...23).contains(startHour) && (1...24).contains(endHour) && startHour < endHour
    }

    public func eligible(at date: Date) -> Bool {
        guard valid, mode != .manual, let zone = TimeZone(identifier: timeZone) else { return false }
        if mode == .automatic { return true }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return weekdays.contains(calendar.component(.weekday, from: date))
            && (startHour..<endHour).contains(calendar.component(.hour, from: date))
    }
}
