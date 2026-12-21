import Foundation

// Quality belongs to this device and HTTPS server, across viewer profiles.
struct QualityPreferences {
    struct Record: Codable, Equatable {
        var selection = 0
        var learnedHeight: Int?
    }

    private static let key = "playbackQualityByOrigin"
    private let defaults: UserDefaults?
    private var records: [String: Record]

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        records = defaults?.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([String: Record].self, from: $0)
        } ?? [:]
    }

    func record(for origin: URL) -> Record { records[origin.absoluteString] ?? Record() }

    mutating func select(_ height: Int, origin: URL) {
        var record = record(for: origin)
        record.selection = height
        save(record, origin: origin)
    }

    mutating func learn(_ output: Int, requested: Int, source: Int?, origin: URL) {
        // A small source can play below the requested quality without proving
        // the device needs a lower ceiling on its next, higher-resolution channel.
        var record = record(for: origin)
        if output < requested, source.map({ $0 > output }) != true {
            // A source-limited result can still confirm a higher quality than
            // a previously learned low rung, without lowering a higher one.
            guard let learned = record.learnedHeight, output > learned else { return }
        }
        record.learnedHeight = output
        save(record, origin: origin)
    }

    private mutating func save(_ record: Record, origin: URL) {
        guard records[origin.absoluteString] != record else { return }
        records[origin.absoluteString] = record
        defaults?.set(try? JSONEncoder().encode(records), forKey: Self.key)
    }
}
