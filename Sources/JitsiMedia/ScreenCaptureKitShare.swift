#if canImport(ScreenCaptureKit)
import CoreMedia
import Foundation
import JitsiCore
import ScreenCaptureKit

/// Screen sharing on iOS 27 and later.
///
/// ScreenCaptureKit captures the display inside this process, so there is no broadcast
/// upload extension, no App Group socket, and — unlike the ReplayKit path — no
/// `RPSystemBroadcastPickerView` whose internal button the host has to tap. The SDK calls
/// `SCContentSharingPicker.present()` itself; iOS still shows the system sheet and the
/// person still confirms what to share, which is the part no API can skip.
///
/// The host app must declare `NSScreenCaptureUsageDescription`. Declaring the
/// `screen-capture` background mode keeps the stream alive when the app is not frontmost.
///
/// Frames arrive on a private queue and are handed to the backend as `ScreenShareFrame`,
/// the same shape the ReplayKit socket path produces.
@available(iOS 27.0, *)
final class ScreenCaptureKitShare: NSObject {
    private let queue = DispatchQueue(label: "com.jitsi.screenshare.sck")
    private let onFrame: (ScreenShareFrame) -> Void
    private let onFailure: (Error) -> Void

    private var stream: SCStream?
    private var stopped = false

    init(onFrame: @escaping (ScreenShareFrame) -> Void, onFailure: @escaping (Error) -> Void) {
        self.onFrame = onFrame
        self.onFailure = onFailure
        super.init()
    }

    /// Presents the system content-sharing picker. Frames start once the person confirms;
    /// this call itself is asynchronous and never blocks `startScreenShare`.
    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            let picker = SCContentSharingPicker.shared
            guard picker.isAvailable else {
                self.onFailure(JitsiError.unsupported("screen capture is not available on this device"))
                return
            }
            // Microphone and camera are not part of the desktop track: audio already comes
            // from the SDK's own device module and the camera has its own track.
            var configuration = SCContentSharingPickerConfiguration()
            configuration.showsMicrophoneControl = false
            picker.defaultConfiguration = configuration
            picker.add(self)
            picker.isActive = true
            picker.present()
        }
    }

    /// Detaches the observer and stops the stream. Safe to call twice and from any thread.
    func stop() {
        stopped = true
        queue.async {
            let stream = self.stream
            self.stream = nil
            DispatchQueue.main.async {
                let picker = SCContentSharingPicker.shared
                picker.remove(self)
                picker.isActive = false
            }
            if let stream {
                Task { try? await stream.stopCapture() }
            }
        }
    }

    private func startStream(with filter: SCContentFilter, replacing previous: SCStream?) {
        guard !stopped else { return }
        // The picker can be re-opened while a stream is up (`for: stream` is then non-nil).
        // Rebuilding is cheaper than reasoning about a partially updated filter, and the
        // track keeps its id, so the conference is not renegotiated.
        if let previous {
            Task { try? await previous.stopCapture() }
        }

        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, Int(filter.contentRect.width * scale))
        configuration.height = max(1, Int(filter.contentRect.height * scale))

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            onFailure(error)
            return
        }
        self.stream = stream
        Task { [weak self] in
            do {
                try await stream.startCapture()
            } catch {
                self?.onFailure(error)
            }
        }
    }
}

// MARK: - SCContentSharingPickerObserver

@available(iOS 27.0, *)
extension ScreenCaptureKitShare: SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        // The picker calls back on an arbitrary queue; the stream state belongs to `queue`.
        queue.async {
            let previous = self.stream
            self.startStream(with: filter, replacing: previous)
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        // Dismissing the sheet is not an error: the desktop track stays live (and empty)
        // until the host stops sharing, which mirrors the broadcast-extension behaviour.
        NSLog("[jitsi-media] screen share: system picker dismissed")
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        onFailure(error)
    }
}

// MARK: - SCStreamOutput / SCStreamDelegate

@available(iOS 27.0, *)
extension ScreenCaptureKitShare: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestampUs = Int64(CMTimeGetSeconds(time) * 1_000_000)
        // Frames arrive in the display's current orientation; there is no separate rotation
        // to apply, so the wire value is always `.none`.
        onFrame(ScreenShareFrame(pixelBuffer: pixelBuffer, timestampUs: timestampUs, rotation: .none))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !stopped else { return }
        NSLog("[jitsi-media] screen share stopped: %@", "\(error)")
        onFailure(error)
    }
}
#endif
