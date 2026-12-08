#if canImport(ReplayKit)
import AVFoundation
import CoreMedia
import Foundation
import JitsiCore
import os
import ReplayKit
import UIKit

/// What the screen recorder writes.
public struct ScreenRecordingConfiguration: Sendable {
    public var outputURL: URL
    /// The preset `frameRate`, `videoBitrate` and `codec` were derived from.
    public var quality: RecordingQuality
    /// Video is throttled to this rate; ReplayKit delivers display-rate buffers.
    public var frameRate: Int
    public var videoBitrate: Int
    /// H.264 plays everywhere; HEVC writes less for the same look but needs an A9 or newer
    /// device. `.efficiency` asks for HEVC, and the recorder falls back to H.264 when the
    /// writer rejects it — so read `RecordingVideoSettings.codecName` off the writer, not this
    /// property, to know what the file actually is.
    public var codec: LocalRecordingConfiguration.VideoCodec
    /// Non-nil mixes the microphone and the remote playout from the injected audio device.
    public var audio: AudioRecordingOptions?
    /// Movie-fragment interval in seconds, `0` disables fragmented writing. See
    /// `LocalRecordingConfiguration.fragmentInterval`.
    public var fragmentInterval: TimeInterval
    /// Free-space policy: when `start()` refuses and when the recorder stops itself. See
    /// `RecordingStorageLimits`.
    public var storageLimits: RecordingStorageLimits
    /// Append this session to `outputURL` instead of overwriting it; see
    /// `LocalRecordingConfiguration.appendsToExistingFile`.
    public var appendsToExistingFile: Bool

    /// `quality` fills in `frameRate`, `videoBitrate` and `codec`; pass any of them to override
    /// that part of the preset.
    public init(
        outputURL: URL,
        quality: RecordingQuality = .balanced,
        frameRate: Int? = nil,
        videoBitrate: Int? = nil,
        codec: LocalRecordingConfiguration.VideoCodec? = nil,
        audio: AudioRecordingOptions? = nil,
        fragmentInterval: TimeInterval = 2,
        storageLimits: RecordingStorageLimits = .standard,
        appendsToExistingFile: Bool = false
    ) {
        self.outputURL = outputURL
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

/// WYSIWYG recording: ReplayKit captures what the app shows, the injected audio device supplies
/// the audio, and both go into one MP4 in a single pass.
///
/// The video writer is created lazily from the first captured frame because ReplayKit only
/// reveals the screen dimensions on the first buffer (and they change with rotation). Frames
/// are retimed onto a session-local timeline anchored at `start()`; audio shares that anchor,
/// so lip sync does not need a calibration step.
public final class ScreenRecorder {
    private static let log = Logger(subsystem: "org.jitsi.sdk", category: "screen-recording")

    public let configuration: ScreenRecordingConfiguration

    private let videoQueue = DispatchQueue(label: "org.jitsi.sdk.screen-recording.video")
    private let ciContext = CIContext()

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioWriter: RecordingAudioWriter?
    private var audioSource: (any AudioTapSource)?
    /// Counts video frames to the next `pcmTap` health check (roughly one per second).
    private var audioTapCheckdown = 0

    private var canvasSize: CGSize = .zero
    private var anchorHostTime: UInt64 = 0
    private var lastVideoOffset: Double = -.infinity
    private var lastVideoPTS: CMTime = .invalid
    /// Frames the writer actually accepted. A file with zero appended frames finishes as an
    /// empty MP4, so `stop()` turns that into an error instead of reporting success.
    private var appendedVideoFrames = 0
    private var lastAppendError: String?
    private var finishing = false
    private var captureStarted = false
    private var hasFinishedFile = false
    /// Resolved by `start()`: where the writer writes and whether the session is merged onto an
    /// existing movie when it stops.
    private var output: RecordingSessionOutput?

    /// Fires once when the recorder stops itself — free space crossed the low-water mark or
    /// the writer failed. `url` is non-nil when a playable file was finalized; `error` says
    /// why it stopped. A host that calls `stop()` receives the same outcome from that call.
    public var onInterruption: (@MainActor (URL?, LocalRecordingError) -> Void)?

    private var interruptionTask: Task<Void, Never>?
    private var interruptionOutcome: (URL?, LocalRecordingError)?
    /// Set on `videoQueue` so a failing append storms into one interruption, not one per frame.
    private var interruptionRequested = false
    private var lastStorageCheck = Date.distantPast

    /// The file the recorder writes. The container decides the extension, so an `.mp4` name
    /// passed in becomes `.mov` while fragmented writing is on; `stop()` returns this URL.
    /// An appending session keeps `configuration.outputURL` verbatim, because that is the file
    /// the host named and the one its earlier footage lives in.
    private var outputURL: URL {
        configuration.appendsToExistingFile
            ? configuration.outputURL
            : RecordingFileNaming.outputURL(
                configuration.outputURL,
                fragmentInterval: configuration.fragmentInterval
            )
    }

    /// The URL the writer creates. Equal to `outputURL` for a normal recording (or its `.part`
    /// for the single-`moov` container); an appending session with existing footage writes
    /// beside the destination and merges at the end.
    private var workingURL: URL {
        output?.working
            ?? RecordingFileNaming.writingURL(
                outputURL,
                fragmentInterval: configuration.fragmentInterval
            )
    }

    /// The file this recording is written to — the same URL `stop()` reports. Known from
    /// `start()` on, so a host can name the pending file before it is finished (for a
    /// non-fragmented recording the writer is still at `….mp4.part` until `stop()`).
    public var fileURL: URL {
        outputURL
    }

    public init(configuration: ScreenRecordingConfiguration) {
        self.configuration = configuration
    }

    public var isRecording: Bool { captureStarted && !finishing }

    // MARK: - Lifecycle

    @MainActor
    public func start() async throws {
        guard !captureStarted else { throw LocalRecordingError.alreadyRecording }
        guard configuration.frameRate > 0 else { throw LocalRecordingError.invalidFrameRate }
        try prepareOutputDirectory()
        try RecordingStorage.requireSpaceToStart(
            videoBitrate: configuration.videoBitrate,
            at: outputURL,
            limits: configuration.storageLimits
        )
        // Resolved before the first frame: an appending session with existing footage must not
        // touch the host's movie, so it records beside it instead.
        output = RecordingSessionOutput.resolve(
            outputURL: configuration.outputURL,
            fragmentInterval: configuration.fragmentInterval,
            appending: configuration.appendsToExistingFile
        )
        interruptionOutcome = nil
        interruptionRequested = false
        lastStorageCheck = .distantPast

        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            throw LocalRecordingError.screenCaptureUnavailable
        }
        // We already have the mixed PCM from the audio device; letting ReplayKit add its own
        // microphone/app-audio track would double the audio.
        recorder.isMicrophoneEnabled = false
        recorder.isCameraEnabled = false

        anchorHostTime = HostClock.now
        lastVideoOffset = -.infinity
        lastVideoPTS = .invalid
        finishing = false
        captureStarted = true

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                recorder.startCapture { [weak self] sampleBuffer, type, error in
                    guard let self else { return }
                    if let error {
                        Self.log.error("capture buffer error: \(String(describing: error), privacy: .public)")
                        return
                    }
                    guard type == .video else { return }
                    self.videoQueue.async { self.appendVideo(sampleBuffer) }
                } completionHandler: { error in
                    if let error {
                        continuation.resume(throwing: LocalRecordingError.writerFailed(
                            "screen capture failed: \(error.localizedDescription)"))
                    } else {
                        continuation.resume()
                    }
                }
            }
        } catch {
            captureStarted = false
            throw error
        }
        Self.log.notice("screen recording started (\(self.configuration.quality.summary, privacy: .public))")
    }

    @MainActor
    public func stop() async throws -> URL {
        if let interruptionTask {
            await interruptionTask.value
            self.interruptionTask = nil
            if let (url, error) = interruptionOutcome {
                interruptionOutcome = nil
                guard let url else { throw error }
                return url
            }
        }
        guard captureStarted else { throw LocalRecordingError.notRecording }
        finishing = true

        await stopCapture()

        var failure: Error?
        var frames = 0
        var appendError: String?
        videoQueue.sync {
            detachAudioTap()
            audioWriter?.finish()
            videoInput?.markAsFinished()
            if writer == nil {
                failure = LocalRecordingError.writerFailed("no video frame was captured")
            }
            frames = appendedVideoFrames
            appendError = lastAppendError
        }
        if let failure {
            captureStarted = false
            throw failure
        }

        await finishWritingIfNeeded()
        captureStarted = false
        if let writer, writer.status == .failed {
            output = nil
            throw LocalRecordingError.writerFailed(
                writer.error?.localizedDescription ?? "the screen writer failed")
        }
        guard frames > 0 else {
            output = nil
            throw LocalRecordingError.writerFailed(
                appendError ?? "no video frame was written")
        }
        // A single-`moov` movie has its index on disk only now, so its final name is published
        // at the very end and a crash leaves a `.part` that
        // `RecordingFileNaming.recoverablePartials` reports. Fragmented output is already under
        // its final `.mov` name, so this is a no-op there. An appending session merges its
        // segment onto the host's movie here.
        try await finalizeWrittenFile()
        output = nil
        return outputURL
    }

    @MainActor
    public func cancel() {
        guard captureStarted else { return }
        finishing = true
        Task { await stopCapture() }
        videoQueue.sync {
            detachAudioTap()
            audioWriter?.cancel()
            writer?.cancelWriting()
        }
        writer = nil
        videoInput = nil
        adaptor = nil
        audioWriter = nil
        captureStarted = false
        interruptionTask?.cancel()
        interruptionTask = nil
        interruptionOutcome = nil
        removeOwnFiles()
        output = nil
    }

    // MARK: - Automatic stop

    /// Stops from inside the recorder: free space crossed the low-water mark or the writer
    /// failed. Runs the same finalization as `stop()` and reports through `onInterruption`.
    @MainActor
    func interrupt(_ reason: LocalRecordingError) {
        guard captureStarted, !finishing, interruptionTask == nil else { return }
        finishing = true
        interruptionTask = Task { @MainActor [weak self] in
            await self?.finishForInterruption(reason)
        }
    }

    /// Called on `videoQueue`; one request per recording, not one per failed frame.
    private func interruptFromVideoQueue(_ reason: LocalRecordingError) {
        guard !interruptionRequested else { return }
        interruptionRequested = true
        Task { @MainActor [weak self] in self?.interrupt(reason) }
    }

    /// Space is checked once a second off the frame callback, so a full volume ends in a
    /// finished file instead of a stream of failed appends.
    private func checkStorageFromVideoQueue() {
        guard !interruptionRequested else { return }
        let now = Date()
        guard now.timeIntervalSince(lastStorageCheck) >= 1 else { return }
        lastStorageCheck = now
        let lowWater = configuration.storageLimits.lowWaterMark(videoBitrate: configuration.videoBitrate)
        guard let available = RecordingStorage.availableBytes(at: outputURL), available < lowWater
        else { return }
        interruptFromVideoQueue(.storageLow(available: available))
    }

    @MainActor
    private func finishForInterruption(_ reason: LocalRecordingError) async {
        await stopCapture()
        var frames = 0
        videoQueue.sync {
            detachAudioTap()
            audioWriter?.finish()
            videoInput?.markAsFinished()
            frames = appendedVideoFrames
        }
        await finishWritingIfNeeded()
        // `cancel()` may have run while the writer was closing; then nothing is published.
        let stillWanted = captureStarted
        captureStarted = false

        var failure = reason
        var finalURL: URL?
        if let writer, writer.status == .failed {
            failure = .writerFailed(writer.error?.localizedDescription ?? "the screen writer failed")
        } else if stillWanted, frames > 0 {
            do {
                try await finalizeWrittenFile()
                finalURL = outputURL
            } catch {
                failure = .writerFailed(error.localizedDescription)
            }
        }
        guard stillWanted else { return }
        output = nil
        interruptionOutcome = (finalURL, failure)
        let handler = onInterruption
        onInterruption = nil
        handler?(finalURL, failure)
    }

    // MARK: - Output file

    /// The configured directory may be brand new (per-meeting folder); failing here must be a
    /// recording error, not an `AVAssetWriter` throw from a background callback.
    private func prepareOutputDirectory() throws {
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw LocalRecordingError.outputUnavailable(error.localizedDescription)
        }
    }

    /// Removes the partial output of this session. An appending session only owns its segment;
    /// the destination holds the footage that was there before it started and stays untouched.
    private func removeOwnFiles() {
        if let output {
            output.removeWrittenFiles()
        } else {
            let manager = FileManager.default
            try? manager.removeItem(at: outputURL)
            try? manager.removeItem(at: RecordingFileNaming.partialURL(for: outputURL))
        }
    }

    /// Publishes the movie under its final name. Fragmented output already lives there (its
    /// index is on disk, and `.part` would be unopenable to `AVFoundation`); a single-`moov`
    /// movie is renamed from `.part` once `finishWriting` succeeded. A failed `finishWriting`
    /// keeps the `.part` on purpose — it is the salvageable artifact of a broken recording.
    /// An appending session concatenates its segment onto the destination and drops the
    /// segment; the destination is replaced only after the merged movie is complete.
    private func finalizeWrittenFile() async throws {
        let manager = FileManager.default
        if let output, output.merging {
            guard manager.fileExists(atPath: output.working.path) else {
                throw LocalRecordingError.writerFailed("no file was written")
            }
            try await RecordingFileAppender.merge(
                existing: output.destination,
                segment: output.working,
                into: output.destination
            )
            try? manager.removeItem(at: output.working)
            return
        }
        guard configuration.fragmentInterval > 0 else {
            let partial = RecordingFileNaming.partialURL(for: outputURL)
            guard manager.fileExists(atPath: partial.path) else {
                throw LocalRecordingError.writerFailed("no file was written")
            }
            try? manager.removeItem(at: outputURL)
            do {
                try manager.moveItem(at: partial, to: outputURL)
            } catch {
                throw LocalRecordingError.writerFailed(
                    "cannot finalize the recording: \(error.localizedDescription)")
            }
            return
        }
        guard manager.fileExists(atPath: outputURL.path) else {
            throw LocalRecordingError.writerFailed("no file was written")
        }
    }

    // MARK: - Capture

    private func stopCapture() async {
        let recorder = RPScreenRecorder.shared()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            recorder.stopCapture { error in
                if let error {
                    Self.log.error("stopCapture: \(String(describing: error), privacy: .public)")
                }
                continuation.resume()
            }
        }
    }

    private func finishWritingIfNeeded() async {
        guard let writer, !hasFinishedFile else { return }
        hasFinishedFile = true
        await writer.finishWriting()
        if writer.status == .failed {
            Self.log.error("screen recording failed: \(writer.error?.localizedDescription ?? "unknown", privacy: .public)")
        }
    }

    private func detachAudioTap() {
        guard let audioWriter, let audioSource, audioSource.pcmTap === audioWriter else { return }
        audioSource.pcmTap = nil
    }

    /// The audio device drops its tap whenever its unit restarts (ReplayKit's capture start
    /// and interruptions both do that), and the rest of the call has no PCM afterwards unless
    /// the recorder puts itself back. Cheap enough to run off the video callback.
    private func reattachAudioTapIfNeeded() {
        guard let audioWriter, let audioSource, !finishing else { return }
        guard audioSource.pcmTap !== audioWriter else { return }
        audioSource.pcmTap = audioWriter
        NSLog("[screen] audio tap reattached")
        Self.log.notice("screen recording tap reattached after an audio device restart")
    }

    // MARK: - Video

    private func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard !finishing, let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let sourceSize = CGSize(
            width: CVPixelBufferGetWidth(imageBuffer),
            height: CVPixelBufferGetHeight(imageBuffer)
        )
        guard sourceSize.width > 0, sourceSize.height > 0 else { return }

        if writer == nil {
            do {
                try makeWriter(size: sourceSize)
            } catch {
                Self.log.error("writer setup failed: \(String(describing: error), privacy: .public)")
                interruptFromVideoQueue(.writerFailed(
                    "the screen writer could not start: \(error.localizedDescription)"))
                return
            }
        }

        let offset = videoOffset(for: sampleBuffer)
        guard offset >= lastVideoOffset + (1.0 / Double(configuration.frameRate)) * 0.9 else {
            return // throttle to the configured frame rate
        }
        let pts = CMTime(value: Int64(offset * 1_000_000_000), timescale: 1_000_000_000)
        // `CMTimeCompare` treats `.invalid` as NaN, so it cannot be used to seed the first
        // frame; compare only once a real timestamp is on record.
        if lastVideoPTS.isValid, pts <= lastVideoPTS { return }
        if !lastVideoPTS.isValid {
            NSLog("[screen] first frame offset=%.3f size=%dx%d", offset,
                  Int(sourceSize.width), Int(sourceSize.height))
        }
        lastVideoOffset = offset
        lastVideoPTS = pts

        if audioWriter != nil {
            audioTapCheckdown -= 1
            if audioTapCheckdown <= 0 {
                audioTapCheckdown = 15
                reattachAudioTapIfNeeded()
            }
        }

        guard let videoInput, videoInput.isReadyForMoreMediaData else { return }
        if sourceSize == canvasSize {
            // Fast path: retime the captured buffer and append it without touching pixels.
            if let retimed = Self.retimed(sampleBuffer, pts: pts, frameRate: configuration.frameRate) {
                if videoInput.append(retimed) {
                    appendedVideoFrames += 1
                    checkStorageFromVideoQueue()
                } else {
                    lastAppendError = writer?.error?.localizedDescription ?? "append returned false"
                    Self.log.error("screen append failed: \(self.lastAppendError ?? "", privacy: .public)")
                    NSLog("[screen] append failed: %@", lastAppendError ?? "")
                    interruptFromVideoQueue(.writerFailed(lastAppendError!))
                }
            } else {
                lastAppendError = "retiming the captured buffer failed"
                NSLog("[screen] retime failed at pts %f", offset)
            }
        } else {
            // Rotation changes the buffer size and the writer size is fixed; letterbox instead
            // of dropping the rest of the recording.
            if appendLetterboxed(imageBuffer, sourceSize: sourceSize, pts: pts) {
                appendedVideoFrames += 1
                checkStorageFromVideoQueue()
            } else {
                lastAppendError = writer?.error?.localizedDescription ?? "letterbox append failed"
                NSLog("[screen] letterbox append failed: %@", lastAppendError ?? "")
                interruptFromVideoQueue(.writerFailed(lastAppendError!))
            }
        }
    }

    private func appendLetterboxed(
        _ imageBuffer: CVPixelBuffer,
        sourceSize: CGSize,
        pts: CMTime
    ) -> Bool {
        guard let adaptor, let pool = adaptor.pixelBufferPool else { return false }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination) == kCVReturnSuccess,
              let destination else { return false }

        let scale = min(canvasSize.width / sourceSize.width, canvasSize.height / sourceSize.height)
        let image = CIImage(cvPixelBuffer: imageBuffer)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let x = (canvasSize.width - image.extent.width) / 2
        let y = (canvasSize.height - image.extent.height) / 2
        ciContext.render(
            image.transformed(by: CGAffineTransform(translationX: x, y: y)),
            to: destination,
            bounds: CGRect(origin: .zero, size: canvasSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return adaptor.append(destination, withPresentationTime: pts)
    }

    private func videoOffset(for sampleBuffer: CMSampleBuffer) -> Double {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let anchorNanos = Double(HostClock.nanos(anchorHostTime))
        let retimed = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .roundHalfAwayFromZero)
        let ptsNanos = Double(HostClock.nanos(UInt64(max(0, retimed.value))))
        if abs(ptsNanos - Double(HostClock.nanos(HostClock.now))) < 3_600 * 1_000_000_000 {
            // ReplayKit timestamps are host time already.
            return max(0, (ptsNanos - anchorNanos) / 1_000_000_000)
        }
        // Unknown domain (some OS builds): fall back to arrival time, which is within one
        // frame of the truth.
        return max(0, (Double(HostClock.nanos(HostClock.now)) - anchorNanos) / 1_000_000_000)
    }

    private func makeWriter(size: CGSize) throws {
        let width = min(4096, max(2, Int(size.width.rounded()) & ~1))
        let height = min(4096, max(2, Int(size.height.rounded()) & ~1))
        canvasSize = CGSize(width: width, height: height)

        if let output {
            output.removeWrittenFiles()
        } else {
            let manager = FileManager.default
            try? manager.removeItem(at: outputURL)
            try? manager.removeItem(at: RecordingFileNaming.partialURL(for: outputURL))
        }
        // Fragmented output only works reliably in a QuickTime container; see
        // `RecordingFileNaming.fileExtension(forFragmentInterval:)`. Fragmented writing goes
        // straight to the final `.mov` (see `RecordingFileNaming.writingURL`), so a killed
        // process leaves a file the system can open.
        let writer = try AVAssetWriter(
            url: workingURL,
            fileType: output?.fileType ?? (configuration.fragmentInterval > 0 ? .mov : .mp4)
        )
        if configuration.fragmentInterval > 0 {
            // Fragment writing keeps a readable index on disk while recording; see
            // `LocalRecordingConfiguration.fragmentInterval`.
            writer.movieFragmentInterval = CMTime(
                seconds: configuration.fragmentInterval,
                preferredTimescale: 600
            )
        }

        var settings = RecordingVideoSettings.make(
            codec: configuration.codec,
            width: width,
            height: height,
            videoBitrate: configuration.videoBitrate,
            frameRate: configuration.frameRate
        )
        settings = RecordingVideoSettings.applyingFallback(settings, writer: writer) { message in
            Self.log.notice("\(message, privacy: .public)")
            NSLog("[screen] %@", message)
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw LocalRecordingError.writerFailed("cannot add screen video input")
        }
        writer.add(input)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        // The audio input has to join the writer before `startWriting()`; AVAssetWriter refuses
        // new inputs once it is writing. The tap is only attached after the session starts.
        var recordingAudio: RecordingAudioWriter?
        var tapSource: (any AudioTapSource)?
        if configuration.audio != nil {
            if let source = AudioTapRegistry.source, source.pcmTap == nil {
                do {
                    recordingAudio = try RecordingAudioWriter(
                        writer: writer, startHostTime: anchorHostTime)
                    tapSource = source
                } catch {
                    NSLog("[screen] audio writer failed: %@", String(describing: error))
                }
            } else {
                NSLog("[screen] audio tap unavailable (source=%@, busy=%@)",
                      AudioTapRegistry.source == nil ? "nil" : "ok",
                      AudioTapRegistry.source?.pcmTap == nil ? "no" : "yes")
            }
        }

        guard writer.startWriting() else {
            throw LocalRecordingError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        self.writer = writer
        self.videoInput = input
        self.adaptor = adaptor

        if let recordingAudio, let tapSource {
            recordingAudio.start()
            tapSource.pcmTap = recordingAudio
            audioWriter = recordingAudio
            audioSource = tapSource
        }
        let codecName = RecordingVideoSettings.codecName(settings)
        NSLog("[screen] writer %dx%d codec=%@ audio=%d status=%ld", width, height,
              codecName, self.audioWriter != nil ? 1 : 0, writer.status.rawValue)
        Self.log.notice(
            "screen writer \(width)x\(height) codec=\(codecName, privacy: .public) audio=\(self.audioWriter != nil, privacy: .public)")
    }

    private static func retimed(
        _ sampleBuffer: CMSampleBuffer,
        pts: CMTime,
        frameRate: Int
    ) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(frameRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var output: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &output
        )
        return status == noErr ? output : nil
    }
}
#endif
