public import NewCodable
import Synchronization

/// A sequence of values a distributed method sends one by one, e.g. progress or live updates.
///
/// Return it from a distributed method, and build it on the server from any `AsyncSequence` or
/// with a closure that writes the values:
///
/// ```swift
/// distributed func countdown(from start: Int) -> RPCStream<Int> {
///     RPCStream { write in
///         for value in (0...start).reversed() {
///             try await write(value)
///             try await Task.sleep(for: .seconds(1))
///         }
///     }
/// }
/// ```
///
/// Calling the method makes the call, and throws if it fails before the stream starts. The stream
/// then reads its values and can be iterated once. Cancelling the iterating task, or dropping the
/// stream, cancels the call on the server.
///
/// ```swift
/// for try await value in try await counter.countdown(from: 3) { print(value) }
/// ```
///
/// It fails with what the method throws while producing, ``RPCError/Code/cancelled`` when the
/// iterating task is cancelled, and ``RPCError/Code/unavailable`` when the connection breaks.
public struct RPCStream<Element: JSONCodable & SendableMetatype>: AsyncSequence, Sendable {
    public typealias Failure = RPCError

    enum Source: Sendable {
        case local(@Sendable (_ write: (Element) async throws -> Void) async throws -> Void)
        case remote(ReaderSlot)
    }

    let source: Source

    /// A stream whose values `produce` writes. Each `write` waits until the value is sent.
    public init(_ produce: @escaping @Sendable (_ write: (Element) async throws -> Void) async throws -> Void) {
        source = .local(produce)
    }

    /// A stream of the values of `elements`.
    public init<Elements: AsyncSequence & Sendable>(_ elements: Elements) where Elements.Element == Element {
        source = .local { write in
            for try await element in elements { try await write(element) }
        }
    }

    init(reading reader: consuming sending any RPCStreamReader & ~Copyable) {
        source = .remote(ReaderSlot(reader))
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(slot: ReaderSlot(reader()))
    }

    /// Reads the stream in the iterating task.
    public struct AsyncIterator: AsyncIteratorProtocol {
        public typealias Failure = RPCError

        /// Holds the reader, as a copyable iterator can't. Empty once the stream ends.
        private let slot: ReaderSlot

        fileprivate init(slot: ReaderSlot) {
            self.slot = slot
        }

        public mutating func next() async throws(RPCError) -> Element? {
            try await next(isolation: nil)
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(RPCError) -> Element? {
            // Not put back once the stream ends or fails; dropping it cancels the call.
            guard var reader = slot.take() else { return nil }
            do {
                // Kept out of the reader's region, so the reader can go back into the slot.
                var element = Disconnected<Element?>(nil)
                guard try await reader.next({ _ = element.exchange(newValue: try Self.decode($0)) }) else {
                    return nil
                }
                slot.put(reader)
                return element.consume()
            } catch {
                throw RPCError(streamFailure: error)
            }
        }

        private static func decode(_ json: Span<UInt8>) throws(RPCError) -> Element {
            do {
                return try NewJSONDecoder().decode(Element.self, from: json.bytes)
            } catch {
                throw .malformedResponse
            }
        }
    }
}

/// Runs a stream that writes its values in a task of its own, so `for await` can read them one at
/// a time: the task has to outlive each `next()`, so it can't be a child task.
///
/// Dropping it cancels the task.
struct PushedStreamReader: RPCStreamReader, ~Copyable {
    private let handoff = Handoff()
    private let task: Task<Void, Never>

    init(_ produce: sending @escaping (_ element: (Span<UInt8>) async throws -> Void) async throws -> Void) {
        let handoff = handoff
        task = Task { await handoff.produce(produce) }
    }

    deinit {
        task.cancel()
        handoff.close()
    }

    mutating func next(_ element: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard let value = try await handoff.take() else { return false }
        try element(value.span)
        return true
    }
}

/// Holds a reader that can't be copied for the copies of a stream or of its iterator, which need
/// a reference to share it.
final class ReaderSlot: Sendable {
    private let reader: Mutex<(any RPCStreamReader & ~Copyable)?>

    init(_ reader: consuming sending any RPCStreamReader & ~Copyable) {
        self.reader = Mutex(reader)
    }

    func take() -> sending (any RPCStreamReader & ~Copyable)? {
        // `withLock` has to leave the slot in a region of its own. Region checking sees that
        // when the reader is moved out whole, but not through `Optional.take()`.
        reader.withLock { reader -> sending (any RPCStreamReader & ~Copyable)? in
            let taken = consume reader
            reader = nil
            return taken
        }
    }

    func put(_ reader: consuming sending any RPCStreamReader & ~Copyable) {
        // The closure can't send what it captures into the slot, so `Disconnected` carries it.
        var carried = Disconnected(Optional(reader))
        self.reader.withLock { $0 = carried.exchange(newValue: nil) }
    }
}

extension RPCStream {
    /// Runs the stream and lends each value, as JSON, to `write`. Throws what the stream fails
    /// with, and rethrows what `write` throws.
    func run(_ write: (Span<UInt8>) async throws -> Void) async throws {
        switch source {
        case .local(let produce):
            try await produce { value in
                let json = try NewJSONEncoder().encode(value)
                try await write(json.span)
            }
        case .remote:
            // A server passing on another server's stream.
            var reader = reader()
            var value: [UInt8] = []
            while try await reader.next({ value = Array(copying: $0) }) {
                try await write(value.span)
            }
        }
    }

    /// Reads the call's values, or runs the closure that writes them.
    func reader() -> any RPCStreamReader & ~Copyable {
        switch source {
        case .local:
            return PushedStreamReader(run)
        case .remote(let slot):
            guard let reader = slot.take() else {
                preconditionFailure("A stream returned by a remote call can be iterated only once.")
            }
            return reader
        }
    }
}

#if !hasFeature(Embedded)
/// A distributed method's result that is a stream, so the result handler, which only sees the
/// result's type at run time, can tell it apart.
protocol RPCStreamResult {
    /// The stream with its element type erased. What it fails with goes through `onError`.
    func body(reporting onError: @escaping @Sendable (any Error) -> Void) -> RPCStreamBody
}

extension RPCStream: RPCStreamResult {
    func body(reporting onError: @escaping @Sendable (any Error) -> Void) -> RPCStreamBody {
        RPCStreamBody { write in
            var writeFailed = false
            do {
                try await run { value in
                    do {
                        try await write(value)
                    } catch {
                        writeFailed = true
                        throw error
                    }
                }
                return nil
            } catch where !writeFailed {
                return RPCError(reporting: error, to: onError)
            }
        }
    }
}
#endif

/// Only so a distributed method can return it: its values travel apart from the result.
extension RPCStream: JSONCodable {
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeNil()
    }

    public static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        throw CodingError.Decoding(kind: .unsupportedType(expectedTypeDescription: "RPCStream"))
    }
}

extension RPCError {
    /// The error a stream fails with: its own, or one that says why it stopped.
    init(streamFailure error: any Error) {
        switch error {
        case let error as RPCError: self = error
        case is CancellationError: self = .cancelled
        default:
            #if hasFeature(Embedded)
            self.init(.unavailable, "The stream was interrupted.")
            #else
            self.init(.unavailable, "The stream was interrupted: \(error)")
            #endif
        }
    }
}
