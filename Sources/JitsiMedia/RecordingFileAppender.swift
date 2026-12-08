import AVFoundation
import Foundation
import JitsiCore
import os

/// Where one recording session writes, resolved once in `start()`.
///
/// The historical case overwrites: the writer creates `working` (the destination itself, or
/// `<destination>.part` for the single-`moov` container) and `stop()` publishes it under
/// `destination`.
///
/// An appending session cannot hand the host's file to `AVAssetWriter` at all — the writer
/// creates movies, it cannot extend one — so it records into a sidecar `segment` next to the
/// destination and `RecordingFileAppender` concatenates the two when it stops. That keeps the
/// destination intact for the whole session: a crash loses the new footage (the segment is a
/// `.part` recovery candidate) but never the footage that was already there.
struct RecordingSessionOutput {
    /// The file the host asked for. `stop()` reports this URL.
    let destination: URL
    /// The URL the `AVAssetWriter` writes to.
    let working: URL
    /// True when `working` is a sidecar that is merged into `destination` on stop.
    let merging: Bool
    /// Container the writer creates at `working`. `.mov` everywhere except the legacy
    /// single-`moov` `.mp4`; a segment is always `.mov`, it only exists until the merge.
    let fileType: AVFileType

    /// - Parameters:
    ///   - appending: keeps `outputURL` verbatim (no `.mov` / `.mp4` rewriting, the host named
    ///     the file) and merges into it when it already holds footage. A destination that is
    ///     missing or empty is written directly, exactly like a fresh recording.
    static func resolve(
        outputURL: URL,
        fragmentInterval: TimeInterval,
        appending: Bool,
        fileManager: FileManager = .default
    ) -> RecordingSessionOutput {
        let destination = appending
            ? outputURL
            : RecordingFileNaming.outputURL(
                outputURL,
                fragmentInterval: fragmentInterval
            )
        if appending,
           RecordingFileAppender.existingBytes(at: destination, fileManager: fileManager) > 0 {
            return RecordingSessionOutput(
                destination: destination,
                working: RecordingFileAppender.segmentURL(for: destination),
                merging: true,
                fileType: .mov
            )
        }
        return RecordingSessionOutput(
            destination: destination,
            working: RecordingFileNaming.writingURL(
                destination,
                fragmentInterval: fragmentInterval
            ),
            merging: false,
            fileType: fragmentInterval > 0 ? .mov : .mp4
        )
    }

    /// Deletes this session's own output — before the writer starts, and on a cancel. In append
    /// mode `destination` holds footage recorded before the session started, so only the sidecar
    /// segment is ours; overwriting may drop the destination and a stale `.part` from an earlier
    /// interrupted single-`moov` session.
    func removeWrittenFiles(fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: working)
        guard !merging else { return }
        try? fileManager.removeItem(at: destination)
        try? fileManager.removeItem(at: RecordingFileNaming.partialURL(for: destination))
    }
}

/// Appends one recording session to a movie the host already has.
///
/// `AVAssetWriter` always creates a movie, so "append" is a concatenation: one composition
/// track per media type — the existing file's time range, then the new segment's — exported to
/// a temporary file that replaces the destination. Passthrough export copies the encoded
/// samples, so an hour of earlier footage costs a file copy, not a re-encode. When the two
/// sessions disagree on codec or pixel size passthrough refuses, and the export falls back to
/// a re-encode so the append still succeeds.
enum RecordingFileAppender {
    private static let log = Logger(subsystem: "org.jitsi.sdk", category: "recording-append")

    /// Bytes already in `url`, `0` when it is missing or is not a regular file. A movie with
    /// content is the only thing an appending session can append to; an empty placeholder file
    /// is treated as absent and overwritten.
    static func existingBytes(at url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.int64Value
    }

    /// The sidecar a merging session records into. `.part` on purpose: it is an unfinished
    /// recording, so `RecordingFileNaming.recoverablePartials(in:)` reports it if the process
    /// dies before the merge.
    static func segmentURL(for destination: URL) -> URL {
        RecordingFileNaming.partialURL(for: destination)
    }

    /// Container the merged movie gets, following the extension the host chose.
    static func fileType(for destination: URL) -> AVFileType {
        destination.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
    }

    /// Concatenates `existing` and `segment` and replaces `destination` with the result.
    ///
    /// `destination` and `existing` are the same file; it is only replaced once the merged movie
    /// is fully written, so a failure leaves the earlier footage untouched and the segment on
    /// disk for recovery.
    static func merge(existing: URL, segment: URL, into destination: URL) async throws {
        // The sidecar is named `.part` so a crash leaves a recovery candidate, but `AVURLAsset`
        // picks its demultiplexer by extension and refuses that one outright (`-11828 Cannot
        // Open`). Renaming is enough — the writer already produced a `.mov` — and a failed
        // merge puts the name back so the salvage stays where `recoverablePartials` looks.
        let readable = temporaryURL(near: destination, tag: "segment")
        try? FileManager.default.removeItem(at: readable)
        do {
            try FileManager.default.moveItem(at: segment, to: readable)
        } catch {
            throw LocalRecordingError.writerFailed(
                "cannot open the new recording: \(error.localizedDescription)")
        }
        do {
            try await concatenate(existing: existing, segment: readable, into: destination)
        } catch {
            try? FileManager.default.moveItem(at: readable, to: segment)
            throw error
        }
        try? FileManager.default.removeItem(at: readable)
    }

    // MARK: - Internals

    private static func concatenate(existing: URL, segment: URL, into destination: URL) async throws {
        let sources = [AVURLAsset(url: existing), AVURLAsset(url: segment)]
        // A session is placed after the previous session's video: that is the movie timeline.
        // A per-media cursor would instead put the new audio at 0 when the earlier file has no
        // audio track, playing the new sound over the old footage.
        var offsets: [CMTime] = []
        var cursor = CMTime.zero
        for source in sources {
            offsets.append(cursor)
            let tracks = try await source.loadTracks(withMediaType: .video)
            guard let videoTrack = tracks.first else { continue }
            cursor = CMTimeAdd(cursor, try await videoTrack.load(.timeRange).duration)
        }
        let videoDuration = cursor
        guard videoDuration > .zero else {
            throw LocalRecordingError.writerFailed(
                "cannot append to \(existing.lastPathComponent): it holds no video track")
        }

        let composition = AVMutableComposition()
        for mediaType in [AVMediaType.video, AVMediaType.audio] {
            var destinationTrack: AVMutableCompositionTrack?
            for (index, source) in sources.enumerated() {
                let tracks = try await source.loadTracks(withMediaType: mediaType)
                guard let sourceTrack = tracks.first else { continue }
                let range = try await sourceTrack.load(.timeRange)
                guard range.duration > .zero else { continue }
                if destinationTrack == nil {
                    destinationTrack = composition.addMutableTrack(
                        withMediaType: mediaType,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                guard let destinationTrack else { continue }
                do {
                    try destinationTrack.insertTimeRange(
                        CMTimeRange(start: .zero, duration: range.duration),
                        of: sourceTrack,
                        at: offsets[index]
                    )
                } catch {
                    throw LocalRecordingError.writerFailed(
                        "cannot append to the existing recording: \(error.localizedDescription)")
                }
                if mediaType == .video, destinationTrack.preferredTransform == .identity {
                    destinationTrack.preferredTransform = try await sourceTrack.load(.preferredTransform)
                }
            }
        }

        let outputFileType = fileType(for: destination)
        let merged = temporaryURL(near: destination, tag: "merge")
        try await export(composition, to: merged, fileType: outputFileType)

        let manager = FileManager.default
        do {
            if manager.fileExists(atPath: destination.path) {
                // Safe-save: the old movie is only gone once the merged one is in place.
                _ = try manager.replaceItemAt(destination, withItemAt: merged)
            } else {
                try manager.moveItem(at: merged, to: destination)
            }
        } catch {
            try? manager.removeItem(at: merged)
            throw LocalRecordingError.writerFailed(
                "cannot replace the recording with the appended movie: \(error.localizedDescription)")
        }
        Self.log.notice(
            "appended \(CMTimeGetSeconds(CMTimeSubtract(videoDuration, offsets[1])), privacy: .public) s to \(destination.lastPathComponent, privacy: .public) (now \(CMTimeGetSeconds(videoDuration), privacy: .public) s)")
    }

    private static func temporaryURL(near destination: URL, tag: String) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(tag)-\(UUID().uuidString).mov")
    }

    /// Exports `composition` to `url`. Passthrough keeps the encoded samples; it refuses when
    /// the sessions differ in codec or pixel size, which is what the second attempt is for.
    private static func export(
        _ composition: AVComposition,
        to url: URL,
        fileType: AVFileType
    ) async throws {
        var lastFailure = "no export preset accepts \(fileType.rawValue)"
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: composition, presetName: preset),
                  session.supportedFileTypes.contains(fileType)
            else { continue }
            try? FileManager.default.removeItem(at: url)
            session.outputURL = url
            session.outputFileType = fileType
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
            }
            if session.status == .completed { return }
            lastFailure = session.error?.localizedDescription
                ?? "export finished with status \(session.status.rawValue)"
            Self.log.error("append export with \(preset, privacy: .public) failed: \(lastFailure, privacy: .public)")
            try? FileManager.default.removeItem(at: url)
        }
        throw LocalRecordingError.writerFailed("cannot append the recording: \(lastFailure)")
    }
}
