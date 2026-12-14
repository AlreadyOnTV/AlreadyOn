import Foundation
import AVFoundation

// Constrain the first release to SDR MP4 and the common HLS fallback. Never
// promise HDR just because a decoder exists on a phone or an attached TV.
struct ViewerCapabilities: Encodable {
    #if os(tvOS)
    let clientKind = "tv"
    let autoMaxHeight = 720
    #else
    let clientKind = "phone"
    let autoMaxHeight = 480
    #endif
    let hls = true
    let containers = ["mp4"]
    struct Video: Encodable {
        let codec = "h264", pixelFormat = "yuv420p"
        let profile: String
        let level = 41, width = 1920, height = 1080, fps = 30, bitrate = 20_000_000
    }
    struct Audio: Encodable {
        let codec = "aac", profile = "LC", channels = 2, sampleRate = 48000, bitrate = 320000, hls = true
    }
    let audio = [Audio()]
    let video = [("Baseline", "42E029"), ("Constrained Baseline", "42E029"),
                 ("Main", "4D4029"), ("High", "640029")].compactMap { name, code in
        AVURLAsset.isPlayableExtendedMIMEType("video/mp4; codecs=\"avc1.\(code), mp4a.40.2\"")
            ? Video(profile: name) : nil
    }
}

struct TuneRequest: Encodable {
    let token: String
    let profileId: Int64
    let audioLanguage: String
    let maxHeight: Int
    let audioTrackIndex: Int?
    let audioMediaFileId: Int64?
    let forceEncode: Bool
    let capabilities = ViewerCapabilities()
}

public struct PlaybackAudio: Decodable, Identifiable {
    let index: Int
    let title: String?
    let language: String?
    let codec: String
    public var id: Int { index }
    public var label: String {
        [language, title, codec.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

enum PlaybackProblem: LocalizedError {
    case invalidMedia, timeout, player
    var errorDescription: String? {
        switch self {
        case .invalidMedia: return "The server returned an invalid stream address or timeline."
        case .timeout: return "The stream did not become ready in time."
        case .player: return "Could not play this stream. Check the server connection and try again."
        }
    }
}

struct TunedStream: Decodable {
    struct Plan: Decodable { let mode: String; let audioTrackIndex: Int? }
    let ready: Bool
    let plan: Plan
    let url, serverTime, entryStartsAt, entryEndsAt: String
    let hlsOrigin: String?
    let sourceOffsetSeconds, streamOffsetSeconds, presentationDelaySeconds: Double
    let mediaFileId: Int64
    let audioTracks: [PlaybackAudio]?
    let subtitles: [PlaybackSubtitle]?

    var activeAudioLanguage: String? {
        guard let index = plan.audioTrackIndex, index >= 0 else { return nil }
        return audioTracks?.first { $0.index == index }?.language
    }

    // Only pass a server-issued scoped URL to AVFoundation, never the API cookie.
    func mediaURL(origin: URL, channel: Int64, token: String) throws -> URL {
        let resource = plan.mode == "direct" ? "source" : "index.m3u8"
        guard let parts = URLComponents(string: url), let result = parts.url,
              parts.scheme == "https", parts.host.map(ServerAddress.normalizedHost) == origin.host.map(ServerAddress.normalizedHost),
              (parts.port ?? 443) == (origin.port ?? 443), parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.percentEncodedPath == "/media/\(channel)/\(resource)",
              !token.isEmpty, parts.queryItems == [URLQueryItem(name: "token", value: token)]
        else { throw PlaybackProblem.invalidMedia }
        return result
    }

    static func date(_ value: String) throws -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions.insert(.withFractionalSeconds)
        if let date = parser.date(from: value) { return date }
        parser.formatOptions.remove(.withFractionalSeconds)
        guard let date = parser.date(from: value) else { throw PlaybackProblem.invalidMedia }
        return date
    }

    func timeline() throws -> (offset: Double, remaining: Double, date: Date?) {
        let live = try Self.date(serverTime).addingTimeInterval(-presentationDelaySeconds)
        let source = try live.timeIntervalSince(Self.date(entryStartsAt)) + sourceOffsetSeconds
        let remaining = try Self.date(entryEndsAt).timeIntervalSince(live)
        let direct = plan.mode == "direct"
        let offset = max(0, source - (direct ? 0 : streamOffsetSeconds))
        // The muxer clock is independent of schedule UTC. A sliding window must
        // seek by its programme date, not by seconds from the current window.
        let origin = direct ? nil : try hlsOrigin.map(Self.date)
        return (offset, remaining, origin?.addingTimeInterval(offset))
    }
}
