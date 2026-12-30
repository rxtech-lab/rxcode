import Foundation
import RxCodeCore

// MARK: - Screen sharing and remote control

/// A display the phone can watch.
public struct ScreenShareDisplay: Codable, Sendable, Hashable, Identifiable {
    public let id: UInt32
    public let name: String
    /// Size in points.
    public let width: Int
    public let height: Int

    public init(id: UInt32, name: String, width: Int, height: Int) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
    }
}

/// Mobile → desktop: start, steer or stop watching the Mac's screen.
public struct ScreenShareRequestPayload: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case start
        /// Separate action so older Macs never start sharing an entire display.
        case startComputerUse
        case stop
        /// Sent while the viewer is open so the Mac ends abandoned sessions.
        case keepAlive
        case selectDisplay
        case setResolution
        case wakeScreen
        case requestControl
        case releaseControl
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Action(rawValue: raw) ?? .unsupported
        }
    }

    public let action: Action
    /// Stable across retries of one viewer's start request. Older viewers omit it.
    public let viewerID: UUID?
    public let computerUseStreamID: UUID?
    /// The session the action applies to. `nil` on `start`.
    public let sessionID: UUID?
    public let displayID: UInt32?
    /// Longest edge of a frame, in pixels.
    public let maxDimension: Int?
    public let adaptiveResolution: Bool?
    public let framesPerSecond: Double?
    /// The agent whose work the user is watching, for the Mac's indicator.
    public let agentID: UUID?

    public init(
        action: Action,
        computerUseStreamID: UUID? = nil,
        sessionID: UUID? = nil,
        displayID: UInt32? = nil,
        maxDimension: Int? = nil,
        adaptiveResolution: Bool? = nil,
        framesPerSecond: Double? = nil,
        agentID: UUID? = nil,
        viewerID: UUID? = nil
    ) {
        self.action = action
        self.computerUseStreamID = computerUseStreamID
        self.viewerID = viewerID
        self.sessionID = sessionID
        self.displayID = displayID
        self.maxDimension = maxDimension
        self.adaptiveResolution = adaptiveResolution
        self.framesPerSecond = framesPerSecond
        self.agentID = agentID
    }
}

/// Desktop → mobile: where a screen-sharing session stands.
public struct ScreenShareStatePayload: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case starting
        case active
        case stopped
        /// The Mac's Remote Access settings don't allow this.
        case denied
        case failed

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .failed
        }
    }

    /// Echoed even when a start is denied, so late replies cannot replace a new viewer.
    public let viewerID: UUID?
    public let sessionID: UUID?
    public let status: Status
    public let controlGranted: Bool
    /// Older hosts omit this capability. Waking does not grant pointer or keyboard access.
    public let canWakeScreen: Bool?
    public let displays: [ScreenShareDisplay]
    public let activeDisplayID: UInt32?
    /// Current longest-edge limit. Older hosts omit this field.
    public let captureMaxDimension: Int?
    public let targetFramesPerSecond: Int?
    public let message: String?

    public init(
        sessionID: UUID?,
        status: Status,
        controlGranted: Bool = false,
        canWakeScreen: Bool? = nil,
        displays: [ScreenShareDisplay] = [],
        activeDisplayID: UInt32? = nil,
        captureMaxDimension: Int? = nil,
        targetFramesPerSecond: Int? = nil,
        message: String? = nil,
        viewerID: UUID? = nil
    ) {
        self.viewerID = viewerID
        self.sessionID = sessionID
        self.status = status
        self.controlGranted = controlGranted
        self.canWakeScreen = canWakeScreen
        self.displays = displays
        self.activeDisplayID = activeDisplayID
        self.captureMaxDimension = captureMaxDimension
        self.targetFramesPerSecond = targetFramesPerSecond
        self.message = message
    }
}

/// Desktop → mobile: one JPEG frame of the shared display.
public struct ScreenFramePayload: Codable, Sendable {
    public let sessionID: UUID
    public let seq: UInt64
    public let displayID: UInt32
    public let jpeg: Data
    /// Pixel size of the JPEG.
    public let width: Int
    public let height: Int
    /// Pointer position as fractions of the display, top-left origin.
    public let cursorX: Double?
    public let cursorY: Double?
    public let capturedAt: Date

    public init(
        sessionID: UUID,
        seq: UInt64,
        displayID: UInt32,
        jpeg: Data,
        width: Int,
        height: Int,
        cursorX: Double? = nil,
        cursorY: Double? = nil,
        capturedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.displayID = displayID
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.capturedAt = capturedAt
    }
}

/// Mobile → desktop: a frame arrived. The Mac keeps only a couple of frames in
/// flight, so a slow link drops frames instead of queueing seconds of video.
public struct ScreenFrameAckPayload: Codable, Sendable {
    public let sessionID: UUID
    public let seq: UInt64

    public init(sessionID: UUID, seq: UInt64) {
        self.sessionID = sessionID
        self.seq = seq
    }
}

/// Mobile → desktop: pointer and keyboard input for a session with control.
/// Coordinates are fractions of the shared display, top-left origin.
public struct RemoteInputPayload: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case click
        case doubleClick
        case rightClick
        case move
        case drag
        case scroll
        case text
        case key
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unsupported
        }
    }

    public let sessionID: UUID
    /// Increases per event so a duplicate delivery is applied once.
    public let seq: UInt64
    /// The display visible when the viewer generated this input.
    public let displayID: UInt32?
    public let kind: Kind
    public let x: Double?
    public let y: Double?
    public let toX: Double?
    public let toY: Double?
    /// Scroll distance in points; positive scrolls content up/left.
    public let deltaX: Double?
    public let deltaY: Double?
    public let text: String?
    /// A key combination such as `cmd+t` or `return`; see `RemoteKey`.
    public let key: String?

    public init(
        sessionID: UUID,
        seq: UInt64,
        kind: Kind,
        displayID: UInt32? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        text: String? = nil,
        key: String? = nil
    ) {
        self.sessionID = sessionID
        self.seq = seq
        self.displayID = displayID
        self.kind = kind
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.text = text
        self.key = key
    }

    /// Longest text a single event may type.
    public static let textLimit = 2000

    /// Whether every coordinate is a finite fraction and the text fits.
    public var isWellFormed: Bool {
        let fractions = [x, y, toX, toY].compactMap { $0 }
        guard fractions.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return false }
        let deltas = [deltaX, deltaY].compactMap { $0 }
        guard deltas.allSatisfy({ $0.isFinite && abs($0) <= 5000 }) else { return false }
        if let text, text.count > Self.textLimit { return false }
        switch kind {
        case .click, .doubleClick, .rightClick, .move: return x != nil && y != nil
        case .drag: return x != nil && y != nil && toX != nil && toY != nil
        case .scroll: return deltaX != nil || deltaY != nil
        case .text: return !(text ?? "").isEmpty
        case .key: return key.flatMap(RemoteKey.parse) != nil
        case .unsupported: return false
        }
    }
}
