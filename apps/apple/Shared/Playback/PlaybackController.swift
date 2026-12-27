import AVFoundation
import Combine
import Foundation

public enum PlaybackState: Equatable {
    case idle, tuning, playing, recovering, failed(String)
}

// Keep media authentication independent from the management session. AVFoundation
// holds its resource loader delegate weakly, so retain it for the entire airing.
private final class MediaTrust: NSObject, AVAssetResourceLoaderDelegate {
    let client: ServerClient
    // Both the resource loader queue and the playback controller run on main.
    private(set) var rejectedTrust = false
    init(_ client: ServerClient) { self.client = client }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForResponseTo challenge: URLAuthenticationChallenge) -> Bool {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, space.port == (client.origin.port ?? 443),
              client.accepts(trust, host: space.host) else {
            rejectedTrust = space.authenticationMethod == NSURLAuthenticationMethodServerTrust
            challenge.sender?.cancel(challenge)
            return true
        }
        challenge.sender?.use(URLCredential(trust: trust), for: challenge)
        return true
    }
}

@MainActor
public final class PlaybackController: ObservableObject {
    private struct Selection {
        let channel: GuideChannel
        let profile: Profile
        let client: ServerClient
    }
    private struct Grant: Decodable { let token: String }
    private struct Lease: Encodable { let channelId: Int64; let token: String }
    private enum Boundary: Error {
        case expiredBeforePlayback
        /// The server's sharing ceiling changed; retune, replacing this lease.
        case shared
        case handoff(Lease)
    }
    /// The rung to return to after this stream shared the server with another viewer.
    private var sharedRestore = 0
    /// The ceiling a return was last attempted for.
    private var sharedRaisedFor: Int?
    private var selection: Selection?
    private var task: Task<Void, Never>?
    private var activity: PlaybackActivity?
    public var pictureInPictureActive = false
    private var tracks = TrackSelection()
    private var file: Int64?
    private var captionTask: Task<Void, Never>?
    private var captionSource: CaptionSource?
    private var cues: SubtitleCues?
    @Published public private(set) var subtitleTracks: [PlaybackSubtitle] = []
    @Published public private(set) var selectedSubtitle: Int?
    @Published public private(set) var selectedAudio: Int?
    @Published public private(set) var caption = ""
    public let player = AVPlayer()
    @Published public private(set) var state: PlaybackState = .idle
    /// True while the server lowers other viewers' streams so this tune fits.
    @Published public private(set) var freeingCapacity = false
    @Published public private(set) var audioTracks: [PlaybackAudio] = []
    private var capabilities = CapabilityCache()
    private var qualityPreferences: QualityPreferences
    private var qualityOrigin: URL?
    public var qualityHeights: [Int] { capabilities.snapshot.qualityHeights }
    @Published public private(set) var maxHeight = 0
    @Published public private(set) var currentQuality: String?
    /// Tests shorten the capacity window; production uses PlaybackRecovery's default.
    var capacityRetryWindow = PlaybackRecovery.capacityRetryWindow

    public var qualityHeading: String {
        Self.qualityHeading(selection: maxHeight, currentQuality: currentQuality)
    }

    static func qualityHeading(selection: Int, currentQuality: String?) -> String {
        guard selection == 0 else { return "Quality (\(selection)p)" }
        let status = currentQuality.map { "Auto \($0)" } ?? "Auto"
        return "Quality (\(status))"
    }

    static func currentQualityLabel(size: CGSize) -> String? {
        guard let rung = qualityRung(size: size) else { return nil }
        return rung == 2160 ? "4k" : "\(rung)p"
    }

    private static let qualityRungs = [240, 360, 480, 720, 1080, 2160]

    private static func fittedHeight(size: CGSize) -> CGFloat? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        // A widescreen film may fill the encoder's 16:9 box horizontally.
        return max(size.height, (size.width * 9 / 16).rounded())
    }

    static func qualityRung(size: CGSize) -> Int? {
        guard let height = fittedHeight(size: size) else { return nil }
        return qualityRungs.min { abs(CGFloat($0) - height) < abs(CGFloat($1) - height) }
    }

    static func qualityCeiling(size: CGSize) -> Int? {
        guard let height = fittedHeight(size: size) else { return nil }
        // Learning needs the highest rung actually reached (allow two pixels
        // of encoder rounding), unlike the nearest rung used in the UI.
        return qualityRungs.last { CGFloat($0) <= height + 2 } ?? qualityRungs.first
    }

    private func updateCurrentQuality(_ item: AVPlayerItem) {
        let label = Self.currentQualityLabel(size: item.presentationSize)
        if currentQuality != label { currentQuality = label }
    }

    private func learnQuality(_ item: AVPlayerItem, stream: TunedStream, origin: URL, requested: Int) {
        // A rung lowered for another viewer says nothing about this device.
        guard (stream.serverCeiling ?? 0) == 0, !Task.isCancelled, player.currentItem === item, item.status == .readyToPlay,
              player.timeControlStatus == .playing, qualityOrigin == origin,
              let rung = Self.qualityCeiling(size: item.presentationSize) else { return }
        let source = stream.sourceVideoSize.flatMap { Self.qualityCeiling(size: $0) }
        qualityPreferences.learn(rung, requested: requested, source: source, origin: origin)
    }

    private func clearCurrentItem() {
        player.replaceCurrentItem(with: nil)
        currentQuality = nil
    }

    public func selectQuality(_ height: Int) {
        guard qualityHeights.contains(height) else { return }
        if let qualityOrigin { qualityPreferences.select(height, origin: qualityOrigin) }
        guard height != maxHeight else { return }
        maxHeight = height
        if state != .idle { retry() }
    }

    /// Only a challenged account session ends the viewer. A scoped playback
    /// token can expire independently and still use the usual retune path.
    public var onSessionExpired: ((ServerClient) -> Void)?
    public var onCertificateFailure: ((ServerClient) -> Void)?

    public init(defaults: UserDefaults? = nil) {
        qualityPreferences = QualityPreferences(defaults: defaults)
    }

    public func selectSubtitle(index: Int?) {
        guard let file, captionSource != nil else { return }
        if let index, !subtitleTracks.contains(where: { $0.id == index }) { return }
        tracks.chooseSubtitle(index, file: file)
        loadSubtitle(index)
    }

    private func loadSubtitle(_ index: Int?) {
        captionTask?.cancel()
        selectedSubtitle = index
        cues = nil
        caption = ""
        guard let index, let source = captionSource else { return }
        captionTask = Task { [weak self] in
            do {
                let result = try await source.load(index)
                if !Task.isCancelled { self?.cues = result }
            } catch {
                if !Task.isCancelled { self?.selectedSubtitle = nil }
            }
        }
    }

    private func clearTracks() {
        file = nil
        audioTracks = []
        selectedAudio = nil
        loadSubtitle(nil)
        captionSource = nil
        subtitleTracks = []
    }

    public func selectAudio(index: Int?) {
        guard let file, file > 0 else { return }
        if let index, !audioTracks.contains(where: { $0.id == index }) { return }
        tracks.chooseAudio(index, file: file)
        retry()
    }

    public func loadQualityPreferences(origin: URL) {
        guard qualityOrigin != origin else { return }
        qualityOrigin = origin
        let saved = qualityPreferences.record(for: origin).selection
        maxHeight = capabilities.snapshot.manualHeight(selection: saved)
    }

    public func tune(channel: GuideChannel, profile: Profile, client: ServerClient) {
        loadQualityPreferences(origin: client.origin)
        endActivity()
        tracks = TrackSelection()
        selection = Selection(channel: channel, profile: profile, client: client)
        retry()
    }

    /// Retune changed track defaults without resuming a suspended player.
    public func updatePreferences(_ profile: Profile) {
        guard let current = selection, current.profile.id == profile.id else { return }
        let old = current.profile
        guard old.preferredAudioLanguage != profile.preferredAudioLanguage ||
              old.subtitleLanguage != profile.subtitleLanguage || old.subtitleMode != profile.subtitleMode ||
              old.subtitlesEnabled != profile.subtitlesEnabled else { return }
        tracks = TrackSelection()
        selection = Selection(channel: current.channel, profile: profile, client: current.client)
        if state != .idle { retry() }
    }

    public func stop() {
        selection = nil
        suspend()
    }

    // Release the lease on pause or background. Retry retunes at the live
    // position instead of continuing an expired or unscheduled item.
    public func suspend() {
        clearTracks()
        task?.cancel()
        endActivity()
        clearCurrentItem()
        state = .idle
    }

    public func retry() {
        guard let selection else { return }
        let activity = self.activity ?? PlaybackActivity(client: selection.client, channelID: selection.channel.id,
                                                         profileID: selection.profile.id)
        self.activity = activity
        let previous = task
        clearTracks()
        previous?.cancel()
        clearCurrentItem()
        state = .tuning
        freeingCapacity = false
        sharedRestore = 0
        sharedRaisedFor = nil
        // A new tune must wait for the old lease to be released on accounts
        // with a one-stream limit, including rapid changes from the TV remote.
        task = Task {
            await previous?.value
            defer {
                if !Task.isCancelled, self.activity === activity { endActivity() }
            }
            var failures = 0
            var capacitySince: ContinuousClock.Instant?
            var makingRoomSeen = false
            var replacement: Lease?
            var forceEncode = false
            var expired = 0
            while !Task.isCancelled {
                capabilities.refreshIfNeeded()
                let report = capabilities.snapshot
                guard report.isUsable else {
                    state = .failed("This device could not confirm H.264 and AAC playback. Retry to check again.")
                    return
                }
                let saved = qualityPreferences.record(for: selection.client.origin).selection
                maxHeight = report.manualHeight(selection: saved)
                do {
                    let replacing = replacement
                    replacement = nil
                    try await playEntry(selection, forceEncode: forceEncode, report: report, replacing: replacing)
                    freeingCapacity = false
                    failures = 0
                    capacitySince = nil
                    makingRoomSeen = false
                    expired = 0
                    forceEncode = false
                } catch Boundary.handoff(let lease) {
                    // Keep the current picture while the replacement tunes.
                    replacement = lease
                    failures = 0
                } catch Boundary.expiredBeforePlayback {
                    guard !Task.isCancelled else { return }
                    // The server selects the next presented entry, including
                    // short ads. Bound repeated stale replies from a stuck clock.
                    expired += 1
                    guard expired < 3 else {
                        state = .failed("The schedule did not advance. Try tuning again.")
                        return
                    }
                    forceEncode = false
                } catch {
                    guard !Task.isCancelled else { return }
                    clearCurrentItem()
                    if ServerConnectionError.isCertificateFailure(error) {
                        stop()
                        state = .failed(ServerConnectionError.invalidCertificate.localizedDescription)
                        onCertificateFailure?(selection.client)
                        return
                    }
                    let response = error as? ServerError
                    if response?.isSessionExpired == true {
                        stop()
                        onSessionExpired?(selection.client)
                        return
                    }
                    let capacity = PlaybackRecovery.isCapacityRefusal(error)
                    if capacity { capacitySince = capacitySince ?? ContinuousClock.now } else { capacitySince = nil }
                    makingRoomSeen = capacity && (makingRoomSeen || PlaybackRecovery.isMakingRoom(error))
                    let capacityElapsed = capacitySince.map { $0.duration(to: ContinuousClock.now) } ?? .zero
                    let window = makingRoomSeen ? max(capacityRetryWindow, PlaybackRecovery.makingRoomRetryWindow) : capacityRetryWindow
                    freeingCapacity = capacity && PlaybackRecovery.isMakingRoom(error)
                    guard let delay = PlaybackRecovery.delay(for: error, failures: failures, capacityElapsed: capacityElapsed,
                                                             capacityWindow: window) else {
                        freeingCapacity = false
                        state = .failed(response?.localizedDescription ?? (error as? PlaybackProblem)?.localizedDescription
                                        ?? PlaybackProblem.player.localizedDescription)
                        return
                    }
                    if case PlaybackProblem.player = error {
                        guard report.hls else {
                            state = .failed("Direct playback failed and HLS is unavailable on this device.")
                            return
                        }
                        forceEncode = true
                    }
                    // A brief capacity refusal is part of tuning, not a lost connection.
                    if capacity {
                        state = .tuning
                    } else {
                        failures += 1
                        state = .recovering
                    }
                    try? await Task.sleep(for: delay)
                }
            }
            if let replacement { await release(selection.client, replacement) }
        }
    }

    private func endActivity() {
        activity?.end()
        activity = nil
    }

    private func playEntry(_ s: Selection, forceEncode: Bool, report: ViewerCapabilities, replacing: Lease? = nil) async throws {
        let id = s.channel.id, client = s.client
        var previous = replacing?.channelId == id ? replacing : nil
        if let replacing, previous == nil { await release(client, replacing) }
        if previous == nil { state = .tuning }
        // Cancellation must not discard an issued authorization before cleanup.
        let grant: Grant
        do {
            grant = try await Task {
                try await client.request(Grant.self, path: "/api/playback/sessions",
                                         method: "POST", body: ["channelId": id])
            }.value
        } catch {
            if let previous { await release(client, previous) }
            throw error
        }
        let lease = Lease(channelId: id, token: grant.token)
        let result: Result<Void, Error>
        do {
            try Task.checkCancellation()
            let learnedHeight = qualityPreferences.record(for: client.origin).learnedHeight
            let requested = maxHeight > 0 ? maxHeight : (report.autoStartupHeight(learnedHeight: learnedHeight) ?? 0)
            let body = TuneRequest(token: grant.token, profileId: s.profile.id,
                                   audioLanguage: s.profile.preferredAudioLanguage, maxHeight: maxHeight,
                                   audioTrackIndex: tracks.audio?.index, audioMediaFileId: tracks.audio?.file,
                                   forceEncode: forceEncode, capabilities: report, learnedHeight: learnedHeight,
                                   replacementToken: previous?.token)
            var stream = try await client.request(TunedStream.self, path: "/api/channels/\(id)/tune",
                                                  method: "POST", body: body)
            let deadline = ContinuousClock.now + .seconds(60)
            var end = ContinuousClock.now + .seconds(try stream.remainingPresentation())
            while true {
                try Task.checkCancellation()
                guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
                guard stream.plan.supported(by: report) else { throw ServerConnectionError.invalidResponse }
                if stream.ready { break }
                guard ContinuousClock.now < deadline else { throw PlaybackProblem.timeout }
                try await Task.sleep(until: min(end, ContinuousClock.now + .milliseconds(500)), clock: .continuous)
                guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
                stream = try await status(client, lease)
                end = min(end, ContinuousClock.now + .seconds(try stream.remainingPresentation()))
            }
            // The replacement holds the capacity now; the old picture plays from its buffer.
            if let old = previous {
                previous = nil
                await release(client, old)
            }
            try await present(stream, client, lease, end: end, requested: requested)
            result = .success(())
        } catch { result = .failure(error) }
        if let old = previous {
            previous = nil
            await release(client, old)
        }
        if case .failure(let error) = result, let boundary = error as? Boundary, case .shared = boundary, !Task.isCancelled {
            // The next tune replaces this lease; keep it and the picture until then.
            throw Boundary.handoff(lease)
        }
        if !Task.isCancelled {
            clearTracks()
            state = .tuning
            // AVKit keeps the PiP layer during an airing handoff. Leave the
            // previous frame attached until the next item replaces it.
            if !pictureInPictureActive { clearCurrentItem() }
        }
        await release(client, lease)
        try result.get()
    }

    // DELETE is idempotent. A lost response can mean that the server
    // already released the lease. Finish cleanup even on cancellation.
    private func release(_ client: ServerClient, _ lease: Lease) async {
        await Task {
            for attempt in 0...1 {
                do {
                    _ = try await client.requestData(path: "/api/playback/sessions", method: "DELETE",
                                                     body: lease, timeout: 5)
                    return
                } catch let error as URLError where attempt == 0 &&
                    [.networkConnectionLost, .timedOut].contains(error.code) {
                    continue
                } catch { return }
            }
        }.value
    }

    private func status(_ client: ServerClient, _ lease: Lease) async throws -> TunedStream {
        try await client.request(TunedStream.self, path: "/api/playback/status", method: "POST", body: lease)
    }

    private func present(_ stream: TunedStream, _ client: ServerClient, _ lease: Lease, end: ContinuousClock.Instant, requested: Int) async throws {
        let timing = try stream.timeline()
        guard timing.remaining > 0 else { throw Boundary.expiredBeforePlayback }
        let start = ContinuousClock.now
        var url = try stream.mediaURL(origin: client.origin, channel: lease.channelId, token: lease.token)
        #if targetEnvironment(simulator)
        if SyntheticHousehold.enabled {
            let local = Bundle.main.url(forResource: "household", withExtension: "mp4")
            url = try SyntheticHousehold.mediaURL(for: url, resource: local)
        }
        #endif
        let relay = client.requiresMediaRelay && !url.isFileURL
            ? try InstanceMediaRelay(client: client, channel: lease.channelId, token: lease.token,
                                     direct: stream.plan.mode == .direct) : nil
        defer { relay?.stop() }
        if let relay {
            url = try await relay.start()
            try Task.checkCancellation()
        }
        let trust = MediaTrust(client)
        defer { withExtendedLifetime(trust) {} }
        // The server deliberately serves extensionless /source bytes as
        // application/octet-stream. MP4 is our only negotiated direct format.
        var options: [String: Any] = [AVURLAssetHTTPCookiesKey: [HTTPCookie]()]
        if stream.plan.mode == .direct { options[AVURLAssetOverrideMIMETypeKey] = "video/mp4" }
        let asset = AVURLAsset(url: url, options: options)
        asset.resourceLoader.setDelegate(trust, queue: .main)
        do {
            try await play(asset, stream: stream, client: client, lease: lease, start: start, deadline: end, timing: timing, requested: requested)
        } catch where trust.rejectedTrust || relay?.rejectedTrust == true {
            throw ServerConnectionError.invalidCertificate
        }
    }

    private func play(_ asset: AVURLAsset, stream: TunedStream, client: ServerClient, lease: Lease,
                      start: ContinuousClock.Instant, deadline: ContinuousClock.Instant,
                      timing: (offset: Double, remaining: Double, date: Date?), requested: Int) async throws {
        var end = deadline
        let activity = self.activity
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        while item.status == .unknown {
            guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
            guard ContinuousClock.now < start + .seconds(30) else { throw PlaybackProblem.timeout }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
        guard item.status == .readyToPlay else { throw PlaybackProblem.player }
        let elapsed = start.duration(to: .now).components
        let adjustment = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        if let date = timing.date {
            // The immediate result only reports acceptance. Wait
            // for the new HLS timebase before playing a replacement item.
            let (results, completion) = AsyncStream<Bool>.makeStream()
            guard item.seek(to: date.addingTimeInterval(adjustment), completionHandler: { finished in
                completion.yield(finished)
                completion.finish()
            }) else { throw PlaybackProblem.player }
            let seekDeadline = min(end, start + .seconds(45))
            let timeout = Task {
                try await Task.sleep(until: seekDeadline, clock: .continuous)
                completion.finish()
            }
            defer { timeout.cancel() }
            var iterator = results.makeAsyncIterator()
            let finished = await iterator.next()
            try Task.checkCancellation()
            guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
            guard finished == true else { throw PlaybackProblem.player }
        } else {
            let target = CMTime(seconds: timing.offset + adjustment, preferredTimescale: 600)
            guard await item.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                else { throw PlaybackProblem.player }
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
        file = stream.mediaFileId
        audioTracks = stream.audioTracks ?? []
        subtitleTracks = stream.subtitles ?? []
        captionSource = CaptionSource(client: client, channel: lease.channelId, token: lease.token)
        selectedAudio = audioTracks.first { $0.id == stream.plan.audioTrackIndex }?.id
        if let profile = selection?.profile { loadSubtitle(tracks.reconcile(stream, profile: profile)) }
        player.play()
        var progress = PlaybackProgress(now: .now)
        while player.timeControlStatus != .playing || !progress.advancing {
            guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
            guard item.status != .failed, ContinuousClock.now < start + .seconds(45) else {
                throw PlaybackProblem.player
            }
            try progress.observe(item.currentTime().seconds, now: .now)
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < end else { throw Boundary.expiredBeforePlayback }
        updateCurrentQuality(item)
        learnQuality(item, stream: stream, origin: client.origin, requested: requested)
        state = .playing
        activity?.report(token: lease.token, paused: false)
        var nextRenewal = start + .seconds(10)
        var pausedInPictureInPicture = false
        while ContinuousClock.now < end {
            try await Task.sleep(until: min(end, ContinuousClock.now + .milliseconds(250)), clock: .continuous)
            guard ContinuousClock.now < end else { break }
            guard item.status != .failed else { throw PlaybackProblem.player }
            let mediaRemaining = item.duration.seconds - item.currentTime().seconds
            pausedInPictureInPicture = pictureInPictureActive && player.timeControlStatus == .paused &&
                (!mediaRemaining.isFinite || mediaRemaining > 0.5)
            if pausedInPictureInPicture { progress = PlaybackProgress(now: .now) }
            let advanced = try progress.observe(item.currentTime().seconds, now: .now)
            activity?.report(token: lease.token, paused: pausedInPictureInPicture)
            updateCurrentQuality(item)
            if advanced { learnQuality(item, stream: stream, origin: client.origin, requested: requested) }
            if let cues {
                var seconds = item.currentTime().seconds
                if stream.plan.mode != .direct {
                    if let date = item.currentDate(), let origin = timing.date {
                        seconds = date.timeIntervalSince(origin) + timing.offset
                    }
                    seconds += stream.streamOffsetSeconds
                }
                let text = cues.text(at: seconds)
                if caption != text { caption = text }
            }
            if ContinuousClock.now >= nextRenewal {
                let renewed = try await status(client, lease)
                try Task.checkCancellation()
                end = min(end, ContinuousClock.now + .seconds(try renewed.remainingPresentation()))
                nextRenewal = ContinuousClock.now + .seconds(10)
                let ceiling = renewed.serverCeiling ?? 0
                // A manual stream admitted or joined under a ceiling may return to its choice.
                if ceiling > 0, maxHeight > 0 { sharedRestore = max(sharedRestore, maxHeight) }
                if let output = Self.qualityRung(size: item.presentationSize),
                   let target = PlaybackRecovery.sharedTarget(ceiling: ceiling, output: output,
                                                              restore: sharedRestore, raisedFor: sharedRaisedFor) {
                    // Lowering remembers what to return to; each raised ceiling is tried once.
                    if target < output {
                        sharedRestore = max(sharedRestore, maxHeight > 0 ? maxHeight : output)
                        sharedRaisedFor = nil
                    } else {
                        sharedRaisedFor = ceiling
                    }
                    throw Boundary.shared
                }
            }
        }
        // Leave the paused frame available to system PiP controls. Once resumed,
        // the next tune joins the current airing instead of renewing an old lease.
        while pausedInPictureInPicture && pictureInPictureActive && player.timeControlStatus == .paused && item.status != .failed {
            try await Task.sleep(for: .milliseconds(250))
        }
    }
}
