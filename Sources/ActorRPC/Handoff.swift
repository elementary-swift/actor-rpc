import Synchronization

/// Hands items from a producing task to a consuming one: `put` waits until the item is taken, so
/// a slow consumer slows the producer down. Cancelling either side closes the handoff.
///
/// An item is moved over, never copied.
final class Handoff<Item: ~Copyable & Sendable>: Sendable {
    private struct State: ~Copyable {
        var item: Item?
        /// Set when a waiting consumer is woken to take the pulse's item.
        var pulsed = false
        /// Set once the producer is done; `nil` inside means it finished cleanly.
        var finished: (any Error)??
        /// Set once the consumer is gone.
        var closed = false
        var taker: CheckedContinuation<Void, any Error>?
        var putter: CheckedContinuation<Void, any Error>?

        /// Whether `take()` has something to return or throw.
        var isReady: Bool {
            item != nil || pulsed || finished != nil || closed
        }

        /// The next item, the pulse's after a pulse, or `nil` once the producer is done. Throws
        /// what the producer failed with, or `CancellationError` once the consumer is gone.
        mutating func take(pulse: () -> Item) throws -> Item? {
            if let item = item.take() {
                putter.take()?.resume()
                return item
            }
            if pulsed {
                pulsed = false
                return pulse()
            }
            if let finished {
                if let error = finished { throw error }
                return nil
            }
            throw CancellationError()
        }
    }

    private let state = Mutex(State())
    /// What a pulse hands the consumer; `nil` for a handoff that is never pulsed.
    private let pulseItem: (@Sendable () -> Item)?

    init() {
        pulseItem = nil
    }

    /// A handoff that ``pulse()`` can wake the consumer of with `pulse`'s item.
    init(pulse: @escaping @Sendable () -> Item) {
        pulseItem = pulse
    }

    /// Runs `produce`, handing over each item it gives, then ends the items with what it threw.
    func produce(_ produce: ((consuming Item) async throws -> Void) async throws -> Void) async {
        do {
            try await produce { try await self.put($0) }
            finish(throwing: nil)
        } catch {
            finish(throwing: error)
        }
    }

    /// Waits until the consumer has taken `item`. Throws `CancellationError` once the consumer is
    /// gone.
    func put(_ item: consuming Item) async throws {
        var item = Optional(item)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (putter: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    guard !state.closed else { return putter.resume(throwing: CancellationError()) }
                    state.item = item.take()
                    state.putter = putter
                    state.taker.take()?.resume()
                }
            }
        } onCancel: {
            close()
        }
    }

    /// Ends the items, with the error the producer failed with, if any.
    func finish(throwing error: (any Error)?) {
        state.withLock { state in
            guard state.finished == nil else { return }
            state.finished = .some(error)
            state.taker.take()?.resume()
        }
    }

    /// The next item, or `nil` once the producer is done. Rethrows what the producer failed with.
    func take() async throws -> Item? {
        while true {
            let taken = try state.withLock { state throws -> Item?? in
                state.isReady ? .some(try state.take(pulse: { pulseItem!() })) : .none
            }
            if let taken { return taken }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (taker: CheckedContinuation<Void, any Error>) in
                    state.withLock { state in
                        if state.isReady { taker.resume() } else { state.taker = taker }
                    }
                }
            } onCancel: {
                close()
            }
        }
    }

    /// Wakes a waiting consumer with the pulse's item, e.g. to send a heartbeat.
    func pulse() {
        precondition(pulseItem != nil, "This handoff has nothing to pulse with.")
        state.withLock { state in
            guard let taker = state.taker.take() else { return }
            state.pulsed = true
            taker.resume()
        }
    }

    /// The consumer is gone: a waiting or later `put` throws `CancellationError`.
    func close() {
        state.withLock { state in
            state.closed = true
            state.item = nil
            state.putter.take()?.resume(throwing: CancellationError())
            state.taker.take()?.resume()
        }
    }
}
