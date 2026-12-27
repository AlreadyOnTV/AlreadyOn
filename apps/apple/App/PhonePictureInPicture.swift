#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI
import UIKit

// AVKit retains one source layer as the same player moves between preview and
// fullscreen. Keeping that layer avoids invalidating a floating PiP session.
@MainActor
final class PhonePictureInPicture: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published private(set) var canStart = false
    @Published var startFailed = false

    private let playerLayer = AVPlayerLayer()
    private var controller: AVPictureInPictureController?
    private var possibility: NSKeyValueObservation?
    private var audioReady = false
    private var playbackReady = false
    private var wasPossibleBeforeBackground = false
    private var transition: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var ownsPlayback = false
    private var explicitStart = false
    private var didStart = false

    var changed: (Bool, Bool) -> Void = { _, _ in }
    var restore: () -> Bool = { false }

    func show(in host: PhoneVideoHost, player: AVPlayer, playing: Bool, allowsAutomatic: Bool) {
        if playerLayer.player !== player { playerLayer.player = player }
        if playerLayer.superlayer !== host.layer {
            host.layer.addSublayer(playerLayer)
            host.playerLayer = playerLayer
            host.setNeedsLayout()
        }
        playbackReady = playing
        if playing && !audioReady {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
                audioReady = true
            } catch {
                return
            }
        }
        if audioReady && controller == nil { createController() }
        controller?.canStartPictureInPictureAutomaticallyFromInline = playing && allowsAutomatic
    }

    private func createController() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
        self.controller = controller
        controller.delegate = self
        controller.requiresLinearPlayback = true
        possibility = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.canStart = self.controller?.isPictureInPicturePossible == true
            }
        }
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible, playbackReady, !ownsPlayback else { return }
        explicitStart = true
        protectPlayback()
        awaitSystemStart()
        controller.startPictureInPicture()
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active { wasPossibleBeforeBackground = false }
        if phase == .inactive {
            wasPossibleBeforeBackground = playbackReady && (canStart || controller?.isPictureInPicturePossible == true)
        }
        guard phase == .background, let controller else { return }
        if controller.isPictureInPictureActive {
            didStart = true
            if playbackReady || ownsPlayback { protectPlayback() }
            return
        }
        if ownsPlayback || (playbackReady && controller.canStartPictureInPictureAutomaticallyFromInline
                            && (wasPossibleBeforeBackground || canStart || controller.isPictureInPicturePossible)) {
            // SwiftUI can report background before AVKit's will-start callback.
            // Give the system a short window, including when auto-start is disabled in Settings.
            protectPlayback()
            if backgroundTask == .invalid {
                backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Picture in Picture transition") { [weak self] in
                    Task { @MainActor in self?.finish() }
                }
            }
            awaitSystemStart()
        }
    }

    func stop() {
        playbackReady = false
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if controller?.isPictureInPictureActive == true {
            controller?.stopPictureInPicture()
        }
        finish()
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, self.ownsPlayback || self.playbackReady else { return }
            self.protectPlayback()
            self.awaitSystemStart()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.ownsPlayback {
                self.didStart = true
                self.endTransition()
            } else {
                self.controller?.stopPictureInPicture()
            }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.startFailed = self.explicitStart
            self.finish()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in self?.finish() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping @Sendable (Bool) -> Void) {
        Task { @MainActor [weak self] in completion(self?.restore() ?? false) }
    }

    private func protectPlayback() {
        guard !ownsPlayback else { return }
        ownsPlayback = true
        changed(true, false)
    }

    private func awaitSystemStart() {
        transition?.cancel()
        transition = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard let self else { return }
            if self.controller?.isPictureInPictureActive == true {
                self.didStart = true
                self.endTransition()
            } else {
                self.startFailed = self.explicitStart
                self.finish()
            }
        }
    }

    private func endTransition() {
        transition?.cancel()
        transition = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func finish() {
        endTransition()
        explicitStart = false
        let stoppedAfterStarting = didStart
        didStart = false
        guard ownsPlayback else { return }
        ownsPlayback = false
        // An expired automatic-start window does not imply a user paused PiP.
        changed(false, stoppedAfterStarting)
    }
}

struct PhoneVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    let pictureInPicture: PhonePictureInPicture
    let active: Bool
    let playing: Bool
    let allowsAutomatic: Bool

    func makeUIView(context: Context) -> PhoneVideoHost {
        let view = PhoneVideoHost()
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: PhoneVideoHost, context: Context) {
        if active { pictureInPicture.show(in: view, player: player, playing: playing, allowsAutomatic: allowsAutomatic) }
    }
}

final class PhoneVideoHost: UIView {
    weak var playerLayer: AVPlayerLayer?

    override func layoutSubviews() {
        super.layoutSubviews()
        // Only the current host may lay out the layer during modal transitions.
        if let playerLayer, playerLayer.superlayer === layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
#endif
