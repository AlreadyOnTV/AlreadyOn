import Foundation

// Each retry obtains a fresh lease. Never retry a rejected media URL,
// a challenged account or a conversion the server cannot sustain.
enum PlaybackRecovery {
    // Covers a just-released conversion finishing teardown during channel
    // changes. A longer refusal means the server is full, so playback stops.
    static let capacityRetryWindow: Duration = .seconds(10)
    // While the server lowers another viewer to make room, wait longer.
    static let makingRoomRetryWindow: Duration = .seconds(40)

    static func isMakingRoom(_ error: Error) -> Bool {
        isCapacityRefusal(error) && (error as? ServerError)?.makingRoom == true
    }

    /// The rung a shared stream should move to, or nil to stay. A stream above
    /// the server's ceiling steps down to it; one that shared the server returns
    /// toward `restore` once the ceiling rises or lifts, trying each ceiling value
    /// once (`raisedFor`) so an unreachable one is not requested on every renewal.
    static func sharedTarget(ceiling: Int, output: Int, restore: Int, raisedFor: Int? = nil) -> Int? {
        guard output > 0 else { return nil }
        if ceiling > 0, output > ceiling { return ceiling }
        guard restore > output, ceiling == 0 || ceiling > output, ceiling != raisedFor else { return nil }
        return ceiling == 0 ? restore : min(restore, ceiling)
    }

    static func isCapacityRefusal(_ error: Error) -> Bool {
        (error as? ServerError).map { $0.status == 503 && $0.code == "stream_capacity" } ?? false
    }

    /// `capacityElapsed` is the time since the first consecutive capacity refusal.
    static func delay(for error: Error, failures: Int, capacityElapsed: Duration = .zero,
                      capacityWindow: Duration = PlaybackRecovery.capacityRetryWindow) -> Duration? {
        if isCapacityRefusal(error), let response = error as? ServerError {
            guard capacityElapsed < capacityWindow else { return nil }
            return .seconds(max(response.makingRoom ? 2 : 1, min(response.retryAfter ?? 1, 5)))
        }
        guard failures < 5 else { return nil }
        if let response = error as? ServerError {
            guard !response.isSessionExpired, [401, 409, 410, 503].contains(response.status) else { return nil }
            let seconds = response.retryAfter ?? 5
            // Leave long cooldowns to manual retry instead of waking early.
            guard (0...60).contains(seconds) else { return nil }
            return .seconds(max(1, seconds))
        }
        if case PlaybackProblem.invalidMedia = error { return nil }
        if error is PlaybackProblem || error is URLError { return .seconds(5) }
        return nil
    }
}

// An AVPlayerItem can remain ready while its media clock is stalled.
// Use monotonic elapsed time, independent of wall-clock changes and HLS dates.
struct PlaybackProgress {
    private var position: Double?
    private var lastAdvance: ContinuousClock.Instant
    private(set) var advancing = false

    init(now: ContinuousClock.Instant) {
        lastAdvance = now
    }

    @discardableResult
    mutating func observe(_ seconds: Double, now: ContinuousClock.Instant) throws -> Bool {
        var advanced = false
        if seconds.isFinite {
            if let previous = position, seconds > previous {
                lastAdvance = now
                advancing = true
                advanced = true
            }
            // Small backward corrections must not repeatedly count the same frame.
            position = max(position ?? seconds, seconds)
        }
        guard now < lastAdvance + .seconds(15) else { throw PlaybackProblem.timeout }
        return advanced
    }
}
