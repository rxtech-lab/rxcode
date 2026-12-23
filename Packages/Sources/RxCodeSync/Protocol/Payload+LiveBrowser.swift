import Foundation
import RxCodeCore

public typealias BrowserMarker = RxCodeCore.BrowserMarker

/// A marker never travels separately from the image that confirmed it.
public struct BrowserFrame: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let tabID: UUID
    public let pageRevision: UInt64
    public let frameNumber: UInt64
    public let title: String
    public let image: Data
    public let capturedAt: Date
    public let marker: BrowserMarker?

    public init(sessionID: UUID, tabID: UUID, pageRevision: UInt64, frameNumber: UInt64,
                title: String, image: Data, capturedAt: Date = .now, marker: BrowserMarker? = nil) {
        self.sessionID = sessionID
        self.tabID = tabID
        self.pageRevision = pageRevision
        self.frameNumber = frameNumber
        self.title = title
        self.image = image
        self.capturedAt = capturedAt
        self.marker = marker
    }
}

public struct BrowserSubscription: Codable, Equatable, Sendable {
    public let id: UUID
    /// Monotonic across reconnects on this viewer. Stops can overtake starts.
    public let generation: UInt64
    public let workspaceID: String
    public let agentID: UUID
    public let threadID: String

    public init(generation: UInt64, workspaceID: String, agentID: UUID, threadID: String) {
        self.id = UUID()
        self.generation = generation
        self.workspaceID = workspaceID
        self.agentID = agentID
        self.threadID = threadID
    }
}

public struct BrowserFeedRequest: Codable, Equatable, Sendable {
    public enum Action: Codable, Equatable, Sendable {
        case start, keepAlive, stop, acknowledge(UInt64)
    }

    public let subscription: BrowserSubscription
    public let action: Action

    public init(_ subscription: BrowserSubscription, _ action: Action) {
        self.subscription = subscription
        self.action = action
    }
}

public struct BrowserFeedUpdate: Codable, Equatable, Sendable {
    public let subscriptionID: UUID
    /// A missing image ends this subscription. Opening a new tab needs a fresh subscription.
    public let frame: BrowserFrame?

    public init(subscriptionID: UUID, frame: BrowserFrame?) {
        self.subscriptionID = subscriptionID
        self.frame = frame
    }
}

/// One subscription follows one tab. A new subscription is required for a
/// replacement tab, even if the thread and paired computer have not changed.
public struct BrowserFrameReceiver: Sendable {
    public let subscriptionID: UUID
    public private(set) var latest: BrowserFrame?

    public init(subscriptionID: UUID) {
        self.subscriptionID = subscriptionID
    }

    public mutating func accept(_ update: BrowserFeedUpdate) -> Bool {
        guard subscriptionID == update.subscriptionID, let frame = update.frame, !frame.image.isEmpty else {
            return false
        }
        if let latest {
            guard frame.sessionID == latest.sessionID, frame.tabID == latest.tabID,
                  frame.pageRevision >= latest.pageRevision, frame.frameNumber > latest.frameNumber else {
                return false
            }
        }
        latest = frame
        return true
    }
}
