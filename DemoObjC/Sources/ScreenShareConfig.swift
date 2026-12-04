import Foundation

#if !(arch(x86_64) && targetEnvironment(simulator))
import LJMeet

/// `ScreenShareConfiguration` is Swift-only, so this is the one place the Objective-C host
/// configures it. `ViewController` calls `configure` once at launch, before the first share.
///
/// The socket file name is not the SDK default on purpose: "jitsi-broadcast.sock" makes the
/// path `/private/var/mobile/Containers/Shared/AppGroup/<UUID>/jitsi-broadcast.sock` exactly
/// 104 bytes, and `ScreenShareReceiver` requires `< 104` for `sockaddr_un.sun_path`. A short
/// name keeps it at ~91 bytes. The broadcast extension sets the same name.
@objc(LJMeetScreenShareConfig)
public final class LJMeetScreenShareConfig: NSObject {
    @objc public static func configure(
        appGroup: String,
        socketFileName: String,
        extensionBundleID: String?
    ) {
        ScreenShareConfiguration.appGroupIdentifier = appGroup
        ScreenShareConfiguration.socketFileName = socketFileName
        ScreenShareConfiguration.extensionBundleIdentifier = extensionBundleID
    }
}

#else
/// The x86_64 simulator slice ships an arm64 swiftmodule, so LJMeet cannot be imported from
/// an x86_64 build. Nothing to configure: screen sharing needs a device anyway (the App Group
/// socket path is longer than `sockaddr_un` allows in a simulator container).
@objc(LJMeetScreenShareConfig)
public final class LJMeetScreenShareConfig: NSObject {
    @objc public static func configure(
        appGroup: String,
        socketFileName: String,
        extensionBundleID: String?
    ) {}
}
#endif
