import Foundation

/// Locates the `js` folder shipped by `JitsiJSRuntime`.
///
/// SwiftPM's generated `Bundle.module` accessor hard-codes the bundle name it was compiled
/// with, and that name depends on how the SDK is distributed:
///
///   * source package (`swift build`, Xcode "Add Package Dependency")
///       → `JitsiMeetSDK_JitsiJSRuntime.bundle`
///   * merged xcframework (`dist/LJMeet.xcframework`, CocoaPods `LJMeet`, manual copy)
///       → `LJMeet_LJMeet.bundle`
///   * binary SwiftPM package (`spm/`, resource target `LJMeetResources`)
///       → `LJMeet_LJMeetResources.bundle`
///
/// `Bundle.module` also calls `fatalError` when the name does not match, turning a packaging
/// mistake into a crash before the engine can report `jsRuntimeUnavailable`. Probing the app
/// and test bundles for each known name keeps all of those paths working and lets the caller
/// surface an ordinary error instead.
enum JitsiResourceBundle {
    /// Bundle names, binary distributions first (they are what most hosts ship).
    private static let bundleNames = [
        "LJMeet_LJMeetResources",
        "LJMeet_LJMeet",
        "JitsiMeetSDK_JitsiJSRuntime"
    ]

    /// Returns the `js` folder inside the first resource bundle that has one.
    static func jsFolder() -> URL? {
        for directory in searchDirectories {
            for name in bundleNames {
                let bundleURL = directory.appendingPathComponent("\(name).bundle")
                guard let bundle = Bundle(url: bundleURL) else { continue }
                if let folder = bundle.url(forResource: "js", withExtension: nil) {
                    return folder
                }
                if let folder = bundle.resourceURL?.appendingPathComponent("js"),
                   FileManager.default.fileExists(atPath: folder.path) {
                    return folder
                }
            }
        }
        return nil
    }

    /// Resource directories worth probing: the host app's, and the test bundle's own plus its
    /// parent directory, because `swift test` keeps product bundles next to the `.xctest`.
    private static var searchDirectories: [URL] {
        let anchor = Bundle(for: BundleFinder.self)
        var directories: [URL] = []
        for bundle in [Bundle.main, anchor] {
            if let resources = bundle.resourceURL { directories.append(resources) }
            directories.append(bundle.bundleURL)
            directories.append(bundle.bundleURL.deletingLastPathComponent())
        }
        var seen = Set<String>()
        return directories.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private final class BundleFinder {}
}
