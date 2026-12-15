import Foundation

public struct PlaybackSubtitle: Decodable, Identifiable {
    let index: Int
    let language, title, codec: String?
    let forced, sdh: Bool?
    public var id: Int { index }
    public var label: String {
        var parts = [language, title].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parts.isEmpty { parts.append("Track \(index)") }
        // The server already names SDH sidecars "External SRT (SDH)".
        let description = parts.joined(separator: " ").lowercased()
        if forced == true && !description.contains("forced") { parts.append("Forced") }
        if sdh == true && !description.contains("sdh") { parts.append("SDH") }
        if index >= 0, let codec, !codec.isEmpty { parts.append(codec.uppercased()) }
        return parts.joined(separator: " · ")
    }
}

struct SubtitleCues: Decodable {
    struct Cue: Decodable { let s, e: Double; let t: String }
    let cues: [Cue]
    private let latestEnd: [Double]

    private enum CodingKeys: String, CodingKey { case cues }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A sidecar can list cues out of order. Keep simultaneous dialogue
        // in file order and skip empty intervals.
        cues = try container.decode([Cue].self, forKey: .cues)
            .filter { $0.s < $0.e && !$0.t.isEmpty }
            .sorted { $0.s < $1.s }
        var end = -Double.infinity
        latestEnd = cues.map { cue in
            end = max(end, cue.e)
            return end
        }
    }

    // AlreadyOn supplies source timestamps, including for negative sidecar IDs.
    func text(at seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].s <= seconds { low = mid + 1 } else { high = mid }
        }
        // Look back only while an earlier cue might still be active. A
        // brief overlapping line must not erase longer dialogue underneath.
        var lines: [String] = []
        while low > 0 && latestEnd[low - 1] > seconds {
            low -= 1
            if seconds < cues[low].e { lines.append(cues[low].t) }
        }
        return lines.reversed().joined(separator: "\n")
    }
}

struct CaptionSource {
    let client: ServerClient
    let channel: Int64
    let token: String

    func load(_ index: Int) async throws -> SubtitleCues {
        var parts = URLComponents(url: client.origin, resolvingAgainstBaseURL: false)
        parts?.path = "/media/\(channel)/subtitles/\(index)"
        parts?.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = parts?.url else { throw PlaybackProblem.invalidMedia }
        // Large remuxes may use the server's entire 15-minute extraction
        // window. Stop polling if the server never finishes this track.
        let extractionLimit = 15 * 60
        let deadline = ContinuousClock.now + .seconds(extractionLimit)
        while true {
            try Task.checkCancellation()
            let (data, response) = try await client.mediaData(url)
            try Task.checkCancellation()
            if response.statusCode == 200 { return try JSONDecoder().decode(SubtitleCues.self, from: data) }
            guard response.statusCode == 202 else { throw PlaybackProblem.invalidMedia }
            let wait = Int(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 2
            guard wait <= extractionLimit else { throw PlaybackProblem.timeout }
            let retry = ContinuousClock.now + .seconds(max(1, wait))
            guard retry <= deadline else { throw PlaybackProblem.timeout }
            try await Task.sleep(until: retry, clock: .continuous)
        }
    }
}

// Match Android's ISO 639 comparison, including bibliographic tags from media files.
private func captionLanguage(_ code: String?) -> String? {
    let tag = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        .prefix { $0 != "-" && $0 != "_" }
    guard let tag, !tag.isEmpty, tag != "und" else { return nil }
    let aliases = ["fre": "fra", "ger": "deu", "chi": "zho",
                   "dut": "nld", "cze": "ces", "gre": "ell"]
    let canonical = aliases[String(tag)] ?? String(tag)
    return Locale.LanguageCode(canonical).identifier(.alpha3) ?? canonical
}

extension TunedStream {
    func preferredSubtitle(for profile: Profile) -> Int? {
        let configuredMode = profile.subtitleMode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let legacyMode = profile.subtitlesEnabled == true ? "always" : "off"
        let mode = configuredMode.isEmpty || configuredMode == "null" ? legacyMode : configuredMode
        switch mode {
        case "always":
            break
        case "other_audio":
            guard let audio = captionLanguage(activeAudioLanguage),
                  audio != captionLanguage(profile.preferredAudioLanguage) else { return nil }
        default:
            return nil
        }

        guard let language = captionLanguage(profile.subtitleLanguage ?? "en") else { return nil }
        let matches = subtitles?.filter { captionLanguage($0.language) == language } ?? []
        return (matches.first { $0.forced != true && $0.sdh != true }
            ?? matches.first { $0.forced != true }
            ?? matches.first)?.index
    }
}
