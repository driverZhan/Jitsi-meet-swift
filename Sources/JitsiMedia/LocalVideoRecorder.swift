import Darwin
import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import JitsiCore
import os

/// Mach host clock, the same domain as `AudioTimeStamp.mHostTime`. File-scope on purpose:
/// the audio thread reads it, so it must not inherit `@MainActor` from the recorder.
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static var now: UInt64 { mach_absolute_time() }

    static func nanos(_ hostTime: UInt64) -> UInt64 {
        hostTime &* UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    /// Inverse of `nanos`, used by tests to fabricate timestamps.
    static func hostTime(nanos: UInt64) -> UInt64 {
        nanos &* UInt64(timebase.denom) / UInt64(timebase.numer)
    }
}

/// Composites decoded frames from the media backend into one video file.
///
/// The product owns the layout: `layoutProvider` is called before every output frame and
/// returns the tracks to include with their normalized rectangles. Tracks missing from the
/// layout are not recorded; tracks that appear later get their own frame consumer on the
/// next tick.
///
/// With `LocalRecordingConfiguration.audio` set, the microphone and the remote playout are
/// mixed into one AAC track. That path needs the injected `RTCAudioDevice`
/// (`SDKConfig.useCustomAudioDevice`); without it there is no PCM to tap and `start()` throws
/// instead of silently producing a video-only file.
///
/// Screen sharing and local recording are mutually exclusive in the product (one ReplayKit
/// broadcast session at a time); this recorder does not start or stop a broadcast.
@MainActor
public final class LocalVideoRecorder {
    private static let log = Logger(subsystem: "org.jitsi.sdk", category: "local-recording")

    private let configuration: LocalRecordingConfiguration
    private let layoutProvider: @Sendable () -> [RecordingTile]

    private let frameLock = NSLock()
    private var latestFrames: [TrackID: VideoPixelFrame] = [:]

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioWriter: RecordingAudioWriter?
    private var consumerTasks: [TrackID: Task<Void, Never>] = [:]
    private var pumpTask: Task<Void, Never>?
    private var upstream: MeetingEngine?
    private let ciContext = CIContext()
    /// Shared clock for the video pump and the audio mixer.
    private var startHostTime: UInt64 = 0
    private var lastVideoPTS: CMTime = .zero
    /// Resolved by `start()`: where the writer writes and whether the session is merged onto an
    /// existing movie when it stops.
    private var output: RecordingSessionOutput?

    public private(set) var state: LocalRecordingState = .idle

    /// The file this recording is written to — the same URL `stop()` reports. Known from
    /// `start()` on, so a host can name the pending file before it is finished (a
    /// non-fragmented recording sits at `….mp4.part` until then, and an appending session's new
    /// footage sits in the destination's `.part` until the merge).
    public var fileURL: URL { outputURL }

    /// Fires once when the recorder stops itself — the disk is nearly full or the writer
    /// already failed — instead of waiting for an append to keep failing. `url` is non-nil
    /// when a playable file was finalized; `error` says why it stopped. A host that calls
    /// `stop()` itself receives the same outcome from that call and never sees this closure
    /// twice.
    public var onInterruption: (@MainActor (URL?, LocalRecordingError) -> Void)?

    private var interruptionTask: Task<Void, Never>?
    private var interruptionOutcome: (URL?, LocalRecordingError)?
    private(set) var appendedVideoFrames = 0
    private var lastStorageCheck = Date.distantPast

    /// The file the recorder writes. The container decides the extension, so an `.mp4` name
    /// passed in becomes `.mov` while fragmented writing is on; `stop()` returns this URL. An
    /// appending session keeps `configuration.outputURL` verbatim — that is the file the host
    /// named and the one its earlier footage lives in.
    private var outputURL: URL {
        configuration.appendsToExistingFile
            ? configuration.outputURL
            : RecordingFileNaming.outputURL(
                configuration.outputURL,
                fragmentInterval: configuration.fragmentInterval
            )
    }

    public init(
        configuration: LocalRecordingConfiguration,
        layoutProvider: @escaping @Sendable () -> [RecordingTile]
    ) {
        self.configuration = configuration
        self.layoutProvider = layoutProvider
    }

    // MARK: - Lifecycle

    public func start() async throws {
        guard state == .idle else { throw LocalRecordingError.alreadyRecording }
        guard configuration.canvasSize.width > 0, configuration.canvasSize.height > 0 else {
            throw LocalRecordingError.invalidCanvasSize
        }
        guard configuration.frameRate > 0 else { throw LocalRecordingError.invalidFrameRate }
        guard let engine = JitsiMeet.shared.engine else { throw LocalRecordingError.engineNotInstalled }

        // Resolve the tap before touching the disk: a recorder configured with audio must
        // not leave a video-only file behind when the injected device is missing or busy.
        var audioSource: (any AudioTapSource)?
        if configuration.audio != nil {
            guard let source = AudioTapRegistry.source, source.pcmTap == nil else {
                throw LocalRecordingError.audioTapUnavailable
            }
            audioSource = source
        }

        try prepareOutputDirectory()
        try RecordingStorage.requireSpaceToStart(
            videoBitrate: configuration.videoBitrate,
            at: outputURL,
            limits: configuration.storageLimits
        )
        // Resolved before the writer exists: an appending session with existing footage must
        // not touch the host's movie, so it records beside it and merges on stop.
        let output = RecordingSessionOutput.resolve(
            outputURL: configuration.outputURL,
            fragmentInterval: configuration.fragmentInterval,
            appending: configuration.appendsToExistingFile
        )
        output.removeWrittenFiles()
        appendedVideoFrames = 0
        interruptionOutcome = nil
        lastStorageCheck = .distantPast

        let startHostTime = HostClock.now
        // Fragmented output only works reliably in a QuickTime container; see
        // `RecordingFileNaming.fileExtension(forFragmentInterval:)`. Fragmented writing goes
        // straight to the final `.mov` (see `RecordingFileNaming.writingURL`), so a killed
        // process leaves a file the system can open.
        let writer = try AVAssetWriter(url: output.working, fileType: output.fileType)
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
            width: Int(configuration.canvasSize.width),
            height: Int(configuration.canvasSize.height),
            videoBitrate: configuration.videoBitrate,
            frameRate: configuration.frameRate
        )
        // HEVC is not encodable for every canvas size on every device; degrade to H.264
        // instead of failing the recording.
        settings = RecordingVideoSettings.applyingFallback(settings, writer: writer) { message in
            Self.log.notice("\(message, privacy: .public)")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(configuration.canvasSize.width),
                kCVPixelBufferHeightKey as String: Int(configuration.canvasSize.height),
            ]
        )
        guard writer.canAdd(input) else {
            throw LocalRecordingError.writerFailed("cannot add video input")
        }
        writer.add(input)

        var recordingAudio: RecordingAudioWriter?
        if configuration.audio != nil {
            recordingAudio = try RecordingAudioWriter(writer: writer, startHostTime: startHostTime)
        }

        guard writer.startWriting() else {
            throw LocalRecordingError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)
        // The codec can differ from `configuration.codec` after a fallback, so log what the
        // file actually gets.
        Self.log.notice(
            "local writer \(Int(self.configuration.canvasSize.width))x\(Int(self.configuration.canvasSize.height)) codec=\(RecordingVideoSettings.codecName(settings), privacy: .public) bitrate=\(self.configuration.videoBitrate, privacy: .public) fps=\(self.configuration.frameRate, privacy: .public) preset=\(self.configuration.quality.summary, privacy: .public)")

        self.writer = writer
        self.videoInput = input
        self.adaptor = adaptor
        self.audioWriter = recordingAudio
        self.upstream = engine
        self.startHostTime = startHostTime
        self.lastVideoPTS = .zero
        self.output = output
        frameLock.withLock { latestFrames.removeAll() }
        state = .recording

        if let recordingAudio, let audioSource {
            recordingAudio.start()
            audioSource.pcmTap = recordingAudio
        }

        pumpTask = Task { [weak self] in
            guard let self else { return }
            let intervalNs = 1_000_000_000 / UInt64(max(1, configuration.frameRate))
            let interval = Double(intervalNs) / 1_000_000_000
            var next = Date().addingTimeInterval(interval)
            while !Task.isCancelled {
                self.tick()
                let now = Date()
                if now < next {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, next.timeIntervalSince(now)) * 1_000_000_000))
                }
                next = next.addingTimeInterval(interval)
                if Date() > next { next = Date().addingTimeInterval(interval) }
            }
        }
    }

    /// Finishes the file and returns its URL. Safe to call once; further calls throw. When the
    /// recorder already stopped itself, this call returns (or throws) that outcome instead of
    /// finalizing a second time.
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
        guard state == .recording else { throw LocalRecordingError.notRecording }
        state = .finishing

        pumpTask?.cancel()
        pumpTask = nil
        for task in consumerTasks.values { task.cancel() }
        consumerTasks.removeAll()
        upstream = nil

        detachAudioTap()
        audioWriter?.finish()
        videoInput?.markAsFinished()
        let activeWriter = writer
        await activeWriter?.finishWriting()
        if activeWriter?.status == .failed {
            let message = activeWriter?.error?.localizedDescription ?? "unknown writer failure"
            reset()
            // The file stays behind on purpose: a fragmented movie is playable up to its last
            // flushed fragment, and a `.part` is what a recovery tool needs.
            throw LocalRecordingError.writerFailed(message)
        }
        // The fragmented movie already lives under its final name; the single-`moov` one is
        // renamed only now, when its index is on disk. An appending session concatenates its
        // segment onto the host's movie here.
        do {
            try await finalizeWrittenFile()
        } catch {
            reset()
            throw error
        }
        reset()
        return outputURL
    }

    /// Aborts without producing a usable file. An appending session deletes only its own
    /// segment: the destination holds footage recorded before this session started.
    public func cancel() {
        guard state == .recording || interruptionTask != nil else { return }
        interruptionTask?.cancel()
        interruptionTask = nil
        interruptionOutcome = nil
        state = .idle
        pumpTask?.cancel()
        pumpTask = nil
        for task in consumerTasks.values { task.cancel() }
        consumerTasks.removeAll()
        upstream = nil
        detachAudioTap()
        audioWriter?.cancel()
        writer?.cancelWriting()
        removeOwnFiles()
        reset()
    }

    /// The configured directory may be brand new (per-meeting folder); failing here must be a
    /// recording error, not an `AVAssetWriter` throw.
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

    private func removeOwnFiles() {
        if let output {
            output.removeWrittenFiles()
        } else {
            let manager = FileManager.default
            try? manager.removeItem(at: outputURL)
            try? manager.removeItem(at: RecordingFileNaming.partialURL(for: outputURL))
        }
    }

    /// Publishes the movie under its final name. A fragmented recording was already written
    /// there — its index is on disk, so there is nothing to rename; only the single-`moov`
    /// container is renamed from `x.mp4.part`, which keeps every finished file in the
    /// directory a movie that was closed properly. An appending session replaces the
    /// destination with destination + segment and drops the segment.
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
        let final = outputURL
        guard configuration.fragmentInterval > 0 else {
            let partial = RecordingFileNaming.partialURL(for: final)
            guard manager.fileExists(atPath: partial.path) else {
                throw LocalRecordingError.writerFailed("no file was written")
            }
            try? manager.removeItem(at: final)
            do {
                try manager.moveItem(at: partial, to: final)
            } catch {
                throw LocalRecordingError.writerFailed(
                    "cannot finalize the recording: \(error.localizedDescription)")
            }
            return
        }
        guard manager.fileExists(atPath: final.path) else {
            throw LocalRecordingError.writerFailed("no file was written")
        }
    }

    private func reset() {
        writer = nil
        videoInput = nil
        adaptor = nil
        audioWriter = nil
        output = nil
        startHostTime = 0
        lastVideoPTS = .zero
        appendedVideoFrames = 0
        if state != .idle { state = .idle }
    }

    /// Only clears the tap we installed; a second recorder must not lose its own.
    private func detachAudioTap() {
        guard let audioWriter,
              let source = AudioTapRegistry.source,
              source.pcmTap === audioWriter else { return }
        source.pcmTap = nil
    }

    // MARK: - Frame pump

    /// One output frame. Reads the current layout, starts consumers for newly visible tracks,
    /// then composites the newest buffered frame of each tile into a single pixel buffer.
    private func tick() {
        // The pump can fire once more while the movie is being closed; appending then would
        // turn a graceful stop into a writer failure.
        guard state == .recording else { return }
        let tiles = layoutProvider()
        for tile in tiles where consumerTasks[tile.trackID] == nil {
            guard let engine = upstream else { continue }
            let stream = engine.frameStream(for: tile.trackID)
            consumerTasks[tile.trackID] = Task { [weak self] in
                for await frame in stream {
                    guard let self else { return }
                    self.frameLock.withLock {
                        self.latestFrames[tile.trackID] = frame
                    }
                }
            }
        }

        guard !tiles.isEmpty, let adaptor else { return }
        guard let pool = adaptor.pixelBufferPool else { return }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == noErr,
              let destination
        else { return }

        frameLock.lock()
        let snapshot = latestFrames
        frameLock.unlock()

        let canvasSize = configuration.canvasSize
        let bounds = CGRect(origin: .zero, size: canvasSize)
        var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: bounds)
        for tile in tiles.sorted(by: { $0.zOrder < $1.zOrder }) {
            guard let frame = snapshot[tile.trackID] else { continue }
            let image = Self.place(
                CIImage(cvPixelBuffer: frame.pixelBuffer),
                rotation: frame.rotation,
                in: tile.frame,
                canvas: canvasSize,
                mode: tile.contentMode
            )
            canvas = image.composited(over: canvas)
        }

        ciContext.render(canvas, to: destination)
        // Wall-clock PTS on the same host clock as the audio mixer. Using a nominal frame
        // counter here would drift against the audio track whenever a tick is late.
        let elapsed = max(0, HostClock.nanos(HostClock.now) - HostClock.nanos(startHostTime))
        var pts = CMTime(value: Int64(elapsed), timescale: 1_000_000_000)
        if CMTimeCompare(pts, lastVideoPTS) <= 0 {
            pts = CMTimeAdd(lastVideoPTS, CMTime(value: 1, timescale: CMTimeScale(configuration.frameRate)))
        }
        lastVideoPTS = pts
        // A failed writer never becomes ready again, so check it explicitly; a not-ready input
        // is normal backpressure and must not be mistaken for a write failure.
        if let writer, writer.status == .failed {
            interrupt(.writerFailed(writer.error?.localizedDescription ?? "the writer failed"))
            return
        }
        guard let videoInput, videoInput.isReadyForMoreMediaData else { return }
        if adaptor.append(destination, withPresentationTime: pts) {
            appendedVideoFrames += 1
            checkStorageIfNeeded()
        } else {
            // A failed append means the disk is full or the writer died: stop now instead of
            // pretending the recording still runs.
            interrupt(.writerFailed(writer?.error?.localizedDescription ?? "frame append failed"))
        }
    }

    // MARK: - Automatic stop

    /// Stops from inside the recorder: free space crossed the low-water mark or the writer
    /// failed. Runs the same finalization as `stop()` and reports through `onInterruption`.
    func interrupt(_ reason: LocalRecordingError) {
        guard state == .recording, interruptionTask == nil else { return }
        state = .finishing
        interruptionTask = Task { @MainActor [weak self] in
            await self?.finishForInterruption(reason)
        }
    }

    private func finishForInterruption(_ reason: LocalRecordingError) async {
        pumpTask?.cancel()
        pumpTask = nil
        for task in consumerTasks.values { task.cancel() }
        consumerTasks.removeAll()
        upstream = nil
        detachAudioTap()
        audioWriter?.finish()
        videoInput?.markAsFinished()
        let activeWriter = writer
        await activeWriter?.finishWriting()

        // `cancel()` may have run while the writer was closing; then nothing is published.
        let stillWanted = state == .finishing
        var failure = reason
        var finalURL: URL?
        if let activeWriter, activeWriter.status == .failed {
            failure = .writerFailed(
                activeWriter.error?.localizedDescription ?? "the writer failed")
        } else if stillWanted, appendedVideoFrames > 0 {
            do {
                try await finalizeWrittenFile()
                finalURL = outputURL
            } catch {
                failure = .writerFailed(error.localizedDescription)
            }
        }
        reset()
        guard stillWanted else { return }
        interruptionOutcome = (finalURL, failure)
        let handler = onInterruption
        onInterruption = nil
        handler?(finalURL, failure)
    }

    /// Checks free space once a second while frames are being written, so the recorder stops
    /// with a finished file instead of exhausting the volume frame by frame.
    private func checkStorageIfNeeded() {
        guard interruptionTask == nil else { return }
        let now = Date()
        guard now.timeIntervalSince(lastStorageCheck) >= 1 else { return }
        lastStorageCheck = now
        let lowWater = configuration.storageLimits.lowWaterMark(videoBitrate: configuration.videoBitrate)
        guard let available = RecordingStorage.availableBytes(at: outputURL), available < lowWater
        else { return }
        interrupt(.storageLow(available: available))
    }

    /// Applies rotation, scales the source into the target rectangle and places it in
    /// Core Image coordinates (origin bottom-left), cropping for `.fill`.
    /// Public so hosts can render the same composite off-screen (e.g. a recording preview).
    public static func place(
        _ image: CIImage,
        rotation: VideoRotation,
        in normalizedFrame: CGRect,
        canvas: CGSize,
        mode: RecordingContentMode
    ) -> CIImage {
        var result = image
        if rotation != .none {
            // VideoRotation is clockwise in a Y-down (UIKit) frame. Core Image is Y-up,
            // where a positive angle is counter-clockwise, so negate to match VideoSurface.
            let angle = -CGFloat(rotation.rawValue) * .pi / 180
            result = result.transformed(by: CGAffineTransform(rotationAngle: angle))
        }
        let source = result.extent
        guard source.width > 0, source.height > 0 else { return result }

        let target = CGRect(
            x: normalizedFrame.minX * canvas.width,
            y: canvas.height - normalizedFrame.maxY * canvas.height,
            width: normalizedFrame.width * canvas.width,
            height: normalizedFrame.height * canvas.height
        )
        let scale = mode == .fit
            ? min(target.width / source.width, target.height / source.height)
            : max(target.width / source.width, target.height / source.height)
        result = result.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaled = result.extent
        result = result.transformed(
            by: CGAffineTransform(
                translationX: target.midX - scaled.midX,
                y: target.midY - scaled.midY
            )
        )
        return result.cropped(to: target)
    }
}
