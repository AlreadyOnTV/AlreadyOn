#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI

// AVKit presents the same player layer in the floating window. The viewer
// owns the stream lease throughout the transition and on return.
@MainActor
final class PhonePictureInPicture: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published private(set) var canStart = false
    @Published var startFailed = false
    private var controller: AVPictureInPictureController?
    private var possibility: NSKeyValueObservation?
    private var requested = false
    var changed: (Bool) -> Void = { _ in }
    var restore: () -> Bool = { false }

    func attach(to layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: layer) else { return }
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
        guard let controller, controller.isPictureInPicturePossible, !requested else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            startFailed = true
            return
        }
        // Protect the lease before UIKit can deliver a background transition.
        requested = true
        changed(true)
        controller.startPictureInPicture()
    }

    func stop() {
        if controller?.isPictureInPictureActive == true {
            controller?.stopPictureInPicture()
        } else if requested {
            finish()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, !self.requested else { return }
            self.controller?.stopPictureInPicture()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.requested else { return }
            self.finish()
            self.startFailed = true
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in self?.finish() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping @Sendable (Bool) -> Void) {
        Task { @MainActor [weak self] in completion(self?.restore() ?? false) }
    }

    private func finish() {
        guard requested else { return }
        requested = false
        changed(false)
    }
}

struct PhoneFullscreenVideo: UIViewRepresentable {
    let player: AVPlayer
    let pictureInPicture: PhonePictureInPicture

    func makeUIView(context: Context) -> VideoSurface.PlayerSurface {
        let view = VideoSurface.PlayerSurface()
        view.backgroundColor = .black
        view.layerPlayer.videoGravity = .resizeAspect
        view.layerPlayer.player = player
        pictureInPicture.attach(to: view.layerPlayer)
        return view
    }

    func updateUIView(_ view: VideoSurface.PlayerSurface, context: Context) {
        if view.layerPlayer.player !== player { view.layerPlayer.player = player }
    }
}
#endif
