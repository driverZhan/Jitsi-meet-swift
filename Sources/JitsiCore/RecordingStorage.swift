import Foundation

/// Free-space policy shared by `LocalVideoRecorder` and `ScreenRecorder`.
///
/// Both thresholds combine an absolute floor with a footage-based estimate, taking the larger
/// of the two:
///
/// * `startRequirement` — refuse to start when the volume cannot hold
///   `max(minimumStartBytes, bitrate × startHeadroomSeconds)`.
/// * `lowWaterMark` — stop (gracefully, finishing the movie) when free space drops below
///   `max(minimumLowWaterBytes, bitrate × lowWaterHeadroomSeconds)`.
///
/// Set both headroom seconds to `0` for flat byte thresholds that ignore the bitrate; set a
/// floor to `0` to switch that check off (start / keep running regardless of free space).
public struct RecordingStorageLimits: Sendable, Equatable {
    /// Absolute floor for starting a recording, whatever the bitrate.
    public var minimumStartBytes: Int64
    /// Absolute floor for keeping a recording running.
    public var minimumLowWaterBytes: Int64
    /// Footage (seconds) the start check insists on up front. `0` disables bitrate scaling.
    public var startHeadroomSeconds: Int64
    /// Footage (seconds) the low-water mark leaves room for. `0` disables bitrate scaling.
    public var lowWaterHeadroomSeconds: Int64

    public init(
        minimumStartBytes: Int64 = 200 * 1024 * 1024,
        minimumLowWaterBytes: Int64 = 100 * 1024 * 1024,
        startHeadroomSeconds: Int64 = 240,
        lowWaterHeadroomSeconds: Int64 = 30
    ) {
        self.minimumStartBytes = max(0, minimumStartBytes)
        self.minimumLowWaterBytes = max(0, minimumLowWaterBytes)
        self.startHeadroomSeconds = max(0, startHeadroomSeconds)
        self.lowWaterHeadroomSeconds = max(0, lowWaterHeadroomSeconds)
    }

    /// The defaults: 200 MB / four minutes to start, 100 MB / 30 seconds to keep running.
    public static let standard = RecordingStorageLimits()

    /// Space a new recording needs before it is allowed to start.
    public func startRequirement(videoBitrate: Int) -> Int64 {
        max(minimumStartBytes, bytesPerSecond(videoBitrate) * startHeadroomSeconds)
    }

    /// Space below which a running recorder stops itself.
    public func lowWaterMark(videoBitrate: Int) -> Int64 {
        max(minimumLowWaterBytes, bytesPerSecond(videoBitrate) * lowWaterHeadroomSeconds)
    }

    private func bytesPerSecond(_ videoBitrate: Int) -> Int64 {
        max(0, Int64(videoBitrate)) / 8
    }
}

/// Disk I/O behind the free-space policy: what the volume actually reports, and the throwing
/// check the recorders run before touching a file.
public enum RecordingStorage {
    /// Space the volume behind `url` reports for important writes, or nil when it cannot be
    /// determined (the directory does not exist yet and neither does any parent).
    ///
    /// `volumeAvailableCapacityForImportantUsage` is the number iOS actually gives an app
    /// when it needs room; `volumeAvailableCapacity` under-reports on purgeable volumes and
    /// would reject recordings that could have run fine.
    public static func availableBytes(at url: URL) -> Int64? {
        var directory = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        let manager = FileManager.default
        while !manager.fileExists(atPath: directory.path) {
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return nil }
            directory = parent
        }
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Throws `LocalRecordingError.insufficientStorage` when `url`'s volume cannot hold a
    /// recording under `limits`. Unknown capacity (see `availableBytes(at:)`) is treated as
    /// "enough": the recorder must not refuse to run because a path is odd.
    public static func requireSpaceToStart(
        videoBitrate: Int,
        at url: URL,
        limits: RecordingStorageLimits = .standard
    ) throws {
        guard let available = availableBytes(at: url) else { return }
        let required = limits.startRequirement(videoBitrate: videoBitrate)
        guard available >= required else {
            throw LocalRecordingError.insufficientStorage(available: available, required: required)
        }
    }
}
