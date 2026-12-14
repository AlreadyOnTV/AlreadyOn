/// One AVPlayer byte range. Keep each upstream MP4 read bounded even for an open-ended seek.
struct MediaRange {
    static let chunkSize: Int64 = 1_048_576

    private enum Selection {
        case interval(Int64, Int64)
        case suffix(Int64)
    }
    private let selection: Selection

    init(header: String?) throws {
        guard let header else {
            selection = .interval(0, Int64.max)
            return
        }
        guard header.utf8.count <= 128, header.prefix(6).lowercased() == "bytes=" else {
            throw PlaybackProblem.invalidMedia
        }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw PlaybackProblem.invalidMedia }
        if parts[0].isEmpty {
            let length = try Self.number(parts[1])
            // The file size is unknown until the first response, so a suffix must fit in one read.
            guard length > 0, length <= Self.chunkSize else { throw PlaybackProblem.invalidMedia }
            selection = .suffix(length)
        } else {
            let start = try Self.number(parts[0])
            let end = parts[1].isEmpty ? Int64.max : try Self.number(parts[1])
            guard start < Int64.max, end >= start else { throw PlaybackProblem.invalidMedia }
            selection = .interval(start, end)
        }
    }

    var firstRequest: String {
        switch selection {
        case let .interval(start, end):
            return "bytes=\(start)-\(Self.chunkEnd(start, end))"
        case let .suffix(length):
            return "bytes=-\(length)"
        }
    }

    /// All ends are inclusive. Verify the first 206 before advertising the entire range to AVPlayer.
    func resolve(contentRange: String, count: Int) throws
        -> (start: Int64, end: Int64, total: Int64, firstEnd: Int64) {
        guard contentRange.utf8.count <= 128, contentRange.prefix(6).lowercased() == "bytes " else {
            throw PlaybackProblem.invalidMedia
        }
        let parts = contentRange.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw PlaybackProblem.invalidMedia }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { throw PlaybackProblem.invalidMedia }
        let total = try Self.number(parts[1])
        guard total > 0 else { throw PlaybackProblem.invalidMedia }
        let start: Int64
        let end: Int64
        switch selection {
        case let .interval(lower, upper):
            guard lower < total else { throw PlaybackProblem.invalidMedia }
            start = lower
            end = min(upper, total - 1)
        case let .suffix(length):
            start = max(0, total - length)
            end = total - 1
        }
        let firstEnd = Self.chunkEnd(start, end)
        guard try Self.number(bounds[0]) == start, try Self.number(bounds[1]) == firstEnd,
              Int64(count) == firstEnd - start + 1 else { throw PlaybackProblem.invalidMedia }
        return (start, end, total, firstEnd)
    }

    private static func chunkEnd(_ start: Int64, _ end: Int64) -> Int64 {
        // Limit the delta before adding it to a potentially very large seek offset.
        start + min(end - start, chunkSize - 1)
    }

    private static func number(_ value: Substring) throws -> Int64 {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int64(value) else {
            throw PlaybackProblem.invalidMedia
        }
        return number
    }
}
