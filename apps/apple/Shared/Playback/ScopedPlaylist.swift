import Foundation

// AVPlayer resolves these names relative to the relay's per-lease directory.
// Only the relay needs the server token. Match servePlaylist's exact child
// names and fail closed on any new HLS mechanism for referencing another URL.
enum ScopedPlaylist {
    static func rewrite(_ data: Data, token: String) throws -> Data {
        guard token.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil,
              let text = String(data: data, encoding: .utf8) else {
            throw PlaybackProblem.invalidMedia
        }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "#EXTM3U" else { throw PlaybackProblem.invalidMedia }
        let query = "?token=\(token)"
        var hasChild = false
        for index in lines.indices.dropFirst() {
            let line = lines[index]
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                guard isMetadata(line) else { throw PlaybackProblem.invalidMedia }
                continue
            }
            guard line.hasSuffix(query) else { throw PlaybackProblem.invalidMedia }
            let name = line.dropLast(query.count)
            guard name.wholeMatch(of: #/(?:segment-(?:[0-9]-)?[0-9]{9}\.ts|stream-[0-9]\.m3u8)/#) != nil else {
                throw PlaybackProblem.invalidMedia
            }
            lines[index] = String(name)
            hasChild = true
        }
        guard hasChild else { throw PlaybackProblem.invalidMedia }
        return Data(lines.joined(separator: "\n").utf8)
    }

    // Keep timing and ladder attributes intact, including program dates used
    // for live alignment. FFmpeg's MPEG-TS output needs no URI-bearing tags.
    private static func isMetadata(_ line: String) -> Bool {
        switch line {
        case "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-ENDLIST", "#EXT-X-DISCONTINUITY":
            return true
        default:
            guard let colon = line.firstIndex(of: ":"),
                  !line.lowercased().contains("uri"),
                  !line.contains("/"), !line.contains("?"),
                  line.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
            switch line[..<colon] {
            case "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
                 "#EXT-X-PLAYLIST-TYPE", "#EXT-X-PROGRAM-DATE-TIME", "#EXTINF", "#EXT-X-STREAM-INF":
                return true
            default:
                return false
            }
        }
    }
}
