import AVFoundation
import JitsiCore
import VideoToolbox

/// Video encoder settings shared by both recorders.
///
/// Two things are spelled out instead of left to `AVAssetWriter`'s per-resolution defaults:
/// the High profile and B frames. Together they buy roughly 10–20% at the same quality, which
/// is what makes `.balanced` (3.5 Mbps) look like the old 6 Mbps capture. HEVC gets the same
/// treatment, and falls back to H.264 where the device cannot encode it.
enum RecordingVideoSettings {
    /// Output settings for one video input. Call `applyingFallback(_:writer:log:)` before
    /// using them, so an unsupported HEVC size degrades instead of failing the recording.
    static func make(
        codec: LocalRecordingConfiguration.VideoCodec,
        width: Int,
        height: Int,
        videoBitrate: Int,
        frameRate: Int
    ) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: videoBitrate,
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoMaxKeyFrameIntervalKey: max(1, frameRate) * 2,
            // B frames: better compression at the same quality. Recording is a file, not a
            // call, so the encoder's reordering delay costs nothing.
            AVVideoAllowFrameReorderingKey: true,
        ]
        let avCodec: AVVideoCodecType
        switch codec {
        case .h264:
            avCodec = .h264
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        case .hevc:
            avCodec = .hevc
            // AVFoundation has no HEVC profile-level constant on iOS; the value comes from
            // VideoToolbox (see `AVVideoSettings.h`).
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        }
        return [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    /// Downgrades HEVC to H.264 when the writer rejects the settings — no hardware encoder for
    /// that pixel size, simulator, or an OS build without HEVC. `log` is called only when the
    /// settings actually changed.
    static func applyingFallback(
        _ settings: [String: Any],
        writer: AVAssetWriter,
        log: (String) -> Void
    ) -> [String: Any] {
        applyingFallback(
            settings,
            canApply: { writer.canApply(outputSettings: $0, forMediaType: .video) },
            log: log
        )
    }

    /// The testable core of `applyingFallback`: `canApply` is the writer's answer, injected so
    /// the downgrade can be exercised on a host that does accept HEVC.
    static func applyingFallback(
        _ settings: [String: Any],
        canApply: ([String: Any]) -> Bool,
        log: (String) -> Void
    ) -> [String: Any] {
        guard let codec = settings[AVVideoCodecKey] as? AVVideoCodecType, codec == .hevc,
              !canApply(settings) else {
            return settings
        }

        var h264 = settings
        h264[AVVideoCodecKey] = AVVideoCodecType.h264
        var compression = (settings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
        compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        h264[AVVideoCompressionPropertiesKey] = compression
        log("HEVC is not available for this video size; falling back to H.264")
        return h264
    }

    /// The codec the settings actually ended up with, for logging.
    static func codecName(_ settings: [String: Any]) -> String {
        (settings[AVVideoCodecKey] as? AVVideoCodecType)?.rawValue ?? "unknown"
    }
}
