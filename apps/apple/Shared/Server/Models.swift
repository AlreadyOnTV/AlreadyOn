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
    public let audienceTier: String
    public let hasPin: Bool
    public let icon: String?
    public let audioLanguage: String?
    public let subtitleLanguage: String?
    public let subtitleMode: String?
    public let subtitlesEnabled: Bool?
    public let guideTimeFormat: String?
    public let lastWatchedChannelId: Int64?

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
    public let airings: [GuideAiring]
    public let previousAirings: [GuideAiring]?

    private enum CodingKeys: String, CodingKey {
        case id = "channelId"
        case number, name
        case airings = "programs"
        case previousAirings = "previousPrograms"
    }

    public func currentAiring(at date: Date) -> GuideAiring? {
        airings.first { $0.startsAt <= date && date < $0.endsAt } ??
            previousAirings?.first { $0.startsAt <= date && date < $0.endsAt }
    }

    public func upcomingAirings(after date: Date) -> [GuideAiring] {
        airings.filter { $0.kind != "commercial" && $0.startsAt > date }
    }
}

public struct GuideAiring: Decodable, Identifiable, Sendable {
    public let mediaFileId: Int64
    public let kind: String
    public let title: String
    public let seriesTitle: String?
    public let overview: String?
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let contentRating: String?
    public let startsAt: Date
    public let endsAt: Date

    public var id: Date { startsAt }
    public var displayTitle: String { seriesTitle.flatMap { $0.isEmpty ? nil : $0 } ?? title }
}
