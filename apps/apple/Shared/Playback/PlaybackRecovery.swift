import Foundation

// Each retry obtains a fresh lease. Never retry a rejected media URL,
// a challenged account or a conversion the server cannot sustain.
enum PlaybackRecovery {
    static func delay(for error: Error, failures: Int) -> Duration? {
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
