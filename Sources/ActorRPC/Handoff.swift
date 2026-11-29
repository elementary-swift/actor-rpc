import NewCodable
import Synchronization

/// Hands chunks from a producing task to a consuming one: `put` waits until the chunk is taken,
/// so a slow consumer slows the producer down. Cancelling either side closes the handoff.
///
/// A chunk is moved over, never copied.
final class Handoff: Sendable {
    private struct State: ~Copyable {
        var chunk: GrowableEncodingBytes?
        /// Set when a waiting consumer is woken without a chunk.
        var pulsed = false
        /// Set once the producer is done; `nil` inside means it finished cleanly.
        var finished: (any Error)??
        /// Set once the consumer is gone.
        var closed = false
        var taker: CheckedContinuation<Void, any Error>?
        var putter: CheckedContinuation<Void, any Error>?

        /// Whether `take()` has something to return or throw.
        var isReady: Bool {
            chunk != nil || pulsed || finished != nil || closed
        }

        /// The next chunk, an empty one after a pulse, or `nil` once the producer is done. Throws
        /// what the producer failed with, or `CancellationError` once the consumer is gone.
        mutating func take() throws -> GrowableEncodingBytes? {
            if let chunk = chunk.take() {
                putter.take()?.resume()
                return chunk
            }
            if pulsed {
                pulsed = false
                return GrowableEncodingBytes()
            }
            if let finished {
                if let error = finished { throw error }
                return nil
            }
            throw CancellationError()
        }
    }

    private let state = Mutex(State())

    /// Runs `produce`, handing over each chunk it gives, then ends the chunks with what it threw.
    func produce(_ produce: ((consuming GrowableEncodingBytes) async throws -> Void) async throws -> Void) async {
        do {
            try await produce { try await self.put($0) }
            finish(throwing: nil)
        } catch {
            finish(throwing: error)
        }
    }

    /// Waits until the consumer has taken `chunk`. Throws `CancellationError` once the consumer is gone.
    func put(_ chunk: consuming GrowableEncodingBytes) async throws {
        var chunk = Optional(chunk)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (putter: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    guard !state.closed else { return putter.resume(throwing: CancellationError()) }
                    state.chunk = chunk.take()
                    state.putter = putter
                    state.taker.take()?.resume()
                }
            }
        } onCancel: {
            close()
        }
    }

    /// Ends the chunks, with the error the producer failed with, if any.
    func finish(throwing error: (any Error)?) {
        state.withLock { state in
            guard state.finished == nil else { return }
            state.finished = .some(error)
            state.taker.take()?.resume()
        }
    }

    /// The next chunk, or `nil` once the producer is done. Rethrows what the producer failed with.
    func take() async throws -> GrowableEncodingBytes? {
        while true {
            let taken = try state.withLock { state throws -> GrowableEncodingBytes?? in
                state.isReady ? .some(try state.take()) : .none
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

    /// Wakes a waiting consumer with an empty chunk, e.g. to send a heartbeat.
    func pulse() {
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
            state.chunk = nil
            state.putter.take()?.resume(throwing: CancellationError())
            state.taker.take()?.resume()
        }
    }
}
