// swift-tools-version: 6.0
import PackageDescription

// Binary distribution of the SDK for Swift Package Manager.
//
// This manifest is a TEMPLATE: `Scripts/build-spm-release.sh` rewrites the two checksums and
// the tag in the LJMeet URL from the artifacts currently in `dist/`, then copies the JS bundle
// into `Sources/LJMeetResources/Resources/js`. Do not hand-edit those values — publish this
// directory as its own repository (or branch) and tag it with the same version.
//
// Host usage (`<spm-repo>` is the repository this directory is published as; the
// xcframework zip lives on the SDK repository's release tag):
//
//   .package(url: "https://github.com/<owner>/<spm-repo>", from: "1.0.9")
//   .target(name: "YourApp", dependencies: [
//       .product(name: "LJMeet", package: "<spm-repo>")
//   ])
//
// and in Swift `import LJMeet` (the module comes from the binary framework), or in ObjC
// `#import <LJMeet/LJMeet-Swift.h>`.
let package = Package(
    name: "LJMeet",
    defaultLocalization: "en",
    platforms: [.iOS("15.0")],
    products: [
        // One product, three targets: the prebuilt static framework, the WebRTC binary it was
        // compiled against (dynamic, SwiftPM embeds and signs it), and the JS resources.
        .library(name: "LJMeet", targets: ["LJMeetBinary", "WebRTC", "LJMeetResources"])
    ],
    targets: [
        // `dist/LJMeet.xcframework`, attached to the release tag by build-spm-release.sh.
        .binaryTarget(
            name: "LJMeetBinary",
            url: "https://github.com/driverZhan/Jitsi-meet-swift/releases/download/1.0.9/LJMeet.xcframework.zip",
            checksum: "a228b7ec99fc42f185278212b2fa2a46189b7718f07b7d958393786df171d153"
        ),

        // The exact libwebrtc build the framework was compiled against (Jitsi official M155).
        // Same binary the CocoaPods path pulls in through the JitsiWebRTC pod.
        .binaryTarget(
            name: "WebRTC",
            url: "https://github.com/jitsi/webrtc/releases/download/v155.0.1/WebRTC.xcframework.zip",
            checksum: "5189cc5864d917400174f5bcee3a62f27c55524a28bccec783575d5efbda2ae5"
        ),

        // Carries the JS runtime bundle. SwiftPM names it "<package>_<target>.bundle" —
        // `LJMeet_LJMeetResources.bundle` — which is exactly one of the names the framework
        // probes at runtime (Sources/JitsiJSRuntime/ResourceBundleLocator.swift), so no
        // manual "Copy Bundle Resources" step is needed.
        .target(
            name: "LJMeetResources",
            resources: [.copy("Resources/js")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
