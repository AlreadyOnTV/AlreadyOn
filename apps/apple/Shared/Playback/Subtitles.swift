import Foundation

public struct PlaybackSubtitle: Decodable, Identifiable {
    let index: Int
    let language, title: String?
    let forced: Bool?
    public var id: Int { index }
    public var label: String {
        let text = [language, title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? "Track \(index)" : text
    }
}

struct SubtitleCues: Decodable {
    struct Cue: Decodable { let s, e: Double; let t: String }
    let cues: [Cue]

    // AlreadyOn supplies source timestamps, including for negative sidecar IDs.
    func text(at seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].s <= seconds { low = mid + 1 } else { high = mid }
        }
        guard low > 0, seconds < cues[low - 1].e else { return "" }
        return cues[low - 1].t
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
        while true {
            try Task.checkCancellation()
            let (data, response) = try await client.mediaData(url)
            if response.statusCode == 200 { return try JSONDecoder().decode(SubtitleCues.self, from: data) }
            guard response.statusCode == 202 else { throw PlaybackProblem.invalidMedia }
            let wait = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 2
            try await Task.sleep(for: .seconds(max(1, wait)))
        }
    }
}

extension TunedStream {
    func preferredSubtitle(for profile: Profile) -> Int? {
        let mode = profile.subtitleMode ?? (profile.subtitlesEnabled == true ? "always" : "off")
        if mode == "other_audio" {
            guard let audio = audioTracks?.first(where: { $0.index == plan.audioTrackIndex })?.language,
                  !audio.isEmpty, audio != "und", audio != profile.audioLanguage else { return nil }
        } else if mode != "always" { return nil }
        let language = profile.subtitleLanguage ?? "en"
        let matches = subtitles?.filter { $0.language == language } ?? []
        return (matches.first { $0.forced != true } ?? matches.first)?.index
    }
}
