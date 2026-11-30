import CoreVideo
import Foundation

/// Clockwise rotation the display has to apply to a frame to make it upright.
public enum VideoRotation: Int, Sendable {
    case none = 0
    case clockwise = 90
    case upsideDown = 180
    case counterClockwise = 270
}

/// A decoded/encoded video frame handed from the media backend to the renderer.
/// Declared in the core layer so the public API can expose frame streams without
/// depending on the media module.
public struct VideoPixelFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    /// Presentation time in the RTP clock, microseconds.
    public let timestampUs: Int64
    public let rotation: VideoRotation

    public init(pixelBuffer: CVPixelBuffer, timestampUs: Int64, rotation: VideoRotation = .none) {
        self.pixelBuffer = pixelBuffer
        self.timestampUs = timestampUs
        self.rotation = rotation
    }
}

public typealias TrackID = String
public typealias ParticipantID = String
public typealias ConferenceName = String

public enum MediaType: String, Sendable, CaseIterable {
    case audio
    case video
}

/// AV moderation also covers screen share, which is not a capturable `MediaType` here.
public enum AVModerationMediaType: String, Sendable, CaseIterable {
    case audio
    case video
    case desktop

    public var mediaType: MediaType? {
        switch self {
        case .audio: return .audio
        case .video: return .video
        case .desktop: return nil
        }
    }
}

public enum VideoType: String, Sendable {
    case camera
    case desktop
    case noVideo = ""
}

public enum ConnectionStatus: String, Sendable {
    case idle
    case connecting
    case connected
    case disconnected
    case error
}

public enum ParticipantRole: String, Sendable {
    case owner
    case moderator
    case participant
    case visitor
    case none
}

/// Codec support reported to the JS layer; must mirror the linked libwebrtc build.
public struct MediaCapabilities: Sendable {
    public var videoCodecs: [String]
    public var audioCodecs: [String]
    public var supportsSimulcast: Bool
    public var supportsDataChannel: Bool

    public init(
        videoCodecs: [String] = ["vp8", "vp9", "h264"],
        audioCodecs: [String] = ["opus"],
        supportsSimulcast: Bool = true,
        supportsDataChannel: Bool = true
    ) {
        self.videoCodecs = videoCodecs
        self.audioCodecs = audioCodecs
        self.supportsSimulcast = supportsSimulcast
        self.supportsDataChannel = supportsDataChannel
    }

    public static let `default` = MediaCapabilities()
}

public struct DeviceDescriptor: Sendable, Equatable {
    public var id: String
    public var kind: MediaType
    public var label: String
    public var facing: CameraFacing

    public enum CameraFacing: String, Sendable {
        case unspecified
        case user
        case environment
    }

    public init(id: String, kind: MediaType, label: String, facing: CameraFacing = .unspecified) {
        self.id = id
        self.kind = kind
        self.label = label
        self.facing = facing
    }
}

public struct TrackSnapshot: Sendable, Equatable {
    public var id: TrackID
    public var mediaType: MediaType
    public var isLocal: Bool
    public var muted: Bool
    public var videoType: VideoType
    /// Remote SSRC, used to match WebRTC `inbound-rtp` stats to this participant's track.
    public var ssrc: Int?
    public var deviceID: String?
    public var label: String

    public init(
        id: TrackID,
        mediaType: MediaType,
        isLocal: Bool,
        muted: Bool = false,
        videoType: VideoType = .noVideo,
        ssrc: Int? = nil,
        deviceID: String? = nil,
        label: String = ""
    ) {
        self.id = id
        self.mediaType = mediaType
        self.isLocal = isLocal
        self.muted = muted
        self.videoType = videoType
        self.ssrc = ssrc
        self.deviceID = deviceID
        self.label = label
    }
}

public struct ParticipantSnapshot: Sendable, Equatable {
    public var id: ParticipantID
    public var displayName: String
    public var role: ParticipantRole
    public var isLocal: Bool
    public var raisedHand: Bool
    public var tracks: [TrackSnapshot]
    /// Published with the `avatar-url` presence command. Nil when the participant has not
    /// shared one; jitsi-meet clients that log in with a JWT take the avatar from the token.
    public var avatarURL: String?
    /// Published with the `email` presence command.
    public var email: String?
    /// Presence properties (`jitsi_participant_*`), accumulated from
    /// `PARTICIPANT_PROPERTY_CHANGED`. Values are arbitrary JSON because the lib accepts
    /// both strings and string arrays.
    public var properties: [String: JSONValue]
    /// Full MUC JID (`id@room/resource`). Remote participants only; the local participant
    /// is not in the conference map, so this stays empty for it.
    public var jid: String
    /// JID of the XMPP connection the participant used, when the lib exposes it. Two
    /// participants can share one connection (linked devices, bots).
    public var connectionJID: String?
    /// MUC presence status (`online`, `busy`, …) as published by the client.
    public var status: String
    /// Set when the participant is a bot; the value is the deployment's bot type.
    public var botType: String?
    /// The stats id used by the bridge (`colibri`), which can differ from the MUC id.
    public var statsID: String
    /// Joined without audio (silent participant).
    public var isSilent: Bool
    /// This participant is replacing someone else in the meeting.
    public var isReplacing: Bool
    /// This participant is about to be replaced and removed from the meeting.
    public var isReplaced: Bool
    /// Hidden participants (recorders, bots) are excluded from the UI grids.
    public var isHidden: Bool
    /// Muted state for the participant's audio, derived from its audio tracks with the
    /// same fold lib-jitsi-meet uses: true when every track is muted, and also true while
    /// no audio track is known yet (presence can arrive before source signaling).
    public var isAudioMuted: Bool
    /// Muted state for the participant's video, folded the same way.
    public var isVideoMuted: Bool

    public init(
        id: ParticipantID,
        displayName: String,
        role: ParticipantRole = .participant,
        isLocal: Bool = false,
        raisedHand: Bool = false,
        tracks: [TrackSnapshot] = [],
        avatarURL: String? = nil,
        email: String? = nil,
        properties: [String: JSONValue] = [:],
        jid: String = "",
        connectionJID: String? = nil,
        status: String = "",
        botType: String? = nil,
        statsID: String = "",
        isSilent: Bool = false,
        isReplacing: Bool = false,
        isReplaced: Bool = false,
        isHidden: Bool = false,
        isAudioMuted: Bool = false,
        isVideoMuted: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.isLocal = isLocal
        self.raisedHand = raisedHand
        self.tracks = tracks
        self.avatarURL = avatarURL
        self.email = email
        self.properties = properties
        self.jid = jid
        self.connectionJID = connectionJID
        self.status = status
        self.botType = botType
        self.statsID = statsID
        self.isSilent = isSilent
        self.isReplacing = isReplacing
        self.isReplaced = isReplaced
        self.isHidden = isHidden
        self.isAudioMuted = isAudioMuted
        self.isVideoMuted = isVideoMuted
    }
}

/// How long a participant has dominated the audio mix, as tracked by the lib's
/// `SpeakerStatsCollector`. The lib returns milliseconds; the SDK exposes seconds.
public struct SpeakerStats: Sendable, Equatable {
    public struct FaceLandmark: Sendable, Equatable {
        public var duration: Double
        public var faceExpression: String

        public init(duration: Double = 0, faceExpression: String = "") {
            self.duration = duration
            self.faceExpression = faceExpression
        }
    }

    public var participantID: ParticipantID
    public var displayName: String
    public var isLocal: Bool
    public var isDominantSpeaker: Bool
    /// Seconds since the participant joined, accumulated across dominant-speaker turns.
    public var totalDominantSpeakerTime: TimeInterval
    /// True once the participant left; the collector keeps the row for the report.
    public var hasLeft: Bool
    public var faceLandmarks: [FaceLandmark]

    public init(
        participantID: ParticipantID,
        displayName: String = "",
        isLocal: Bool = false,
        isDominantSpeaker: Bool = false,
        totalDominantSpeakerTime: TimeInterval = 0,
        hasLeft: Bool = false,
        faceLandmarks: [FaceLandmark] = []
    ) {
        self.participantID = participantID
        self.displayName = displayName
        self.isLocal = isLocal
        self.isDominantSpeaker = isDominantSpeaker
        self.totalDominantSpeakerTime = totalDominantSpeakerTime
        self.hasLeft = hasLeft
        self.faceLandmarks = faceLandmarks
    }
}

/// A user waiting in the lobby. Lobby events carry deltas, so the JS facade emits the
/// merged row; an update without a display name keeps the one learned on join.
public struct LobbyUser: Sendable, Equatable {
    public var id: ParticipantID
    public var displayName: String
    public var email: String?
    public var avatarURL: String?

    public init(
        id: ParticipantID,
        displayName: String = "",
        email: String? = nil,
        avatarURL: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.email = email
        self.avatarURL = avatarURL
    }
}

/// A breakout room as published by the deployment's `breakout_rooms` component. The name is
/// the component's subject; clients never invent room names.
public struct BreakoutRoom: Sendable, Equatable {
    public var id: String
    /// Full MUC JID (`id@breakout.example.org`), the handle used to move participants.
    public var jid: String
    public var name: String
    public var isMainRoom: Bool
    public var participants: [BreakoutRoomParticipant]

    public init(
        id: String,
        jid: String,
        name: String,
        isMainRoom: Bool = false,
        participants: [BreakoutRoomParticipant] = []
    ) {
        self.id = id
        self.jid = jid
        self.name = name
        self.isMainRoom = isMainRoom
        self.participants = participants
    }
}

public struct BreakoutRoomParticipant: Sendable, Equatable {
    public var jid: String
    public var displayName: String
    public var role: ParticipantRole

    public init(jid: String, displayName: String = "", role: ParticipantRole = .participant) {
        self.jid = jid
        self.displayName = displayName
        self.role = role
    }
}

/// Capability and current room list. `isSupported` is false when the deployment has no
/// breakout component; the management calls then throw instead of silently doing nothing.
public struct BreakoutRoomsState: Sendable, Equatable {
    public var isSupported: Bool
    /// The component declares support for the `rename` action.
    public var canRename: Bool
    /// This endpoint is in a breakout room rather than the main room.
    public var isBreakoutRoom: Bool
    /// Main room JID, set while in a breakout room; nil in the main room.
    public var mainRoomJID: String?
    public var rooms: [BreakoutRoom]
    public var roomCounter: Int

    public init(
        isSupported: Bool = false,
        canRename: Bool = false,
        isBreakoutRoom: Bool = false,
        mainRoomJID: String? = nil,
        rooms: [BreakoutRoom] = [],
        roomCounter: Int = 0
    ) {
        self.isSupported = isSupported
        self.canRename = canRename
        self.isBreakoutRoom = isBreakoutRoom
        self.mainRoomJID = mainRoomJID
        self.rooms = rooms
        self.roomCounter = roomCounter
    }
}

public struct RecordingOptions: Sendable {
    public enum Mode: String, Sendable {
        case stream
        case file
    }

    public var mode: Mode
    public var youTubeStreamKey: String?

    public init(mode: Mode, youTubeStreamKey: String? = nil) {
        self.mode = mode
        self.youTubeStreamKey = youTubeStreamKey
    }
}

/// Who starts muted when they join the room. A moderator writes it to the room; clients
/// read it back through `JitsiConference.startMutedPolicy` and apply it to their first capture.
public struct StartMutedPolicy: Sendable, Equatable {
    public var audio: Bool
    public var video: Bool

    public init(audio: Bool = false, video: Bool = false) {
        self.audio = audio
        self.video = video
    }
}

/// Identity the local participant publishes to the room.
///
/// `displayName` travels in the MUC presence `nick` element. `email` and `avatarURL` use the
/// `email` / `avatar-url` presence commands the jitsi-meet clients subscribe to. A participant
/// authenticated by JWT keeps the token's identity for those two fields on the receiving side,
/// because the token is authoritative there. `extras` become `jitsi_participant_<key>` presence
/// extensions, which every jitsi-meet client exposes through `getProperty(key)`.
public struct UserInfo: Sendable, Equatable {
    public var displayName: String
    public var email: String?
    public var avatarURL: String?
    /// Extra presence extensions. Keys must be valid XML element name tails (ASCII letter or
    /// underscore first, then letters, digits, `_`, `-`, `.`); `joinConference` rejects
    /// anything else instead of emitting a malformed stanza.
    public var extras: [String: String]

    public init(
        displayName: String,
        email: String? = nil,
        avatarURL: String? = nil,
        extras: [String: String] = [:]
    ) {
        self.displayName = displayName
        self.email = email
        self.avatarURL = avatarURL
        self.extras = extras
    }
}

public struct ConferenceOptions: Sendable {
    public var name: ConferenceName
    /// Nickname, avatar and other identity published with the join presence.
    public var userInfo: UserInfo
    public var enableE2EE: Bool
    /// Room password. Empty/nil for open rooms; with lobby enabled the same password is
    /// also the way a participant skips the waiting room.
    public var password: String?
    public var configOverwrite: [String: JSONValue]
    public var connectionOptions: JSONValue

    public init(
        name: ConferenceName,
        userInfo: UserInfo,
        enableE2EE: Bool = false,
        password: String? = nil,
        configOverwrite: [String: JSONValue] = [:],
        connectionOptions: JSONValue = .object([:])
    ) {
        self.name = Self.normalizedRoomName(name)
        self.userInfo = userInfo
        self.enableE2EE = enableE2EE
        self.password = password
        self.configOverwrite = configOverwrite
        self.connectionOptions = connectionOptions
    }

    /// lib-jitsi-meet treats the name as an XMPP MUC node and throws
    /// "Invalid conference name" for anything containing an uppercase letter. jitsi-meet
    /// normalizes the room taken from the URL before joining (percent-decode → NFKC →
    /// lowercase → percent-encode), so a room copied from a browser URL has to land on the
    /// same MUC instead of failing locally.
    public static func normalizedRoomName(_ name: ConferenceName) -> ConferenceName {
        var room = name.removingPercentEncoding ?? name
        room = room.precomposedStringWithCompatibilityMapping.lowercased()
        return room.addingPercentEncoding(withAllowedCharacters: roomNameAllowedCharacters) ?? room
    }

    /// `encodeURIComponent`'s unreserved set: alphanumerics plus `-_.!~*'()`.
    private static let roomNameAllowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-_.!~*'()")
        return set
    }()

    /// A copy addressed at an explicit room JID. Breakout rooms live on the component's own
    /// MUC (`id@breakout.example.org`); lib-jitsi-meet builds the room JID as
    /// `name@customDomain`, so the JID has to be split. Passing it whole would produce
    /// `id@breakout.example.org@muc.example.org`.
    public func room(atJID jid: String) throws -> ConferenceOptions {
        let parts = jid.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw JitsiError.invalidArgument("room JID must be node@domain")
        }
        var copy = self
        copy.name = Self.normalizedRoomName(String(parts[0]))
        copy.configOverwrite["customDomain"] = .string(String(parts[1]))
        return copy
    }
}

public struct ConnectionOptions: Sendable {
    public var serviceUrl: String
    public var hosts: Hosts
    public var token: String?
    public var credentials: Credentials?
    /// ICE configuration lib-jitsi-meet uses for peer-to-peer calls (two participants).
    public var p2p: P2PConfiguration
    /// Which signaling endpoint(s) to use. `.auto` (the default) derives both the WebSocket
    /// and BOSH forms of `serviceUrl` and races them; the first to reach
    /// `CONNECTION_ESTABLISHED` wins and the other attempt is disconnected.
    public var transport: ServerAddress.Transport
    /// Deadline for the whole connect attempt, in seconds; `nil` leaves it to Strophe and the
    /// socket. The deadline only decides the call's result — on timeout every attempt is
    /// closed, so a socket that would have come up late can no longer outlive a failed call.
    public var connectTimeout: TimeInterval?

    /// Every endpoint `connect()` should try, in priority order. A pinned transport also
    /// normalises the endpoint, so a WebSocket URL pinned to `.bosh` connects to the
    /// deployment's `http-bind` instead of silently ignoring the choice.
    public var serviceUrls: [String] {
        switch transport {
        case .websocket:
            return [ServerAddress(serviceUrl, transport: .websocket).serviceUrl]
        case .bosh:
            return [ServerAddress(serviceUrl, transport: .bosh).serviceUrl]
        case .auto:
            let websocket = ServerAddress(serviceUrl, transport: .websocket).serviceUrl
            let bosh = ServerAddress(serviceUrl, transport: .bosh).serviceUrl
            return websocket == bosh ? [websocket] : [websocket, bosh]
        }
    }

    /// Peer-to-peer ICE servers.
    ///
    /// lib-jitsi-meet falls back to `stun:meet-jit-si-turnrelay.jitsi.net:443` when no list is
    /// supplied. That default is unreachable from mainland China and from private deployments,
    /// and it discloses the device's public address to a third party, so this SDK sends an
    /// explicit (empty by default) list instead. With no STUN server ICE gathers host
    /// candidates only; peers that cannot reach each other directly fall back to the
    /// conference bridge, which is the normal multi-party path anyway. Point this at your own
    /// STUN/TURN deployment when direct connections matter.
    public struct P2PConfiguration: Sendable {
        public enum TransportPolicy: String, Sendable {
            case all
            case relay
        }

        /// Zero or more `stun:` / `turn:` URLs.
        public var stunServers: [String]
        /// `relay` gathers only relayed candidates, which forces media through TURN.
        public var iceTransportPolicy: TransportPolicy?

        public init(stunServers: [String] = [], iceTransportPolicy: TransportPolicy? = nil) {
            self.stunServers = stunServers
            self.iceTransportPolicy = iceTransportPolicy
        }
    }

    public struct Hosts: Sendable {
        public var domain: String
        public var muc: String
        /// XMPP domain used for anonymous login. jitsi-meet deployments with
        /// `hosts.anonymousdomain` (meet.jit.si uses `guest.meet.jit.si`) require it, or
        /// Strophe tries to authenticate against the authenticated-only main domain.
        public var anonymousdomain: String?
        public var bridge: String?

        public init(
            domain: String,
            muc: String,
            anonymousdomain: String? = nil,
            bridge: String? = nil
        ) {
            self.domain = domain
            self.muc = muc
            self.anonymousdomain = anonymousdomain
            self.bridge = bridge
        }
    }

    public struct Credentials: Sendable {
        public var username: String
        public var password: String

        public init(username: String, password: String) {
            self.username = username
            self.password = password
        }
    }

    public init(
        serviceUrl: String,
        hosts: Hosts,
        token: String? = nil,
        credentials: Credentials? = nil,
        p2p: P2PConfiguration = P2PConfiguration(),
        transport: ServerAddress.Transport = .auto,
        connectTimeout: TimeInterval? = 60
    ) {
        self.serviceUrl = serviceUrl
        self.hosts = hosts
        self.token = token
        self.credentials = credentials
        self.p2p = p2p
        self.transport = transport
        self.connectTimeout = connectTimeout
    }
}

/// Passthrough for the JS objects whose shape the SDK does not model yet.
public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from data: Data) throws {
        self = try JSONValue.decode(JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    public var encoded: Data {
        get throws { try JSONSerialization.data(withJSONObject: nsObject, options: [.fragmentsAllowed]) }
    }

    /// Bridged through `NSJSONSerialization` rather than `JSONEncoder`, because JS payloads
    /// arriving from `JSValue` are already Foundation objects.
    internal var nsObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map(\.nsObject)
        case .object(let v): return v.mapValues(\.nsObject)
        }
    }

    private static func decode(_ raw: Any) throws -> JSONValue {
        switch raw {
        case is NSNull: return .null
        case let v as Bool: return .bool(v)
        case let v as NSNumber: return .number(v.doubleValue)
        case let v as String: return .string(v)
        case let v as [Any]: return .array(try v.map(decode))
        case let v as [String: Any]: return .object(try v.mapValues(decode))
        default: throw JSONDecodingError(debugDescription: "unsupported JSON leaf: \(String(describing: raw))")
        }
    }

    public struct JSONDecodingError: Error {
        public var debugDescription: String

        public init(debugDescription: String) {
            self.debugDescription = debugDescription
        }
    }
}

/// Combines the raw lib `remoteStats.stats` payload with per-track figures from WebRTC
/// `getStats()` records, so one observer callback can paint the same panel the reference
/// client shows: quality, bitrate and loss from the lib, resolution, frame rate, codec and
/// SSRC from the peer connection. The result keeps every key of the raw payload and only
/// appends keys for which a matching track was found.
public enum ParticipantStatsMerger {
    public static func merge(
        raw: JSONValue,
        statistics: JSONValue?,
        tracks: [TrackSnapshot]
    ) -> JSONValue {
        var entries = raw.objectValue
        guard let statistics else { return .object(entries) }

        let records = statistics["records"]?.arrayValue ?? []
        var codecs: [String: String] = [:]
        for record in records where record["type"]?.stringValue == "codec" {
            if let id = record["id"]?.stringValue, let mime = record["mimeType"]?.stringValue {
                codecs[id] = mime
            }
        }

        let wanted = Dictionary(
            tracks.compactMap { track -> (Int, TrackSnapshot)? in
                guard let ssrc = track.ssrc else { return nil }
                return (ssrc, track)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var matchedAudio = false
        var matchedVideo = false
        for record in records where record["type"]?.stringValue == "inbound-rtp" {
            let ssrc = record["ssrc"]?.intValue
                ?? record["ssrc"]?.stringValue.flatMap(Int.init)
            guard let ssrc, let track = wanted[ssrc] else { continue }
            let codec = record["codecId"]?.stringValue.flatMap { codecs[$0] }

            if track.mediaType == .audio {
                entries["audioSsrc"] = .number(Double(ssrc))
                if let codec { entries["audioCodec"] = .string(shortCodec(codec)) }
                matchedAudio = true
            } else {
                entries["videoSsrc"] = .number(Double(ssrc))
                if let codec { entries["videoCodec"] = .string(shortCodec(codec)) }
                if let width = record["frameWidth"]?.intValue,
                   let height = record["frameHeight"]?.intValue {
                    entries["resolution"] = .object([
                        "width": .number(Double(width)),
                        "height": .number(Double(height))
                    ])
                }
                if let fps = record["framesPerSecond"]?.doubleValue {
                    entries["frameRate"] = .number(fps)
                }
                matchedVideo = true
            }
            if matchedAudio && matchedVideo { break }
        }
        return .object(entries)
    }

    /// "audio/opus" → "opus", "video/VP8" → "VP8".
    private static func shortCodec(_ mime: String) -> String {
        mime.split(separator: "/").last.map(String.init) ?? mime
    }
}

