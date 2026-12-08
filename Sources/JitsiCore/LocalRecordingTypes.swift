import CoreGraphics
import Foundation

/// How a source frame is fitted into its assigned rectangle on the recording canvas.
public enum RecordingContentMode: String, Sendable, Equatable {
    /// Keep the aspect ratio and letterbox the leftover space.
    case fit
    /// Fill the rectangle and crop the overflow.
    case fill
}

/// Where one video track goes in the recording canvas.
///
/// `frame` is normalized to the canvas: (0, 0) is top-left, (1, 1) bottom-right. Normalized
/// coordinates let the product feed the same layout it uses for its own view regardless of
/// the recording resolution.
public struct RecordingTile: Sendable, Equatable {
    public let trackID: TrackID
    public let frame: CGRect
    /// Higher values are drawn last, so they appear on top.
    public let zOrder: Int
    public let rotation: VideoRotation
    public let contentMode: RecordingContentMode

    public init(
        trackID: TrackID,
        frame: CGRect,
        zOrder: Int = 0,
        rotation: VideoRotation = .none,
        contentMode: RecordingContentMode = .fit
    ) {
        self.trackID = trackID
        self.frame = frame
        self.zOrder = zOrder
        self.rotation = rotation
        self.contentMode = contentMode
    }
}

/// Records the microphone and the mixed remote audio into the file's AAC track.
///
/// This needs the injected `RTCAudioDevice` (`SDKConfig.useCustomAudioDevice`): without it
/// the SDK has no PCM to tap, and `LocalVideoRecorder.start()` fails with
/// `LocalRecordingError.audioTapUnavailable` instead of writing a silent track.
public struct AudioRecordingOptions: Sendable, Equatable {
    public init() {}
}

public struct LocalRecordingConfiguration: Sendable {
    public enum VideoCodec: String, Sendable {
        case h264
        case hevc
    }

    public let outputURL: URL
    /// Pixel size of the composited video, e.g. 1280x720.
    public let canvasSize: CGSize
    /// The preset `frameRate`, `videoBitrate` and `codec` were derived from.
    public let quality: RecordingQuality
    public let frameRate: Int
    public let videoBitrate: Int
    public let codec: VideoCodec
    /// Non-nil records a single AAC track mixing the microphone and the remote audio.
    public let audio: AudioRecordingOptions?
    /// Writes a movie fragment every N seconds so an interrupted recording keeps a readable
    /// index instead of a bare `mdat`. Default 2, which matches the `frameRate * 2` keyframe
    /// interval the writer already asks for, so no extra sync samples are forced. `0` restores
    /// the old single-`moov` `.mp4` behaviour (a crash leaves an unplayable file); a positive
    /// value writes `.mov`, because fragmented MP4 is not reliable in `AVAssetWriter`. A
    /// fragmented recording is written under its final name while it runs, so a force-quit
    /// leaves a file the system can open. See
    /// `RecordingFileNaming.fileExtension(forFragmentInterval:)` and
    /// `RecordingFileNaming.writingURL(_:fragmentInterval:)`.
    public let fragmentInterval: TimeInterval
    /// Free-space policy: when `start()` refuses and when the recorder stops itself. Defaults
    /// to `RecordingStorageLimits.standard` (200 MB / four minutes to start,
    /// 100 MB / 30 seconds to keep running).
    public let storageLimits: RecordingStorageLimits
    /// Append the session to `outputURL` instead of overwriting it.
    ///
    /// `outputURL` is then used verbatim (no `.mov` / `.mp4` rewriting: the host named the
    /// file) and, when that file already holds footage, the session is recorded next to it and
    /// merged onto its end when it stops. The existing movie is never touched until the merge
    /// succeeded, so a crash loses only the new footage. If the file is missing or empty the
    /// recording writes it directly, exactly like a fresh recording. Default false: every
    /// recording starts a new file, which is what the façade's timestamped names rely on.
    public let appendsToExistingFile: Bool

    /// `quality` fills in `frameRate`, `videoBitrate` and `codec`; pass any of them to override
    /// that part of the preset (e.g. `.fidelity` timing with a lower bitrate for a long talk).
    public init(
        outputURL: URL,
        canvasSize: CGSize = CGSize(width: 1280, height: 720),
        quality: RecordingQuality = .balanced,
        frameRate: Int? = nil,
        videoBitrate: Int? = nil,
        codec: VideoCodec? = nil,
        audio: AudioRecordingOptions? = nil,
        fragmentInterval: TimeInterval = 2,
        storageLimits: RecordingStorageLimits = .standard,
        appendsToExistingFile: Bool = false
    ) {
        self.outputURL = outputURL
        self.canvasSize = canvasSize
        self.quality = quality
        self.frameRate = frameRate ?? quality.frameRate
        self.videoBitrate = videoBitrate ?? quality.videoBitrate
        self.codec = codec ?? quality.codec
        self.audio = audio
        self.fragmentInterval = fragmentInterval
        self.storageLimits = storageLimits
        self.appendsToExistingFile = appendsToExistingFile
    }
}

/// Presets for recorded video: codec, frame rate and bitrate in one choice.
///
/// Frame rate is a cap, not a size knob — the average bitrate is what drives the file size.
/// `.balanced` and `.efficiency` aim at 3.5 Mbps, which the measured screen capture already
/// used (~2.1 Mbps of actual content), so they look the same as `.fidelity` while writing
/// roughly half as much. `.efficiency` needs HEVC; the recorders fall back to H.264 when the
/// device cannot encode it. Every configuration defaults to `.balanced`.
public enum RecordingQuality: String, Sendable, Equatable, CaseIterable {
    /// H.264, 6 Mbps, 24 fps. The historical screen-recording setting: largest files, plays
    /// everywhere.
    case fidelity
    /// H.264 High profile with B frames, 3.5 Mbps, 15 fps. The default: half the bytes of
    /// `.fidelity` at roughly the same watched quality.
    case balanced
    /// HEVC, 3.5 Mbps, 15 fps. Same bitrate as `.balanced` with more headroom for text and
    /// motion; falls back to `.balanced`'s encoder settings where HEVC is unavailable.
    case efficiency

    public var codec: LocalRecordingConfiguration.VideoCodec {
        switch self {
        case .fidelity, .balanced: return .h264
        case .efficiency: return .hevc
        }
    }

    /// Frames per second the recorder throttles to.
    public var frameRate: Int {
        switch self {
        case .fidelity: return 24
        case .balanced, .efficiency: return 15
        }
    }

    /// Target average bitrate of the video track, in bits per second.
    public var videoBitrate: Int {
        switch self {
        case .fidelity: return 6_000_000
        case .balanced, .efficiency: return 3_500_000
        }
    }

    public var summary: String {
        switch self {
        case .fidelity: return "H.264 6 Mbps @24 fps"
        case .balanced: return "H.264 High 3.5 Mbps @15 fps"
        case .efficiency: return "HEVC 3.5 Mbps @15 fps"
        }
    }
}

public enum LocalRecordingError: Error, Sendable, Equatable {
    case alreadyRecording
    case notRecording
    case engineNotInstalled
    case invalidCanvasSize
    case invalidFrameRate
    case writerFailed(String)
    /// Audio was requested but no injected audio device is available, or another recorder
    /// already holds its tap.
    case audioTapUnavailable
    /// ReplayKit refused to start (simulator, MDM, or capture blocked).
    case screenCaptureUnavailable
    /// The configured output directory could not be created or written to.
    case outputUnavailable(String)
    /// Free space was below the start threshold, so the recording never started.
    case insufficientStorage(available: Int64, required: Int64)
    /// Free space fell below the running threshold, so the recorder stopped itself. The
    /// finalized file (if any) is reported alongside this error.
    case storageLow(available: Int64)
}

extension LocalRecordingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A local recording is already running."
        case .notRecording:
            return "No local recording is running."
        case .engineNotInstalled:
            return "The meeting engine is not installed."
        case .invalidCanvasSize:
            return "The recording canvas size must be greater than zero."
        case .invalidFrameRate:
            return "The recording frame rate must be greater than zero."
        case .writerFailed(let message):
            return message
        case .audioTapUnavailable:
            return "Audio recording needs the custom audio device (SDKConfig.useCustomAudioDevice)."
        case .screenCaptureUnavailable:
            return "Screen recording is not available on this device."
        case .outputUnavailable(let message):
            return "The recording directory is not writable: \(message)"
        case .insufficientStorage(let available, let required):
            let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            let need = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            return "Not enough free space to record: \(need) required, \(free) available."
        case .storageLow(let available):
            let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            return "Recording stopped because free space dropped to \(free)."
        }
    }
}

public enum LocalRecordingState: String, Sendable, Equatable {
    case idle
    case recording
    case finishing
}
