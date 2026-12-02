import JitsiCore
import SwiftUI

/// The tile layout: one stage plus a filmstrip, built entirely from `MeetingSession` values.
public struct VideoGrid: View {
    private let model: MeetingSession
    private let filmstripHeight: CGFloat

    public init(model: MeetingSession, filmstripHeight: CGFloat = 108) {
        self.model = model
        self.filmstripHeight = filmstripHeight
    }

    /// A live screen share owns the stage, like the reference client: it carries text and
    /// slides that are unreadable in a filmstrip cell.
    private var stage: MeetingSession.Tile? {
        model.tiles.first(where: { $0.isScreenShare && $0.videoTrackID != nil })
            ?? model.tiles.first(where: { $0.isDominantSpeaker && $0.videoTrackID != nil })
            ?? model.tiles.first(where: { $0.videoTrackID != nil })
            ?? model.tiles.first
    }

    private var strip: [MeetingSession.Tile] {
        guard let stage else { return [] }
        return model.tiles.filter { $0.id != stage.id }
    }

    public var body: some View {
        VStack(spacing: 8) {
            stageTile
            if !strip.isEmpty {
                filmstrip
            }
        }
        .padding(8)
    }

    private var stageTile: some View {
        Group {
            if let stage {
                ZStack(alignment: .bottomLeading) {
                    TrackVideo(model: model, trackID: stage.videoTrackID, mirrored: stage.isLocal)
                    overlays(for: stage)
                        .padding(10)
                }
                .overlay { speakingRing(for: stage, cornerRadius: 12) }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                WaitingRoom()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filmstrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(strip) { tile in
                    ZStack(alignment: .bottomLeading) {
                        TrackVideo(model: model, trackID: tile.videoTrackID, mirrored: tile.isLocal)
                        overlays(for: tile)
                            .padding(6)
                    }
                    .overlay { speakingRing(for: tile, cornerRadius: 8) }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(width: filmstripHeight * 16 / 9, height: filmstripHeight)
                }
            }
        }
        .frame(height: filmstripHeight)
    }

    /// The green outline jitsi-meet puts around the active speaker. The level is already
    /// smoothed by the lib's 200 ms audio level events, so a simple threshold is enough.
    @ViewBuilder
    private func speakingRing(for tile: MeetingSession.Tile, cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(Color.green, lineWidth: 3)
            .opacity(tile.isSpeaking ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: tile.isSpeaking)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func overlays(for tile: MeetingSession.Tile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if tile.raisedHand && !tile.isScreenShare {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.yellow)
            }
            HStack(spacing: 6) {
                // A screen share carries no microphone or camera state of its own: the
                // sharer's audio belongs to the camera tile, so only the name is drawn.
                if tile.isScreenShare {
                    Image(systemName: "rectangle.on.rectangle")
                        .foregroundStyle(.white.opacity(0.9))
                } else {
                    if tile.audioMuted {
                        Image(systemName: "mic.slash.fill")
                            .foregroundStyle(.red)
                    } else {
                        AudioLevelMeter(level: tile.audioLevel)
                    }
                    if tile.videoMuted {
                        Image(systemName: "video.slash.fill")
                            .foregroundStyle(.red)
                    }
                }
                Text(tile.displayName)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                if !tile.isScreenShare, let quality = tile.connectionQuality {
                    Text(quality)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 2)
    }
}

/// Four segments filled by mic level, so a viewer sees who is audible even without the
/// speaking ring (e.g. in a crowded filmstrip). Public so a custom layout can reuse the
/// same affordance with `tile.audioLevel`.
public struct AudioLevelMeter: View {
    public let level: Double
    /// Height of the tallest bar in points; bar widths and spacing scale with it.
    public let height: CGFloat

    /// The 0...1 RMS these meters are fed sits around 0.01–0.02 for a quiet room and
    /// 0.02–0.15 while talking (measured on device). A linear split leaves every bar dark, so
    /// the top step is mapped to `fullScale` and the curve is square-rooted to lift the low end.
    public static let fullScale: Double = 0.1

    public init(level: Double, height: CGFloat = 10) {
        self.level = level
        self.height = max(height, 1)
    }

    public var body: some View {
        let normalized = Swift.min(Swift.max(level / Self.fullScale, 0), 1)
        let scaled = normalized.squareRoot()
        let factor = height / 10
        HStack(alignment: .bottom, spacing: 1.5 * factor) {
            ForEach(0..<4, id: \.self) { index in
                let threshold = Double(index + 1) / 4
                RoundedRectangle(cornerRadius: factor)
                    .fill(scaled >= threshold ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 2.5 * factor, height: (4 + CGFloat(index) * 2) * factor)
            }
        }
        .animation(.linear(duration: 0.1), value: scaled)
        .accessibilityHidden(true)
    }
}

private struct WaitingRoom: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.fill")
                .font(.system(size: 40))
            Text("Waiting for others to join")
                .font(.subheadline)
        }
        .foregroundStyle(.white.opacity(0.75))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
