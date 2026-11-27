import Synchronization

/// Hands chunks from a producing task to a consuming one: `put` waits until the chunk is taken,
/// so a slow consumer slows the producer down. Cancelling either side closes the handoff.
final class Handoff: Sendable {
    private enum Taken {
        case chunk([UInt8])
        case end
    }

    private struct State: ~Copyable {
        var chunk: [UInt8]?
        /// Set once the producer is done; `nil` inside means it finished cleanly.
        var finished: (any Error)??
        /// Set once the consumer is gone.
        var closed = false
        var taker: CheckedContinuation<Taken, any Error>?
        var putter: CheckedContinuation<Void, any Error>?
    }

    private let state = Mutex(State())

    /// Runs `produce`, handing over each chunk it lends, then ends the chunks with what it threw.
    func produce(_ produce: ((Span<UInt8>) async throws -> Void) async throws -> Void) async {
        do {
            try await produce { try await self.put(Array(copying: $0)) }
            finish(throwing: nil)
        } catch {
            finish(throwing: error)
        }
    }

    /// Waits until the consumer has taken `chunk`. Throws `CancellationError` once the consumer is gone.
    func put(_ chunk: [UInt8]) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (putter: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    if state.closed {
                        putter.resume(throwing: CancellationError())
                    } else if let taker = state.taker.take() {
                        taker.resume(returning: .chunk(chunk))
                        putter.resume()
                    } else {
                        state.chunk = chunk
                        state.putter = putter
                    }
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
            guard let taker = state.taker.take() else { return }
            if let error { taker.resume(throwing: error) } else { taker.resume(returning: .end) }
        }
    }

    /// The next chunk, or `nil` once the producer is done. Rethrows what the producer failed with.
    func take() async throws -> [UInt8]? {
        let taken = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (taker: CheckedContinuation<Taken, any Error>) in
                state.withLock { state in
                    if let chunk = state.chunk.take() {
                        state.putter.take()?.resume()
                        taker.resume(returning: .chunk(chunk))
                    } else if let finished = state.finished {
                        if let error = finished { taker.resume(throwing: error) } else { taker.resume(returning: .end) }
                    } else if state.closed {
                        taker.resume(throwing: CancellationError())
                    } else {
                        state.taker = taker
                    }
                }
            }
        } onCancel: {
            close()
        }
        switch taken {
        case .chunk(let chunk): return chunk
        case .end: return nil
        }
    }

    /// Wakes a waiting consumer with an empty chunk, e.g. to send a heartbeat.
    func pulse() {
        state.withLock { $0.taker.take()?.resume(returning: .chunk([])) }
    }

    /// The consumer is gone: a waiting or later `put` throws `CancellationError`.
    func close() {
        state.withLock { state in
            state.closed = true
            state.chunk = nil
            state.putter.take()?.resume(throwing: CancellationError())
            state.taker.take()?.resume(throwing: CancellationError())
        }
    }
}
