import Foundation
import AVFoundation

// Report a conservative SDR ceiling for each AVC/AAC combination that
// AVFoundation accepts. A MIME check does not establish HDR or UHD support.
struct ViewerCapabilities: Encodable {
    #if os(tvOS)
    let clientKind = "tv"
    private(set) var autoMaxHeight: Int? = 720
    #else
    let clientKind = "phone"
    private(set) var autoMaxHeight: Int? = 480
    #endif
    let hls: Bool
    let containers: [String]
    struct Video: Encodable {
        let container = "mp4", codec = "h264", pixelFormat = "yuv420p"
        let profile: String
        let level, width, height, bitrate: Int
        let fps = 30
    }
    struct Audio: Encodable {
        let container = "mp4", codec = "aac", profile = "LC"
        let channels = 2, sampleRate = 48000, bitrate = 320000
        let hls: Bool
    }
    let audio: [Audio]
    let video: [Video]

    var isUsable: Bool { !video.isEmpty }

    var qualityHeights: [Int] {
        let ceiling = video.map(\.height).max() ?? 0
        let floor = clientKind == "phone" ? 240 : 360
        return [0] + [240, 360, 480, 720, 1080].filter { floor <= $0 && $0 <= ceiling }
    }

    init(probe: (String) -> Bool = AVURLAsset.isPlayableExtendedMIMEType) {
        // The server keeps the first profile when several give the same
        // output size and rate. Prefer High over a baseline conversion.
        let profiles = [("High", "6400"), ("Main", "4D40"),
                        ("Constrained Baseline", "42E0"), ("Baseline", "4200")]
        video = profiles.compactMap { name, prefix -> Video? in
            func supports(_ level: String) -> Bool {
                probe("video/mp4; codecs=\"avc1.\(prefix)\(level), mp4a.40.2\"")
            }
            if supports("29") {
                return Video(profile: name, level: 41, width: 1920, height: 1080, bitrate: 20_000_000)
            }
            if supports("1F") {
                return Video(profile: name, level: 31, width: 1280, height: 720, bitrate: 10_000_000)
            }
            return nil
        }
        hls = !video.isEmpty && (probe("application/vnd.apple.mpegurl") || probe("application/x-mpegurl"))
        containers = video.isEmpty ? [] : ["mp4"]
        audio = video.isEmpty ? [] : [Audio(hls: hls)]
    }

    func manualHeight(selection: Int) -> Int {
        guard [240, 360, 480, 720, 1080, 2160].contains(selection) else { return 0 }
        let available = qualityHeights.filter { $0 > 0 }
        return available.last { $0 <= selection } ?? available.first ?? 0
    }

    func autoStartupHeight(learnedHeight: Int?) -> Int? {
        guard let start = autoMaxHeight else { return nil }
        let available = qualityHeights.filter { $0 > 0 }
        let learned = learnedHeight.flatMap { [240, 360, 480, 720, 1080, 2160].contains($0) ? $0 : nil }
        return available.last { $0 <= (learned ?? start) } ?? available.first ?? start
    }

    func forTune(maxHeight: Int, learnedHeight: Int? = nil) -> Self {
        var report = self
        report.autoMaxHeight = maxHeight == 0 ? autoStartupHeight(learnedHeight: learnedHeight) : nil
        return report
    }
}

// Cache only the device report, never a token, profile or quality selection.
// Monotonic time keeps clock corrections from extending its lifetime.
struct CapabilityCache {
    private(set) var snapshot: ViewerCapabilities
    private var expires: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now, probe: (String) -> Bool = AVURLAsset.isPlayableExtendedMIMEType) {
        snapshot = ViewerCapabilities(probe: probe)
        expires = now + .seconds(86_400)
    }

    mutating func refreshIfNeeded(now: ContinuousClock.Instant = .now,
                                  probe: (String) -> Bool = AVURLAsset.isPlayableExtendedMIMEType) {
        if now >= expires || !snapshot.isUsable { self = CapabilityCache(now: now, probe: probe) }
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
    let capabilities: ViewerCapabilities
    /// The lease being replaced, so the server keeps its capacity and quality ceiling.
    let replacementToken: String?

    init(token: String, profileId: Int64, audioLanguage: String, maxHeight: Int, audioTrackIndex: Int?,
         audioMediaFileId: Int64?, forceEncode: Bool, capabilities: ViewerCapabilities,
         learnedHeight: Int? = nil, replacementToken: String? = nil) {
        self.replacementToken = replacementToken
        self.token = token
        self.profileId = profileId
        self.audioLanguage = audioLanguage
        self.maxHeight = maxHeight
        self.audioTrackIndex = audioTrackIndex
        self.audioMediaFileId = audioMediaFileId
        self.forceEncode = forceEncode
        self.capabilities = capabilities.forTune(maxHeight: maxHeight, learnedHeight: learnedHeight)
    }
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
    struct Plan: Decodable {
        enum Mode: String, Decodable { case direct, remux, transcode }
        let mode: Mode
        let audioTrackIndex: Int?

        func supported(by report: ViewerCapabilities) -> Bool {
            report.isUsable && (mode == .direct || report.hls)
        }
    }
    let ready: Bool
    let plan: Plan
    let url, serverTime, entryStartsAt, entryEndsAt: String
    let hlsOrigin: String?
    let sourceOffsetSeconds, streamOffsetSeconds, presentationDelaySeconds: Double
    let mediaFileId: Int64
    struct Details: Decodable {
        struct Video: Decodable { let width, height: Int }
        let sourceVideo: Video?
    }
    let sourceHeight: Int?
    /// The server's temporary quality limit while capacity is shared.
    let serverCeiling: Int?
    let details: Details?
    let audioTracks: [PlaybackAudio]?
    let subtitles: [PlaybackSubtitle]?

    var sourceVideoSize: CGSize? {
        if let video = details?.sourceVideo, video.width > 0, video.height > 0 {
            return CGSize(width: video.width, height: video.height)
        }
        // Height alone is a conservative lower bound for a wide source.
        guard let sourceHeight, sourceHeight > 0 else { return nil }
        return CGSize(width: sourceHeight, height: sourceHeight)
    }

    var activeAudioLanguage: String? {
        guard let index = plan.audioTrackIndex, index >= 0 else { return nil }
        return audioTracks?.first { $0.index == index }?.language
    }

    // Only pass a server-issued scoped URL to AVFoundation, never the API cookie.
    func mediaURL(origin: URL, channel: Int64, token: String) throws -> URL {
        let resource = plan.mode == .direct ? "source" : "index.m3u8"
        guard let parts = URLComponents(string: url), let result = parts.url,
              parts.scheme == "https", parts.host.map(ServerAddress.normalizedHost) == origin.host.map(ServerAddress.normalizedHost),
              (parts.port ?? 443) == (origin.port ?? 443), parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.percentEncodedPath == "/media/\(channel)/\(resource)",
              channel > 0, token.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil,
              parts.percentEncodedQuery == "token=\(token)"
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

    // A preparing HLS stream has a scheduled end but no muxer date yet.
    func remainingPresentation() throws -> TimeInterval {
        try Self.date(entryEndsAt).timeIntervalSince(Self.date(serverTime)) + presentationDelaySeconds
    }

    func timeline() throws -> (offset: Double, remaining: Double, date: Date?) {
        let live = try Self.date(serverTime).addingTimeInterval(-presentationDelaySeconds)
        let source = try live.timeIntervalSince(Self.date(entryStartsAt)) + sourceOffsetSeconds
        let remaining = try Self.date(entryEndsAt).timeIntervalSince(live)
        let direct = plan.mode == .direct
        let offset = max(0, source - (direct ? 0 : streamOffsetSeconds))
        // The muxer clock is independent of schedule UTC. A sliding window must
        // seek by its programme date, not by seconds from the current window.
        if direct { return (offset, remaining, nil) }
        guard let hlsOrigin, !hlsOrigin.hasPrefix("0001-") else { throw PlaybackProblem.invalidMedia }
        return (offset, remaining, try Self.date(hlsOrigin).addingTimeInterval(offset))
    }
}
