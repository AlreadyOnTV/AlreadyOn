// Keep phone and TV channel wrapping consistent when guide rows go off air.
import Foundation

public extension Array where Element == GuideChannel {
    /// Step through playable rows in display order at one instant. A stale or
    /// missing selection starts at the first live row in either direction.
    func playableChannel(from selectedID: Int64?, step: Int, at date: Date) -> GuideChannel? {
        let live = filter { $0.currentAiring(at: date) != nil }
        guard let selectedID, let index = live.firstIndex(where: { $0.id == selectedID }) else {
            return live.first
        }
        let destination = (index + step % live.count + live.count) % live.count
        return live[destination]
    }
}
