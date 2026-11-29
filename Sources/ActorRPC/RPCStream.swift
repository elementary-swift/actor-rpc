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

    init(reading reader: consuming sending any RPCReplyReader & ~Copyable) {
        source = .remote(ReaderSlot(reader))
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(reader: IteratorReader(reader()))
    }

    /// Reads the stream in the iterating task.
    public struct AsyncIterator: AsyncIteratorProtocol {
        public typealias Failure = RPCError

        private let reader: IteratorReader

        fileprivate init(reader: IteratorReader) {
            self.reader = reader
        }

        public mutating func next() async throws(RPCError) -> Element? {
            try await next(isolation: nil)
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(RPCError) -> Element? {
            do {
                var element: Element?
                guard try await reader.next({ element = try Self.decode($0) }) else { return nil }
                return element
            } catch {
                throw RPCError(streamFailure: error)
            }
        }

        /// Decodes a value, which comes as `[<value>]`.
        private static func decode(_ json: Span<UInt8>) throws(RPCError) -> Element {
            do {
                return try NewJSONDecoder().decode(InlineArray<1, Element>.self, from: json.bytes)[0]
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
struct PushedStreamReader: RPCReplyReader, ~Copyable {
    private let handoff = Handoff<GrowableEncodingBytes>()
    private let task: Task<Void, Never>

    init(_ produce: sending @escaping (_ value: (consuming GrowableEncodingBytes) async throws -> Void) async throws -> Void) {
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

/// Holds the reader for an iterator, which has to be copyable. Only the iterating task uses it.
final class IteratorReader {
    private var reader: (any RPCReplyReader & ~Copyable)?

    init(_ reader: consuming any RPCReplyReader & ~Copyable) {
        self.reader = consume reader
    }

    /// Reads the next value. The reader is dropped once the stream ends or fails, which ends the
    /// call, and `false` follows.
    func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard var reader = reader.take() else { return false }
        guard try await reader.next(value) else { return false }
        self.reader = consume reader
        return true
    }
}

/// Holds the reader of a stream a call returned, which the stream's copies share, until the
/// stream is iterated.
final class ReaderSlot: Sendable {
    private let reader: Mutex<(any RPCReplyReader & ~Copyable)?>

    init(_ reader: consuming sending any RPCReplyReader & ~Copyable) {
        self.reader = Mutex(reader)
    }

    func take() -> sending (any RPCReplyReader & ~Copyable)? {
        // `withLock` has to leave the slot in a region of its own. Region checking sees that
        // when the reader is moved out whole, but not through `Optional.take()`.
        reader.withLock { reader -> sending (any RPCReplyReader & ~Copyable)? in
            let taken = consume reader
            reader = nil
            return taken
        }
    }
}

extension RPCStream {
    func forEachValue(_ body: (consuming GrowableEncodingBytes) async throws -> Void) async throws {
        switch source {
        case .local(let produce):
            try await produce { value in
                let one: InlineArray<1, Element> = [value]
                try await body(try NewJSONEncoder().encode(one))
            }
        case .remote:
            // A server passing on another server's stream, whose values already come as `[<value>]`.
            var reader = reader()
            var value: GrowableEncodingBytes?
            while try await reader.next({ value = GrowableEncodingBytes(copying: $0) }) {
                try await body(value.take()!)
            }
        }
    }

    /// Reads the call's values, or runs the closure that writes them.
    func reader() -> any RPCReplyReader & ~Copyable {
        switch source {
        case .local:
            return PushedStreamReader(forEachValue)
        case .remote(let slot):
            guard let reader = slot.take() else {
                preconditionFailure("A stream returned by a remote call can be iterated only once.")
            }
            return reader
        }
    }
}

/// A stream a method returned, as the server sees it: as JSON, with its element type erased.
///
/// The result handler only learns a method's return type at run time, so it tells a stream apart
/// by casting to this.
protocol RPCEncodedStream: Sendable {
    /// Runs the stream and hands each value to `body` as JSON, as `[<value>]` the way every
    /// transport carries it. Throws what the stream fails with, and rethrows what `body` throws.
    func forEachValue(_ body: (consuming GrowableEncodingBytes) async throws -> Void) async throws
}

extension RPCStream: RPCEncodedStream {}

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
