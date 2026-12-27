import Foundation

// These response types mirror the viewer API and keep schedule timestamps in UTC until display.
public struct PairingServer: Decodable, Sendable {
    public let name: String
    public let service: String
    public let protocolVersion: Int
    public let pairingEnabled: Bool

    private enum CodingKeys: String, CodingKey {
        case name, service, pairingEnabled
        case protocolVersion = "protocol"
    }
}

public struct AuthStatus: Decodable, Sendable {
    public let setupRequired: Bool
    public let authenticated: Bool
    public let username: String?
    public let mustChangePassword: Bool?
}

public struct Profile: Decodable, Identifiable, Sendable {
    public let id: Int64
    public let name: String
    public let role: String?
    public let audienceTier: String
    public let hasPin: Bool
    public let icon: String?
    public let audioLanguage: String?
    public let subtitleLanguage: String?
    public let subtitleMode: String?
    public let subtitlesEnabled: Bool?
    public let guideTimeFormat: String?
    public let lastWatchedChannelId: Int64?

    /// The server uses English when a profile has no audio preference.
    public var preferredAudioLanguage: String {
        let value = audioLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.flatMap { $0.isEmpty ? nil : $0 } ?? "en"
    }

    /// Older servers used a Boolean instead of the subtitle mode string.
    public var effectiveSubtitleMode: String {
        let configured = subtitleMode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if configured.isEmpty || configured == "null" { return subtitlesEnabled == true ? "always" : "off" }
        return configured
    }

    public static func isValidPIN(_ value: String) -> Bool {
        (4...6).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// Changes to access rules require a fresh choice at the profile picker.
    public func canContinueViewing(as updated: Profile) -> Bool {
        id == updated.id && hasPin == updated.hasPin && guideAudienceTier == updated.guideAudienceTier
    }

    public func guideClockLabel(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        if guideTimeFormat == "24h" { return String(format: "%02d:%02d", hour, minute) }
        let clockHour = (hour + 11) % 12 + 1
        let format = guideTimeFormat == "12h-padded" ? "%02d:%02d" : "%d:%02d"
        return String(format: format, clockHour, minute) + (hour < 12 ? " AM" : " PM")
    }

    /// Unknown values use the youngest tier so a client cannot silently widen the lineup.
    public var guideAudienceTier: String {
        switch audienceTier {
        case "adult", "teen": audienceTier
        default: "young_child"
        }
    }
}

public struct GuideChannel: Decodable, Identifiable, Sendable {
    public let id: Int64
    public let number: Int
    public let name: String
    public let audienceTier: String?
    public let airings: [GuideAiring]
    public let previousAirings: [GuideAiring]?

    private enum CodingKeys: String, CodingKey {
        case id = "channelId"
        case number, name, audienceTier
        case airings = "programs"
        case previousAirings = "previousPrograms"
    }

    public init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(Int64.self, forKey: .id)
        number = try row.decode(Int.self, forKey: .number)
        name = try row.decode(String.self, forKey: .name)
        audienceTier = try row.decodeIfPresent(String.self, forKey: .audienceTier)
        airings = try Self.schedule(row.decode([GuideAiring].self, forKey: .airings))
        previousAirings = try row.decodeIfPresent([GuideAiring].self, forKey: .previousAirings).map(Self.schedule)
    }

    private static func schedule(_ programs: [GuideAiring]) throws -> [GuideAiring] {
        guard programs.allSatisfy({ $0.startsAt < $0.endsAt }) else {
            throw ServerConnectionError.invalidResponse
        }
        return programs.sorted { $0.startsAt < $1.startsAt }
    }

    /// The server has already classified previousPrograms as ended. A slow
    /// device clock must never make a history entry eligible for tuning.
    public func currentAiring(at date: Date) -> GuideAiring? {
        airings.first { $0.startsAt <= date && date < $0.endsAt }
    }

    public func upcomingAirings(after date: Date) -> [GuideAiring] {
        // Keep commercial cuts in the timeline but list each show only once.
        // A zero-offset replay of the same file is a new scheduled showing.
        var lastFile = previousAirings?.last(where: { $0.kind != "commercial" })?.mediaFileId
        return airings.filter { airing in
            guard airing.kind != "commercial" else { return false }
            let continuation = lastFile == airing.mediaFileId && (airing.sourceOffsetSeconds ?? 0) > 0
            lastFile = airing.mediaFileId
            return !continuation && airing.startsAt > date
        }
    }
}

public struct GuideAiring: Decodable, Identifiable, Sendable {
    public let mediaFileId: Int64
    public let kind: String
    public let title: String
    public let mediaType: String?
    public let year: Int?
    public let airDate: String?
    public let sourceOffsetSeconds: Double?
    public let seriesTitle: String?
    public let overview: String?
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let contentRating: String?
    public let startsAt: Date
    public let endsAt: Date

    public var id: Date { startsAt }
    public var displayTitle: String {
        guard mediaType != "movie", let series = seriesTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !series.isEmpty else { return title }
        return series
    }
}
