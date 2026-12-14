import Foundation

/// The display follows absolute schedule instants. Local time and the
/// profile's 12/24-hour preference affect only the labels.
public enum GuideClock {
    public static func nextUpdate(after now: Date, channels: [GuideChannel]) -> Date {
        let minute = floor(now.timeIntervalSince1970 / 60)
        var next = Date(timeIntervalSince1970: (minute + 1) * 60)
        for channel in channels {
            // Programs are ordered by start. An off-air row can become
            // selectable before the current program on another channel ends.
            for airing in channel.airings {
                if airing.startsAt >= next { break }
                if airing.startsAt > now {
                    next = airing.startsAt
                    break
                }
                if airing.endsAt > now { next = min(next, airing.endsAt) }
            }
        }
        return next
    }
}
