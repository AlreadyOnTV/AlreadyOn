import Foundation

/// Time coordinates are elapsed seconds, so gaps and repeated local hours keep
/// their real widths. Local time is used only to align and label the ruler.
public struct GuideTimeline {
    public struct Segment {
        public let airing: GuideAiring
        public let offset: TimeInterval
        public let duration: TimeInterval
    }

    public let start: Date
    public let duration: TimeInterval

    public init(start: Date, duration: TimeInterval = 12 * 60 * 60) {
        self.start = start
        self.duration = duration
    }

    public static func alignedStart(at date: Date, in timeZone: TimeZone) -> Date {
        alignedStart(at: date, in: timeZone, minutes: 15)
    }

    private static func alignedStart(at date: Date, in timeZone: TimeZone, minutes: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.minute, .second, .nanosecond], from: date)
        let elapsed = (parts.minute ?? 0) % minutes * 60 + (parts.second ?? 0)
        return date.addingTimeInterval(-Double(elapsed) - Double(parts.nanosecond ?? 0) / 1_000_000_000)
    }

    public func offset(of date: Date) -> TimeInterval {
        min(duration, max(0, date.timeIntervalSince(start)))
    }

    public func ticks(in timeZone: TimeZone) -> [Date] {
        let interval: TimeInterval = 30 * 60
        var tick = Self.alignedStart(at: start, in: timeZone, minutes: 30)
        if tick < start { tick = tick.addingTimeInterval(interval) }
        var dates: [Date] = []
        while tick < start.addingTimeInterval(duration) {
            dates.append(tick)
            tick = tick.addingTimeInterval(interval)
        }
        return dates
    }

    public func segments(for channel: GuideChannel) -> [Segment] {
        // History and the current schedule are disjoint in current responses.
        // Trim older overlapping history defensively so it cannot cover live cells.
        let history = (channel.previousAirings ?? []).filter {
            $0.endsAt <= (channel.airings.first?.startsAt ?? .distantFuture)
        }
        return (history + channel.airings).compactMap { airing in
            let lower = offset(of: airing.startsAt)
            let upper = offset(of: airing.endsAt)
            guard lower < upper else { return nil }
            return Segment(airing: airing, offset: lower, duration: upper - lower)
        }
    }
}
