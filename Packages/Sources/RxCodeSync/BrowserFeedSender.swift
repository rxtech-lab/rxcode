import Foundation

/// A paired device gets one read-only viewer. While a frame awaits display,
/// replace the pending frame and its marker together. The lease bounds capture
/// time if the phone disappears without sending a stop.
@MainActor
public final class BrowserFeedSender {
    public let subscription: BrowserSubscription
    private var producer: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var inFlight: UInt64?
    private var pending: BrowserFrame?
    private let send: @MainActor (BrowserFeedUpdate) async -> Void
    private let ended: @MainActor () -> Void

    public init(subscription: BrowserSubscription, frames: AsyncStream<BrowserFrame>,
                send: @escaping @MainActor (BrowserFeedUpdate) async -> Void,
                ended: @escaping @MainActor () -> Void) {
        self.subscription = subscription
        self.send = send
        self.ended = ended
        renew()
        producer = Task { [weak self] in
            for await frame in frames {
                guard !Task.isCancelled else { return }
                self?.offer(frame)
            }
            if !Task.isCancelled { self?.finish() }
        }
    }

    public func renew() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.finish()
        }
    }

    public func stop() {
        producer?.cancel()
        delivery?.cancel()
        expiry?.cancel()
        producer = nil
        delivery = nil
        expiry = nil
        pending = nil
        inFlight = nil
    }

    private func finish() {
        stop()
        ended()
    }

    private func offer(_ frame: BrowserFrame) {
        guard inFlight == nil else {
            pending = frame
            return
        }
        inFlight = frame.frameNumber
        let update = BrowserFeedUpdate(subscriptionID: subscription.id, frame: frame)
        delivery = Task { [weak self, send] in
            guard !Task.isCancelled else { return }
            await send(update)
            // A dropped acknowledgement must not stall the feed indefinitely.
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.acknowledge(frame.frameNumber)
        }
    }

    public func acknowledge(_ number: UInt64) {
        guard number == inFlight else { return }
        delivery?.cancel()
        delivery = nil
        inFlight = nil
        if let next = pending {
            pending = nil
            offer(next)
        }
    }
}
