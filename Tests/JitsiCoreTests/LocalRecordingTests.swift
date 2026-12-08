import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import JitsiCore
@testable import JitsiMedia
import XCTest

@MainActor
final class LocalRecordingTests: XCTestCase {
    func testConfigurationDefaultsAndAudioSlot() {
        let url = URL(fileURLWithPath: "/tmp/recording.mp4")
        let config = LocalRecordingConfiguration(outputURL: url)

        XCTAssertEqual(config.outputURL, url)
        XCTAssertEqual(config.canvasSize, CGSize(width: 1280, height: 720))
        XCTAssertEqual(config.quality, .balanced, "the default preset is the safe middle")
        XCTAssertEqual(config.frameRate, 15, "frame rate comes from .balanced")
        XCTAssertEqual(config.videoBitrate, 3_500_000, "bitrate comes from .balanced")
        XCTAssertEqual(config.codec, .h264, ".balanced is H.264 High")
        XCTAssertNil(config.audio, "video-only phase leaves the audio slot empty")
        XCTAssertEqual(config.fragmentInterval, 2, "fragmented writing is the default")
        XCTAssertEqual(config.storageLimits, .standard, "free-space policy defaults to standard")
    }

    /// The preset is the source of truth for the three settings, and an explicit value
    /// overrides just that one field.
    func testQualityPresetsAndFieldOverrides() {
        let url = URL(fileURLWithPath: "/tmp/quality.mp4")

        let fidelity = LocalRecordingConfiguration(outputURL: url, quality: .fidelity)
        XCTAssertEqual(fidelity.codec, .h264)
        XCTAssertEqual(fidelity.frameRate, 24)
        XCTAssertEqual(fidelity.videoBitrate, 6_000_000)

        let efficiency = LocalRecordingConfiguration(outputURL: url, quality: .efficiency)
        XCTAssertEqual(efficiency.codec, .hevc, ".efficiency is the HEVC preset")
        XCTAssertEqual(efficiency.frameRate, 15)
        XCTAssertEqual(efficiency.videoBitrate, 3_500_000)

        let mixed = LocalRecordingConfiguration(
            outputURL: url,
            quality: .fidelity,
            frameRate: 30,
            videoBitrate: 2_500_000,
            codec: .hevc
        )
        XCTAssertEqual(mixed.quality, .fidelity, "the preset is kept for reference")
        XCTAssertEqual(mixed.frameRate, 30)
        XCTAssertEqual(mixed.videoBitrate, 2_500_000)
        XCTAssertEqual(mixed.codec, .hevc)
    }

    /// Every preset must be a complete, distinct answer — a missing case would silently fall
    /// back to H.264/0 bps through the writer's defaults.
    func testEveryQualityPresetIsComplete() {
        for quality in RecordingQuality.allCases {
            XCTAssertGreaterThan(quality.frameRate, 0, "\(quality) needs a frame rate")
            XCTAssertGreaterThan(quality.videoBitrate, 0, "\(quality) needs a bitrate")
            XCTAssertFalse(quality.summary.isEmpty, "\(quality) needs a log-friendly summary")
        }
        XCTAssertEqual(RecordingQuality.balanced.codec, .h264)
        XCTAssertEqual(RecordingQuality.efficiency.codec, .hevc)
    }

    func testNormalizedFrameKeepsProductCoordinates() {
        let tile = RecordingTile(trackID: "remote-1", frame: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25))

        XCTAssertEqual(tile.frame.origin.x, 0.25)
        XCTAssertEqual(tile.frame.origin.y, 0.5, "product layout is top-left origin, stored verbatim")
        XCTAssertEqual(tile.zOrder, 0)
        XCTAssertEqual(tile.rotation, .none)
        XCTAssertEqual(tile.contentMode, .fit)
    }

    /// `place` converts the product's top-left normalized rect into Core Image's bottom-left
    /// pixel rect; this is the core of the recorder's compositing step.
    func testPlaceMapsTopLeftNormalizedFrameToCoreImageCoordinates() {
        let source = CIImage(color: CIColor.red).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 100))
        let canvas = CGSize(width: 1280, height: 720)
        let tile = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)

        let result = LocalVideoRecorder.place(source, rotation: .none, in: tile, canvas: canvas, mode: .fit)

        // Target box is the top-left 640x360 in UI == bottom-left 640x360 in Core Image.
        // A square source fitted into 640x360 becomes 360x360, centered horizontally.
        XCTAssertEqual(result.extent.origin.x, 140, accuracy: 0.001)
        XCTAssertEqual(result.extent.origin.y, 360, accuracy: 0.001, "top half in UI == bottom half in Core Image")
        XCTAssertEqual(result.extent.width, 360, accuracy: 0.001)
        XCTAssertEqual(result.extent.height, 360, accuracy: 0.001)
    }

    func testPlaceFitAndFillDifferOnAspectRatio() {
        let source = CIImage(color: CIColor.blue).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 50))
        let canvas = CGSize(width: 400, height: 400)
        let tile = CGRect(x: 0, y: 0, width: 1, height: 1)

        let fit = LocalVideoRecorder.place(source, rotation: .none, in: tile, canvas: canvas, mode: .fit)
        let fill = LocalVideoRecorder.place(source, rotation: .none, in: tile, canvas: canvas, mode: .fill)

        XCTAssertEqual(fit.extent.width, 400, accuracy: 0.001)
        XCTAssertEqual(fit.extent.height, 200, accuracy: 0.001, "fit never exceeds the target box")
        XCTAssertEqual(fill.extent.width, 400, accuracy: 0.001)
        XCTAssertEqual(fill.extent.height, 400, accuracy: 0.001, "fill crops to the full target box")
    }

    func testStopBeforeStartThrows() async {
        let recorder = LocalVideoRecorder(
            configuration: LocalRecordingConfiguration(outputURL: URL(fileURLWithPath: "/tmp/none.mp4")),
            layoutProvider: { [] }
        )
        do {
            _ = try await recorder.stop()
            XCTFail("stop before start must fail")
        } catch let error as LocalRecordingError {
            XCTAssertEqual(error, .notRecording)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testStartRejectsInvalidConfigurationBeforeEngineLookup() async {
        let badSize = LocalRecordingConfiguration(
            outputURL: URL(fileURLWithPath: "/tmp/bad.mp4"),
            canvasSize: .zero
        )
        let recorder = LocalVideoRecorder(configuration: badSize, layoutProvider: { [] })
        do {
            try await recorder.start()
            XCTFail("zero canvas must fail")
        } catch let error as LocalRecordingError {
            XCTAssertEqual(error, .invalidCanvasSize)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let badRate = LocalRecordingConfiguration(
            outputURL: URL(fileURLWithPath: "/tmp/bad.mp4"),
            frameRate: 0
        )
        let other = LocalVideoRecorder(configuration: badRate, layoutProvider: { [] })
        do {
            try await other.start()
            XCTFail("zero frame rate must fail")
        } catch let error as LocalRecordingError {
            XCTAssertEqual(error, .invalidFrameRate)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    #if canImport(ReplayKit)
    func testScreenRecordingConfigurationDefaultsToFragmentedWriting() {
        let config = ScreenRecordingConfiguration(outputURL: URL(fileURLWithPath: "/tmp/screen.mp4"))

        XCTAssertEqual(config.quality, .balanced)
        XCTAssertEqual(config.frameRate, 15, "screen capture drops to the .balanced cap")
        XCTAssertEqual(config.videoBitrate, 3_500_000)
        XCTAssertEqual(config.codec, .h264)
        XCTAssertEqual(config.fragmentInterval, 2, "a crash must leave a playable file by default")
        XCTAssertEqual(config.storageLimits, .standard)
    }

    /// `.efficiency` selects HEVC at the config level; the recorder downgrades only when the
    /// writer rejects it, so the requested codec has to survive this far.
    func testScreenRecordingConfigurationAcceptsHEVCAndCodecOverride() {
        let url = URL(fileURLWithPath: "/tmp/screen.mp4")
        let hevc = ScreenRecordingConfiguration(outputURL: url, quality: .efficiency)
        XCTAssertEqual(hevc.codec, .hevc)
        XCTAssertEqual(hevc.videoBitrate, 3_500_000)

        let overridden = ScreenRecordingConfiguration(
            outputURL: url,
            quality: .efficiency,
            frameRate: 24,
            videoBitrate: 5_000_000,
            codec: .h264
        )
        XCTAssertEqual(overridden.codec, .h264, "an explicit codec wins over the preset")
        XCTAssertEqual(overridden.frameRate, 24)
        XCTAssertEqual(overridden.videoBitrate, 5_000_000)
    }
    #endif
}

/// Free-space policy: the thresholds must scale with bitrate but never fall below the floors,
/// and the localized messages must say what happened.
final class RecordingStorageTests: XCTestCase {
    func testThresholdsScaleWithBitrateButNeverGoBelowTheFloor() {
        let limits = RecordingStorageLimits.standard
        // 6 Mbps is 750 KB/s, so four minutes is 180 MB — the 200 MB floor wins.
        XCTAssertEqual(
            limits.startRequirement(videoBitrate: 6_000_000),
            limits.minimumStartBytes
        )
        XCTAssertEqual(
            limits.lowWaterMark(videoBitrate: 6_000_000),
            limits.minimumLowWaterBytes
        )

        // 40 Mbps is 5 MB/s, so the bitrate wins over both floors.
        XCTAssertEqual(limits.startRequirement(videoBitrate: 40_000_000), 5_000_000 * 240)
        XCTAssertEqual(limits.lowWaterMark(videoBitrate: 40_000_000), 5_000_000 * 30)

        XCTAssertEqual(limits.startRequirement(videoBitrate: 0), limits.minimumStartBytes)
    }

    /// Hosts that want one number, not a bitrate formula, set the headroom to zero.
    func testFlatByteThresholdsIgnoreTheBitrate() {
        let flat = RecordingStorageLimits(
            minimumStartBytes: 300_000_000,
            minimumLowWaterBytes: 150_000_000,
            startHeadroomSeconds: 0,
            lowWaterHeadroomSeconds: 0
        )

        XCTAssertEqual(flat.startRequirement(videoBitrate: 40_000_000), 300_000_000)
        XCTAssertEqual(flat.lowWaterMark(videoBitrate: 40_000_000), 150_000_000)
        XCTAssertEqual(flat.startRequirement(videoBitrate: 0), 300_000_000)
    }

    func testStartIsRejectedWhenTheRequirementExceedsFreeSpace() {
        let impossible = RecordingStorageLimits(
            minimumStartBytes: Int64.max / 2,
            minimumLowWaterBytes: 0,
            startHeadroomSeconds: 0,
            lowWaterHeadroomSeconds: 0
        )

        XCTAssertThrowsError(
            try RecordingStorage.requireSpaceToStart(
                videoBitrate: 2_000_000,
                at: FileManager.default.temporaryDirectory,
                limits: impossible
            )
        ) { error in
            guard let recordingError = error as? LocalRecordingError,
                  case .insufficientStorage(let available, let required) = recordingError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertGreaterThan(available, 0)
            XCTAssertEqual(required, Int64.max / 2)
        }
    }

    func testAvailableBytesReadsTheVolumeAndTheCheckPassesOnANormalDisk() throws {
        let available = try XCTUnwrap(
            RecordingStorage.availableBytes(at: FileManager.default.temporaryDirectory)
        )
        XCTAssertGreaterThan(available, 0)
        XCTAssertNoThrow(
            try RecordingStorage.requireSpaceToStart(
                videoBitrate: 2_000_000,
                at: FileManager.default.temporaryDirectory
            )
        )
    }

    func testMessagesNameTheProblem() {
        let low = LocalRecordingError.storageLow(available: 50 * 1024 * 1024)
        XCTAssertTrue(low.localizedDescription.contains("free space"), low.localizedDescription)

        let start = LocalRecordingError.insufficientStorage(
            available: 10 * 1024 * 1024,
            required: RecordingStorageLimits.standard.minimumStartBytes
        )
        XCTAssertTrue(start.localizedDescription.contains("Not enough free space"), start.localizedDescription)
    }
}

/// Where an appending session writes: the host's URL is kept verbatim, and a file that already
/// holds footage is not handed to `AVAssetWriter` at all — the session records into a sidecar
/// segment next to it.
final class RecordingSessionOutputTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("append-plan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAppendingKeepsTheHostURLAndWritesBesideExistingFootage() throws {
        let destination = directory.appendingPathComponent("meeting.mov")
        try Data([1, 2, 3]).write(to: destination)

        let output = RecordingSessionOutput.resolve(
            outputURL: destination,
            fragmentInterval: 2,
            appending: true
        )

        XCTAssertEqual(output.destination, destination, "the host named the file; no rewriting")
        XCTAssertEqual(output.working, RecordingFileNaming.partialURL(for: destination))
        XCTAssertTrue(output.merging, "new footage goes to a sidecar, not into the host's movie")
        XCTAssertEqual(output.fileType, .mov)
    }

    func testEmptyDestinationIsOverwrittenInsteadOfAppendedTo() throws {
        let destination = directory.appendingPathComponent("meeting.mov")
        FileManager.default.createFile(atPath: destination.path, contents: Data())

        let output = RecordingSessionOutput.resolve(
            outputURL: destination,
            fragmentInterval: 2,
            appending: true
        )

        XCTAssertEqual(output.destination, destination)
        XCTAssertEqual(output.working, destination, "an empty file is written directly")
        XCTAssertFalse(output.merging)
    }

    /// The historical contract still holds when the session does not append: the container
    /// follows the fragment setting, so an `.mp4` name becomes `.mov`.
    func testOverwritingStillCoercesTheExtension() {
        let destination = directory.appendingPathComponent("meeting.mp4")

        let output = RecordingSessionOutput.resolve(
            outputURL: destination,
            fragmentInterval: 2,
            appending: false
        )

        XCTAssertEqual(output.destination.pathExtension, "mov")
        XCTAssertFalse(output.merging)
        XCTAssertEqual(output.working, output.destination)
    }

    /// Cancelling an appending session must never delete the footage that was already in the
    /// destination: only the sidecar segment belongs to the session.
    func testCancelDeletesTheSegmentButKeepsTheDestination() throws {
        let destination = directory.appendingPathComponent("meeting.mov")
        try Data([1, 2, 3]).write(to: destination)

        let output = RecordingSessionOutput.resolve(
            outputURL: destination,
            fragmentInterval: 2,
            appending: true
        )
        try Data([9]).write(to: output.working)

        output.removeWrittenFiles()

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data([1, 2, 3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.working.path))
    }
}

/// Naming rules the ObjC façade and the recorders share: meeting id first, `.part` only while
/// the unplayable single-`moov` container is being written.
final class RecordingFileNamingTests: XCTestCase {    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("naming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testMeetingIDIsThePrefixAndThePartialSitsNextToTheFinal() {
        let naming = RecordingFileNaming(
            directory: directory,
            meetingID: "Room 1/A:B",
            kind: .screen,
            date: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let resolved = naming.resolved()

        XCTAssertTrue(
            resolved.final.lastPathComponent.hasPrefix("Room-1-A-B-screen-"),
            "meeting id comes first so recordings of one meeting group together"
        )
        XCTAssertEqual(resolved.final.pathExtension, "mp4")
        XCTAssertEqual(resolved.partial.lastPathComponent, resolved.final.lastPathComponent + ".part")
        XCTAssertEqual(resolved.partial.deletingLastPathComponent(), directory)
    }

    func testPercentEncodedAndEmptyMeetingIDs() {
        XCTAssertEqual(RecordingFileNaming.sanitizedMeetingID("my%20room"), "my-room")
        XCTAssertEqual(RecordingFileNaming.sanitizedMeetingID("  ..  "), RecordingFileNaming.defaultMeetingID)
        XCTAssertEqual(RecordingFileNaming.sanitizedMeetingID(nil), RecordingFileNaming.defaultMeetingID)
    }

    /// Fragmented output goes to a QuickTime container because fragmented MP4 fails at random
    /// in `AVAssetWriter`; the name follows the container, never the other way round.
    func testContainerExtensionFollowsTheFragmentSetting() {
        XCTAssertEqual(RecordingFileNaming.fileExtension(forFragmentInterval: 2), "mov")
        XCTAssertEqual(RecordingFileNaming.fileExtension(forFragmentInterval: 0), "mp4")

        let mp4 = URL(fileURLWithPath: "/tmp/a.mp4")
        XCTAssertEqual(
            RecordingFileNaming.outputURL(mp4, fragmentInterval: 2).lastPathComponent,
            "a.mov",
            "a caller reusing a fixed .mp4 name still gets a matching extension"
        )
        XCTAssertEqual(
            RecordingFileNaming.outputURL(mp4, fragmentInterval: 0).lastPathComponent,
            "a.mp4"
        )

        let mov = RecordingFileNaming(
            directory: directory,
            meetingID: "room",
            kind: .screen,
            fileExtension: "mov"
        ).resolved().final
        XCTAssertEqual(mov.pathExtension, "mov")
    }

    /// The writer must not hide a fragmented movie behind `.part`: `AVFoundation` refuses to
    /// open that extension (`-11828 Cannot Open`), so a force-quit would leave a file no player
    /// can open. Only the single-`moov` container needs the suffix.
    func testWritingURLKeepsThePartSuffixOnlyForTheLegacyContainer() {
        let final = URL(fileURLWithPath: "/tmp/a.mov")
        XCTAssertEqual(
            RecordingFileNaming.writingURL(final, fragmentInterval: 2),
            final,
            "a fragmented movie is playable on its own, under its final name"
        )
        XCTAssertEqual(
            RecordingFileNaming.writingURL(final, fragmentInterval: 0).lastPathComponent,
            "a.mov.part"
        )
    }

    func testLongMeetingIDIsCapped() {
        let long = String(repeating: "a", count: 200)
        let sanitized = RecordingFileNaming.sanitizedMeetingID(long)

        XCTAssertEqual(sanitized.count, RecordingFileNaming.maximumMeetingIDLength)
        XCTAssertFalse(sanitized.hasSuffix("-"))
    }

    func testSecondRecordingInTheSameSecondDoesNotOverwriteTheFirst() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = RecordingFileNaming(directory: directory, meetingID: "room", kind: .local, date: date)
            .resolved()
        try Data([0]).write(to: first.partial)

        let second = RecordingFileNaming(directory: directory, meetingID: "room", kind: .local, date: date)
            .resolved()

        XCTAssertNotEqual(first.final, second.final)
        XCTAssertTrue(second.final.lastPathComponent.hasSuffix("-2.mp4"))
        XCTAssertTrue(second.final.lastPathComponent.hasPrefix("room-recording-"))
    }

    func testRecoverablePartialsIgnoresFinishedFilesAndSortsNewestFirst() throws {
        try Data([0]).write(to: directory.appendingPathComponent("room-screen-20260101-100000.mp4.part"))
        try Data([0]).write(to: directory.appendingPathComponent("room-screen-20260102-100000.mp4.part"))
        try Data([0]).write(to: directory.appendingPathComponent("room-screen-20260103-100000.mp4"))

        let recovered = RecordingFileNaming.recoverablePartials(in: directory)

        XCTAssertEqual(recovered.count, 2, "a finished .mp4 is not a recovery candidate")
        XCTAssertEqual(recovered.first?.lastPathComponent, "room-screen-20260102-100000.mp4.part")
    }
}

final class RecordingAudioMixerTests: XCTestCase {
    private func ingest(
        _ mixer: RecordingAudioMixer,
        _ stream: RecordingAudioMixer.Stream,
        _ values: [Int16],
        at index: Int64
    ) {
        values.withUnsafeBufferPointer { mixer.ingest(stream: stream, samples: $0, startIndex: index) }
    }

    private func drain(_ mixer: RecordingAudioMixer) -> [Int16] {
        var output: [Int16] = []
        while let chunk = mixer.takeSamples(maxCount: 4_800) {
            output.append(contentsOf: chunk.samples)
        }
        return output
    }

    func testMixesBothStreamsAndClipsInsteadOfWrapping() {
        let mixer = RecordingAudioMixer()
        ingest(mixer, .microphone, [1000, -1000, 30_000], at: 0)
        ingest(mixer, .playout, [500, 500, 30_000], at: 0)

        XCTAssertEqual(drain(mixer), [1500, -500, Int16.max])
    }

    func testHoldsOutputUntilBothStreamsArrive() {
        let mixer = RecordingAudioMixer()
        ingest(mixer, .microphone, [Int16](repeating: 100, count: 480), at: 0)
        XCTAssertTrue(drain(mixer).isEmpty, "a one-sided first buffer is held, not guessed")

        ingest(mixer, .playout, [Int16](repeating: 50, count: 480), at: 0)
        XCTAssertEqual(drain(mixer), [Int16](repeating: 150, count: 480))
    }

    /// A mic-only (or playout-only) recording must not stall: once the other side is more
    /// than the 0.5 s gap behind, the mixer releases with silence for the missing side.
    func testMissingStreamIsTreatedAsSilenceAfterTheGap() {
        let mixer = RecordingAudioMixer(sampleRate: 48_000)
        ingest(mixer, .microphone, [Int16](repeating: 10, count: 48_000), at: 0)

        let released = drain(mixer)
        XCTAssertEqual(released.count, 24_000)
        XCTAssertEqual(released.first, 10)

        mixer.finish()
        XCTAssertEqual(drain(mixer).count, 24_000)
    }

    func testLatePacketsAreDroppedInsteadOfRewindingTheTimeline() {
        let mixer = RecordingAudioMixer()
        ingest(mixer, .microphone, [1, 1], at: 0)
        ingest(mixer, .playout, [2, 2], at: 0)
        XCTAssertEqual(drain(mixer), [3, 3])

        ingest(mixer, .microphone, [9], at: 0)
        mixer.finish()

        XCTAssertTrue(drain(mixer).isEmpty)
        XCTAssertGreaterThan(mixer.droppedSamples, 0)
    }
}

final class AudioSampleClockTests: XCTestCase {
    func testOneSecondMapsToSampleRate() {
        let start = HostClock.now
        let later = start + HostClock.hostTime(nanos: 1_000_000_000)
        let clock = AudioSampleClock(startHostTime: start)

        XCTAssertLessThanOrEqual(abs(Int(clock.sampleIndex(forHostTime: later)) - 48_000), 2)
    }

    func testBuffersFromBeforeTheStartClampToZero() {
        let start = HostClock.now
        let clock = AudioSampleClock(startHostTime: start)

        XCTAssertEqual(clock.sampleIndex(forHostTime: start - 1_000), 0)
    }
}

/// End-to-end: the tap feeds PCM, the recorder writes a real MP4, and the file carries both
/// tracks. Runs without an audio unit, which is why `AudioTapSource` exists.
@MainActor
final class LocalRecordingAudioTests: XCTestCase {
    final class FakeTapSource: AudioTapSource {
        var pcmTap: AudioPCMTap?
    }

    private var retainedEngine: StubEngine?

    func testRecordingWritesAnAudioTrackAlongsideVideo() async throws {
        let previous = AudioTapRegistry.source
        let source = FakeTapSource()
        AudioTapRegistry.source = source
        defer { AudioTapRegistry.source = previous }
        // `JitsiMeet.engine` is weak; the test has to hold the stub for the whole run.
        let engine = StubEngine()
        retainedEngine = engine
        JitsiMeet.shared.attach(engine)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-audio-\(UUID().uuidString).mp4")
        defer {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let recorder = LocalVideoRecorder(
            configuration: LocalRecordingConfiguration(
                outputURL: url,
                canvasSize: CGSize(width: 160, height: 120),
                frameRate: 24,
                videoBitrate: 500_000,
                codec: .h264,
                audio: AudioRecordingOptions()
            ),
            layoutProvider: {
                [RecordingTile(trackID: "local", frame: CGRect(x: 0, y: 0, width: 1, height: 1))]
            }
        )

        try await recorder.start()
        let tap = try XCTUnwrap(source.pcmTap, "recorder must install a tap when audio is requested")

        let start = HostClock.now
        for step in 0..<20 {
            let hostTime = start + HostClock.hostTime(nanos: UInt64(step) * 10_000_000)
            let mic = [Int16](repeating: 400, count: 480)
            let playout = [Int16](repeating: 200, count: 480)
            mic.withUnsafeBufferPointer {
                tap.didCapturePCM($0.baseAddress!, frameCount: $0.count, hostTime: hostTime)
            }
            playout.withUnsafeBufferPointer {
                tap.didPlayoutPCM($0.baseAddress!, frameCount: $0.count, hostTime: hostTime)
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Let the video pump and the 50 ms audio drain run.
        try await Task.sleep(nanoseconds: 250_000_000)

        let output = try await recorder.stop()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: output.path),
            "stop must publish the finished file under its final name"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: RecordingFileNaming.partialURL(for: output).path),
            "a fragmented recording is written under its final name, never as .part"
        )
        let asset = AVURLAsset(url: output)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)

        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertEqual(videoTracks.count, 1)

        // The file must actually carry samples, not just an empty track.
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0.05)
        XCTAssertNil(source.pcmTap, "stop must release the tap")
    }

    /// The point of fragmented writing: the index is on disk *while* recording, so a process
    /// kill leaves a playable file instead of a bare `mdat`. That file must already carry its
    /// final `.mov` name — a `.part` cannot be opened by `AVFoundation` at all (`-11828`), so a
    /// force-quit used to look like the recording never existed.
    func testFragmentedRecordingIsPlayableOnDiskBeforeStop() async throws {
        let engine = StubEngine()
        retainedEngine = engine
        JitsiMeet.shared.attach(engine)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-fragments-\(UUID().uuidString).mov")
        defer {
            for candidate in [url, RecordingFileNaming.partialURL(for: url)] {
                if FileManager.default.fileExists(atPath: candidate.path) {
                    try? FileManager.default.removeItem(at: candidate)
                }
            }
        }

        let recorder = LocalVideoRecorder(
            configuration: LocalRecordingConfiguration(
                outputURL: url,
                canvasSize: CGSize(width: 160, height: 120),
                frameRate: 24,
                videoBitrate: 300_000,
                fragmentInterval: 1
            ),
            layoutProvider: {
                [RecordingTile(trackID: "local", frame: CGRect(x: 0, y: 0, width: 1, height: 1))]
            }
        )

        try await recorder.start()
        let final = RecordingFileNaming.outputURL(url, fragmentInterval: 1)
        // The first fragment lands about one interval behind the encoder, so poll instead of
        // guessing a duration.
        var fragmented = false
        var bytes = 0
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 200_000_000)
            let data = (try? Data(contentsOf: final)) ?? Data()
            bytes = data.count
            if data.range(of: Data("moof".utf8)) != nil {
                fragmented = true
                break
            }
        }

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: RecordingFileNaming.partialURL(for: final).path),
            "a fragmented movie must not be hidden behind a .part suffix"
        )
        XCTAssertGreaterThan(
            bytes, 0,
            "the writer must have flushed video data (frames=\(recorder.appendedVideoFrames), state=\(recorder.state))")
        XCTAssertTrue(
            fragmented,
            "a fragmented movie keeps its index on disk while recording (bytes=\(bytes), frames=\(recorder.appendedVideoFrames))"
        )

        // The reported bug: after a force-quit the directory had no openable file. Reading the
        // in-progress file is the guard — `AVURLAsset` must accept it as a movie with a track.
        let asset = AVURLAsset(url: final)
        let playable = try await asset.load(.isPlayable)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertTrue(playable, "the file must be playable before stop()")
        XCTAssertEqual(videoTracks.count, 1, "the file must expose its video track while recording")

        _ = try await recorder.stop()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RecordingFileNaming.partialURL(for: final).path),
            "nothing is renamed: the fragmented movie already has its final name"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: final.path),
            "stop must keep the finished file under its final name"
        )
    }

    /// Disk-full handling: the recorder stops itself, closes the movie so the file is
    /// playable, and reports the reason exactly once through `onInterruption`.
    func testAutomaticStopFinalizesTheFileAndReportsTheReason() async throws {
        let engine = StubEngine()
        retainedEngine = engine
        JitsiMeet.shared.attach(engine)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-interruption-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        defer {
            for candidate in [url, RecordingFileNaming.partialURL(for: url)] {
                if FileManager.default.fileExists(atPath: candidate.path) {
                    try? FileManager.default.removeItem(at: candidate)
                }
            }
        }

        let recorder = LocalVideoRecorder(
            configuration: LocalRecordingConfiguration(
                outputURL: url,
                canvasSize: CGSize(width: 160, height: 120),
                frameRate: 24,
                videoBitrate: 300_000,
                fragmentInterval: 1
            ),
            layoutProvider: {
                [RecordingTile(trackID: "local", frame: CGRect(x: 0, y: 0, width: 1, height: 1))]
            }
        )

        var outcome: (URL?, LocalRecordingError)?
        recorder.onInterruption = { url, error in outcome = (url, error) }

        try await recorder.start()
        try await Task.sleep(nanoseconds: 700_000_000)
        recorder.interrupt(.storageLow(available: 1))

        for _ in 0..<100 where outcome == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let reported = try XCTUnwrap(outcome, "the recorder must report the automatic stop")
        XCTAssertEqual(reported.1, .storageLow(available: 1))
        let saved = try XCTUnwrap(reported.0, "a playable file must be finalized")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: RecordingFileNaming.partialURL(for: saved).path),
            "a fragmented recording is written under its final name, never as .part"
        )

        let asset = AVURLAsset(url: saved)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0.05)

        // A host calling stop() afterwards gets the same outcome instead of finalizing twice.
        let again = try await recorder.stop()
        XCTAssertEqual(again, saved)
    }

    /// Appending across sessions: the second session records into a sidecar while the first
    /// movie keeps its bytes, then the two are concatenated on stop. Both sessions report the
    /// URL the host named.
    func testSecondSessionAppendsToTheSameMovie() async throws {
        let engine = StubEngine()
        retainedEngine = engine
        JitsiMeet.shared.attach(engine)

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-append-\(UUID().uuidString).mov")
        defer {
            for candidate in [destination, RecordingFileNaming.partialURL(for: destination)] {
                try? FileManager.default.removeItem(at: candidate)
            }
        }

        func makeRecorder(appending: Bool) -> LocalVideoRecorder {
            LocalVideoRecorder(
                configuration: LocalRecordingConfiguration(
                    outputURL: destination,
                    canvasSize: CGSize(width: 160, height: 120),
                    frameRate: 24,
                    videoBitrate: 300_000,
                    fragmentInterval: 1,
                    appendsToExistingFile: appending
                ),
                layoutProvider: {
                    [RecordingTile(trackID: "local", frame: CGRect(x: 0, y: 0, width: 1, height: 1))]
                }
            )
        }

        let firstRecorder = makeRecorder(appending: false)
        try await firstRecorder.start()
        try await Task.sleep(nanoseconds: 800_000_000)
        let firstURL = try await firstRecorder.stop()
        XCTAssertEqual(firstURL, destination, "a fresh session writes the file the host named")
        let firstDuration = try await AVURLAsset(url: firstURL).load(.duration)
        let firstBytes = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: firstURL.path)[.size] as? NSNumber
        ).int64Value
        XCTAssertGreaterThan(firstBytes, 0)

        let secondRecorder = makeRecorder(appending: true)
        XCTAssertEqual(secondRecorder.fileURL, destination, "the pending file is the host's URL")
        try await secondRecorder.start()
        let duringBytes = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber
        ).int64Value
        XCTAssertEqual(
            duringBytes, firstBytes,
            "the earlier footage must not be touched while the new session records")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: RecordingFileNaming.partialURL(for: destination).path),
            "new footage goes to a sidecar segment")

        try await Task.sleep(nanoseconds: 800_000_000)
        let secondURL = try await secondRecorder.stop()
        XCTAssertEqual(secondURL, destination)

        let asset = AVURLAsset(url: destination)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(videoTracks.count, 1, "the merge keeps one video track, not one per session")
        XCTAssertGreaterThan(
            duration.seconds, firstDuration.seconds + 0.5,
            "the movie grew by the second session (first \(firstDuration.seconds) s, merged \(duration.seconds) s)")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: RecordingFileNaming.partialURL(for: destination).path),
            "the segment is removed once it is merged")
        let mergedBytes = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber
        ).int64Value
        XCTAssertGreaterThan(mergedBytes, firstBytes)
    }
}

/// The encoder settings shared by both recorders. High profile and B frames are what let
/// 3.5 Mbps look like the old 6 Mbps capture, so they must not drift.
final class RecordingVideoSettingsTests: XCTestCase {
    func testH264SettingsCarryHighProfileAndBFrames() {
        let settings = RecordingVideoSettings.make(
            codec: .h264,
            width: 1280,
            height: 720,
            videoBitrate: 3_500_000,
            frameRate: 15
        )

        XCTAssertEqual(settings[AVVideoCodecKey] as? AVVideoCodecType, .h264)
        XCTAssertEqual(settings[AVVideoWidthKey] as? Int, 1280)
        XCTAssertEqual(settings[AVVideoHeightKey] as? Int, 720)

        let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
        XCTAssertEqual(compression?[AVVideoAverageBitRateKey] as? Int, 3_500_000)
        XCTAssertEqual(compression?[AVVideoExpectedSourceFrameRateKey] as? Int, 15)
        XCTAssertEqual(compression?[AVVideoMaxKeyFrameIntervalKey] as? Int, 30, "2 s at 15 fps")
        XCTAssertEqual(compression?[AVVideoAllowFrameReorderingKey] as? Bool, true, "B frames")
        XCTAssertEqual(
            compression?[AVVideoProfileLevelKey] as? String,
            AVVideoProfileLevelH264HighAutoLevel
        )
    }

    /// `.efficiency` is a request, not a promise: when the writer rejects HEVC settings the
    /// codec degrades to H.264 High and nothing else moves — bitrate, frame rate and the
    /// keyframe interval have to survive, or the file would be much bigger than the preset says.
    func testHEVCFallsBackToH264WhenTheWriterRejectsIt() {
        let requested = RecordingVideoSettings.make(
            codec: .hevc,
            width: 1280,
            height: 720,
            videoBitrate: 3_500_000,
            frameRate: 15
        )
        var messages: [String] = []
        let applied = RecordingVideoSettings.applyingFallback(
            requested,
            canApply: { _ in false }
        ) { messages.append($0) }

        XCTAssertEqual(RecordingVideoSettings.codecName(applied), AVVideoCodecType.h264.rawValue)
        XCTAssertEqual(messages.count, 1, "the fallback must be logged once")
        XCTAssertEqual(
            messages.first, "HEVC is not available for this video size; falling back to H.264")

        let before = requested[AVVideoCompressionPropertiesKey] as? [String: Any]
        let after = applied[AVVideoCompressionPropertiesKey] as? [String: Any]
        XCTAssertEqual(after?[AVVideoAverageBitRateKey] as? Int, before?[AVVideoAverageBitRateKey] as? Int)
        XCTAssertEqual(after?[AVVideoExpectedSourceFrameRateKey] as? Int, before?[AVVideoExpectedSourceFrameRateKey] as? Int)
        XCTAssertEqual(after?[AVVideoMaxKeyFrameIntervalKey] as? Int, before?[AVVideoMaxKeyFrameIntervalKey] as? Int)
        XCTAssertEqual(after?[AVVideoAllowFrameReorderingKey] as? Bool, true, "B frames stay on")
        XCTAssertEqual(
            after?[AVVideoProfileLevelKey] as? String,
            AVVideoProfileLevelH264HighAutoLevel,
            "the H.264 profile level replaces the HEVC one"
        )
    }

    func testHEVCIsKeptWhenTheWriterAcceptsIt() {
        let requested = RecordingVideoSettings.make(
            codec: .hevc,
            width: 1280,
            height: 720,
            videoBitrate: 3_500_000,
            frameRate: 15
        )
        var messages: [String] = []
        let applied = RecordingVideoSettings.applyingFallback(
            requested,
            canApply: { _ in true }
        ) { messages.append($0) }

        XCTAssertEqual(RecordingVideoSettings.codecName(applied), AVVideoCodecType.hevc.rawValue)
        XCTAssertTrue(messages.isEmpty, "no fallback message when HEVC works")
    }

    func testH264SettingsPassThroughTheFallbackUnchanged() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("settings-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let settings = RecordingVideoSettings.make(
            codec: .h264,
            width: 640,
            height: 360,
            videoBitrate: 1_000_000,
            frameRate: 24
        )
        var messages: [String] = []
        let applied = RecordingVideoSettings.applyingFallback(settings, writer: writer) {
            messages.append($0)
        }

        XCTAssertEqual(RecordingVideoSettings.codecName(applied), AVVideoCodecType.h264.rawValue)
        XCTAssertTrue(messages.isEmpty, "H.264 has nothing to fall back to")
    }
}
