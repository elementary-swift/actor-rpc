public import NewCodable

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
/// Each iteration makes its own call. Cancelling the iterating task cancels the call on the server.
///
/// ```swift
/// for try await value in try await counter.countdown(from: 3) { print(value) }
/// ```
///
/// It fails with what the method throws while producing, ``RPCError/Code/cancelled`` when the
/// iterating task is cancelled, and ``RPCError/Code/unavailable`` when the connection breaks.
public struct RPCStream<Element: JSONCodable>: AsyncSequence, Sendable {
    public typealias Failure = RPCError

    enum Source: Sendable {
        case local(@Sendable (_ write: (Element) async throws -> Void) async throws -> Void)
        case remote(RemoteStreamCall)
    }

    let source: Source

    /// A stream whose values `produce` writes. Each `write` waits until the value is sent.
    public init(_ produce: @escaping @Sendable (_ write: (Element) async throws -> Void) async throws -> Void) {
        source = .local(produce)
    }

    /// A stream of the values of `elements`.
    public init<Elements: AsyncSequence & Sendable>(_ elements: Elements)
    where Elements.Element == Element, Element: SendableMetatype {
        source = .local { write in
            for try await element in elements { try await write(element) }
        }
    }

    init(remote call: RemoteStreamCall) {
        source = .remote(call)
    }

    fileprivate init(source: Source) {
        self.source = source
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(source)
    }

    /// Makes the call on the first `next()`, and reads it in the iterating task.
    public struct AsyncIterator: AsyncIteratorProtocol {
        public typealias Failure = RPCError

        private enum State {
            case idle(Source)
            case reading(any RPCStreamReader)
            case finished
        }

        private var state: State

        fileprivate init(_ source: Source) {
            state = .idle(source)
        }

        public mutating func next() async throws(RPCError) -> Element? {
            try await next(isolation: nil)
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(RPCError) -> Element? {
            do {
                let reader: any RPCStreamReader
                switch state {
                case .idle(let source): reader = try await source.start()
                case .reading(let current): reader = current
                case .finished: return nil
                }
                state = .reading(reader)
                var element: Element?
                guard try await reader.next({ element = try decode($0) }) else {
                    state = .finished
                    return nil
                }
                return element
            } catch {
                // Releases the reader, which cancels the call.
                state = .finished
                throw RPCError(streamFailure: error)
            }
        }

        private func decode(_ json: Span<UInt8>) throws(RPCError) -> Element {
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
/// Releasing it cancels the task.
final class PushedStreamReader: RPCStreamReader {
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

    nonisolated(nonsending) func next(_ element: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard let value = try await handoff.take() else { return false }
        try element(value.span)
        return true
    }
}

/// A call that streams its result, kept to be made once the stream is iterated.
struct RemoteStreamCall: Sendable {
    let transport: any RPCTransport
    let actorID: RPCActorID
    /// ASCII; see ``RPCCall/target``.
    let target: [UInt8]
    let body: [UInt8]
}

/// A stream with its `Element` erased, so the server can run it.
protocol RPCStreamProducer: Sendable {
    /// Runs the stream and lends each value, as JSON, to `write`. Throws what the stream fails with,
    /// and rethrows what `write` throws.
    func run(_ write: (Span<UInt8>) async throws -> Void) async throws
}

extension RPCStream: RPCStreamProducer {
    func run(_ write: (Span<UInt8>) async throws -> Void) async throws {
        switch source {
        case .local(let produce):
            try await produce { value in
                let json = try NewJSONEncoder().encode(value)
                try await write(json.span)
            }
        case .remote:
            // A server passing on another server's stream.
            let reader = try await source.start()
            var value: [UInt8] = []
            while try await reader.next({ value = Array(copying: $0) }) {
                try await write(value.span)
            }
        }
    }
}

extension RPCStream.Source {
    /// Starts the stream: makes the call, or runs the closure that writes the values.
    nonisolated(nonsending) func start() async throws -> any RPCStreamReader {
        switch self {
        case .local:
            // Erased, so the task doesn't capture `Element`.
            let stream: any RPCStreamProducer = RPCStream(source: self)
            return PushedStreamReader { try await stream.run($0) }
        case .remote(let call):
            return try await call.transport.stream(
                RPCCall(actorID: call.actorID, target: unsafe UTF8Span(unchecked: call.target.span), body: call.body.span)
            )
        }
    }
}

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
