import CoreMedia
import ReplayKit

#if arch(x86_64) && targetEnvironment(simulator)
// The shipped simulator slice carries an arm64 swiftmodule under the x86_64 name, so LJMeet
// cannot be imported from an x86_64 simulator build. Broadcasts never run in the simulator,
// so this stub only keeps Intel/Rosetta builds compiling; device and arm64-simulator builds
// use the real sender below.
final class SampleHandler: RPBroadcastSampleHandler {
    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        finishBroadcastWithError(NSError(
            domain: "JitsiScreenShare",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Screen sharing needs a device build (arm64)."]
        ))
    }
}
#else
import LJMeet

/// Broadcast upload extension entry point for the Objective-C demo.
///
/// ReplayKit launches this process when the user starts a broadcast; it only forwards video
/// frames to the App Group socket the host app listens on. The sender lives in LJMeet, so the
/// only thing shared with the app is the group id (and that must match
/// `ScreenShareConfiguration.appGroupIdentifier`, whose default is the value below).
final class SampleHandler: RPBroadcastSampleHandler {
    private let appGroupIdentifier = "group.com.jitsi.meetsdk"
    /// Must match `kScreenShareSocketFile` in the host app. The SDK default
    /// ("jitsi-broadcast.sock") puts the App Group path at exactly 104 bytes, which
    /// `ScreenShareReceiver` rejects (`sockaddr_un.sun_path` needs < 104).
    private let socketFileName = "js.sock"
    private var sender: ScreenShareBroadcastSender?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ScreenShareConfiguration.appGroupIdentifier = appGroupIdentifier
        ScreenShareConfiguration.socketFileName = socketFileName
        sender = ScreenShareBroadcastSender(
            appGroupIdentifier: appGroupIdentifier,
            socketFileName: socketFileName)
        if sender == nil {
            finishBroadcastWithError(NSError(
                domain: "JitsiScreenShare",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App Group \(appGroupIdentifier) is not configured for the extension."]
            ))
        }
    }

    override func broadcastPaused() {}

    override func broadcastResumed() {}

    override func broadcastFinished() {
        sender?.close()
        sender = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestampUs = Int64(CMTimeGetSeconds(time) * 1_000_000)
        sender?.send(pixelBuffer: pixelBuffer, timestampUs: timestampUs, rotation: .none)
    }
}
#endif
