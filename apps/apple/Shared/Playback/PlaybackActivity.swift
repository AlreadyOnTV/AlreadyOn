import Foundation

/// One dashboard row follows the selected channel across airing and rendition changes.
@MainActor
final class PlaybackActivity {
    private struct Report: Encodable {
        let viewerId: String
        let token: String
        let channelId: Int64
        let profileId: Int64
        let paused: Bool
        let appVersion: String
    }

    private let client: ServerClient
    private let viewerID = UUID().uuidString
    private let channelID: Int64
    private let profileID: Int64
    private let appVersion: String
    private var lastReport: (token: String, paused: Bool, instant: ContinuousClock.Instant)?
    private var request: Task<Void, Never>?
    private var ended = false

    init(client: ServerClient, channelID: Int64, profileID: Int64) {
        self.client = client
        self.channelID = channelID
        self.profileID = profileID
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        if let build = info?["CFBundleVersion"] as? String, !version.isEmpty {
            appVersion = "\(version) (\(build))"
        } else {
            appVersion = version
        }
    }

    func report(token: String, paused: Bool) {
        guard !ended, request == nil else { return }
        let now = ContinuousClock.now
        if let lastReport, lastReport.token == token, lastReport.paused == paused,
           now < lastReport.instant + .seconds(5) { return }
        lastReport = (token, paused, now)
        let body = Report(viewerId: viewerID, token: token, channelId: channelID,
                          profileId: profileID, paused: paused, appVersion: appVersion)
        // Telemetry is best effort and must not delay the player's timing or lease renewal.
        request = Task { [weak self, client] in
            defer { self?.request = nil }
            _ = try? await client.requestData(path: "/api/playback/activity", method: "POST", body: body, timeout: 4)
        }
    }

    func end() {
        guard !ended else { return }
        ended = true
        guard lastReport != nil else { return }
        request?.cancel()
        // The server marks this ID ended even if its last heartbeat is still in flight.
        // Resuming after an explicit stop always starts with a fresh ID.
        Task { [client, viewerID] in
            _ = try? await client.requestData(path: "/api/playback/activity", method: "DELETE",
                                              body: ["viewerId": viewerID], timeout: 5)
        }
    }
}
