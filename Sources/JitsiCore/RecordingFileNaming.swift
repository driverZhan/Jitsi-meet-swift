import Foundation

/// Which recorder produced the file. It is the middle segment of the file name.
public enum RecordingKind: String, Sendable, Equatable {
    /// The composited conference board (`LocalVideoRecorder`).
    case local = "recording"
    /// ReplayKit's WYSIWYG capture (`ScreenRecorder`).
    case screen = "screen"
}

/// Resolves where a recording is written and what it is called.
///
/// `<meetingID>-<kind>-<yyyyMMdd-HHmmss>.<ext>`: the meeting id comes first, so several
/// recordings of the same room group together in a file listing. A second recording started
/// in the same second gets `-2`, `-3`… appended, which is what makes "many recordings per
/// meeting" work without overwriting the previous file.
///
/// A fragmented recording (`fragmentInterval > 0`) is written straight to its final `.mov`:
/// its index is on disk while the writer runs, so a force-quit leaves a file that plays up to
/// the last flushed fragment. The legacy single-`moov` container is unplayable until
/// `finishWriting`, so it is written to `partial` (`….mp4.part`) and renamed only afterwards;
/// a crash therefore leaves a `.part` that `recoverablePartials(in:)` reports.
public struct RecordingFileNaming: Sendable {
    /// Prefix used when the caller has no meeting id (prejoin, engine-level recording).
    public static let defaultMeetingID = "meeting"
    /// Room names are user text; capping keeps the full name inside `NAME_MAX` with room for
    /// the timestamp and a duplicate counter.
    public static let maximumMeetingIDLength = 48
    /// How many same-second recordings the resolver tries before reusing the base name.
    static let maximumDuplicates = 100

    public let directory: URL
    public let meetingID: String
    public let kind: RecordingKind
    public let date: Date
    /// `mov` for a fragmented recording, `mp4` for the legacy single-`moov` one. See
    /// `fileExtension(forFragmentInterval:)`.
    public let fileExtension: String

    public init(
        directory: URL,
        meetingID: String?,
        kind: RecordingKind,
        date: Date = Date(),
        fileExtension: String = "mp4"
    ) {
        self.directory = directory
        self.meetingID = Self.sanitizedMeetingID(meetingID)
        self.kind = kind
        self.date = date
        self.fileExtension = fileExtension
    }

    /// Fragmented writing is only reliable in a QuickTime container: `AVAssetWriter`'s
    /// fragmented **MP4** fails at random under realtime load (`AVFoundationErrorDomain
    /// -11800` / `OSStatus -16341`) because a fragment boundary has to start on a sync sample,
    /// which the hardware encoder cannot guarantee while frames are late. MOV fragments accept
    /// any boundary, so crash-safe recording uses `.mov`. `fragmentInterval == 0` keeps the
    /// legacy single-`moov` `.mp4` (complete file, unplayable one after a crash).
    public static func fileExtension(forFragmentInterval fragmentInterval: TimeInterval) -> String {
        fragmentInterval > 0 ? "mov" : "mp4"
    }

    /// `Library/Caches`, the location used before the directory became configurable.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// The first free `(final, partial)` pair for this meeting and second.
    public func resolved(fileManager: FileManager = .default) -> (final: URL, partial: URL) {
        let base = "\(meetingID)-\(kind.rawValue)-\(Self.timestamp(for: date))"
        for offset in 0..<Self.maximumDuplicates {
            let name = offset == 0 ? base : "\(base)-\(offset + 1)"
            let final = directory.appendingPathComponent(name).appendingPathExtension(fileExtension)
            let partial = Self.partialURL(for: final)
            if !fileManager.fileExists(atPath: final.path),
               !fileManager.fileExists(atPath: partial.path) {
                return (final, partial)
            }
        }
        let final = directory.appendingPathComponent(base).appendingPathExtension(fileExtension)
        return (final, Self.partialURL(for: final))
    }

    /// The URL a recorder actually writes: the container decides the extension, so a caller
    /// that reuses a fixed `.mp4` name still ends up with a file whose extension matches its
    /// content. `stop()` returns this URL, not the one passed in.
    public static func outputURL(_ outputURL: URL, fragmentInterval: TimeInterval) -> URL {
        let ext = fileExtension(forFragmentInterval: fragmentInterval)
        guard outputURL.pathExtension.lowercased() != ext else { return outputURL }
        return outputURL.deletingPathExtension().appendingPathExtension(ext)
    }

    /// `x.mp4` / `x.mov` → `x.mp4.part`, in the same directory so the final rename is atomic.
    public static func partialURL(for final: URL) -> URL {
        URL(fileURLWithPath: final.path + ".part")
    }

    /// The URL the writer should be created with.
    ///
    /// Fragmented output goes straight to `final`: the moov/moof index is on disk while the
    /// writer runs, so the file is already playable — and `.part` is an extension
    /// `AVFoundation` refuses to open (`-11828 Cannot Open`), which made a force-quit look like
    /// no recording was produced at all. Only the single-`moov` container is hidden behind
    /// `.part`, because it is unplayable until `finishWriting` and the suffix marks it as a
    /// salvageable, unfinished file.
    public static func writingURL(_ final: URL, fragmentInterval: TimeInterval) -> URL {
        fragmentInterval > 0 ? final : partialURL(for: final)
    }

    /// `.part` files an interrupted recording left behind, newest first. The recorder keeps
    /// them on purpose: a finished single-`moov` file is renamed to `.mp4`, so anything still
    /// `.part` did not complete and is a recovery candidate rather than a product file.
    /// Fragmented recordings never appear here — they are written under their final `.mov`
    /// name and stay playable after a crash.
    public static func recoverablePartials(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        let contents = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        )) ?? []
        return contents
            .filter { $0.lastPathComponent.hasSuffix(".part") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Filesystem-safe but still recognisable: percent-decoded (room names are stored
    /// percent-encoded), every run of reserved characters collapsed to one `-`, capped.
    public static func sanitizedMeetingID(_ meetingID: String?) -> String {
        let decoded = meetingID?.removingPercentEncoding ?? meetingID ?? ""
        let normalized = decoded.precomposedStringWithCompatibilityMapping
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

        var scalars = String.UnicodeScalarView()
        var pendingSeparator = false
        for scalar in normalized.unicodeScalars {
            if allowed.contains(scalar) {
                if pendingSeparator, !scalars.isEmpty { scalars.append("-") }
                pendingSeparator = false
                scalars.append(scalar)
            } else {
                pendingSeparator = true
            }
        }

        var result = String(scalars)
        if result.count > maximumMeetingIDLength {
            result = String(result.prefix(maximumMeetingIDLength))
            while result.hasSuffix("-") { result.removeLast() }
        }
        return result.isEmpty ? defaultMeetingID : result
    }

    private static func timestamp(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
