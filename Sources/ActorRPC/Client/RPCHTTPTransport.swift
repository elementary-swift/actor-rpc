public import HTTPTypes

/// Executes HTTP requests, e.g. with `fetch`, `URLSession`, or AsyncHTTPClient.
public protocol RPCHTTPExecutor: Sendable {
    associatedtype Reader: RPCBodyReader, ~Copyable

    /// Sends `request` with `body`, and returns once the response head arrives.
    ///
    /// `request` has no scheme or authority; the executor sends it to its server. `body` is
    /// borrowed. Cancelling the task that waits for the head or reads the body aborts the request,
    /// as does releasing the reader before the body ends.
    nonisolated(nonsending) func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> RPCHTTPResponse<Reader>
}

/// A response head and the reader for its body.
public struct RPCHTTPResponse<Reader: RPCBodyReader & ~Copyable>: ~Copyable {
    public var head: HTTPResponse
    public var body: Reader

    public init(head: HTTPResponse, body: consuming Reader) {
        self.head = head
        self.body = body
    }
}

/// Reads a body chunk by chunk into the caller's buffer, like `CallerAsyncReader` of the Swift
/// async streaming proposal.
public protocol RPCBodyReader: ~Copyable {
    /// Appends the next chunk to `buffer`. Returns `nil` while more may follow; once the body ends,
    /// returns its trailer fields, if there are any. Reading past the end is an error.
    nonisolated(nonsending) mutating func read(into buffer: inout [UInt8]) async throws -> HTTPFields??
}

/// Delivers calls over HTTP: `POST <basePath>/<serviceName>/<target>`, with the JSON array of the
/// arguments as the body.
///
/// A call that returns an ``RPCStream`` gets its values as newline-delimited JSON.
///
/// A failed response throws ``RPCError``; whatever the executor throws, e.g. when the server is
/// unreachable, is rethrown as is.
public struct RPCHTTPTransport<Executor: RPCHTTPExecutor>: RPCTransport {
    public struct Options: Sendable {
        /// Where the server mounts ActorRPC, e.g. `/rpc`. No trailing slash.
        public var basePath: String
        /// Runs before every call to set its header fields, e.g. the current `authorization` token.
        public var headerFields: @Sendable (inout HTTPFields) async throws -> Void

        public init(
            basePath: String = "",
            headerFields: @escaping @Sendable (inout HTTPFields) async throws -> Void = { _ in }
        ) {
            self.basePath = basePath
            self.headerFields = headerFields
        }
    }

    public var executor: Executor
    public var options: Options

    public init(executor: Executor, options: Options = .init()) {
        self.executor = executor
        self.options = options
    }

    public nonisolated(nonsending) func send(_ call: sending RPCCall, reply: (Span<UInt8>) -> Void) async throws {
        let request = try await request(for: call, accepting: "application/json")
        let response = try await executor.perform(request, body: call.body)
        let status = response.head.status
        var body = response.body
        let bytes = try await body.collect()
        guard status.kind == .successful else { throw RPCError(status, body: bytes.span) }
        reply(bytes.span)
    }

    public nonisolated(nonsending) func stream(_ call: sending RPCCall) async throws -> any RPCStreamReader {
        let request = try await request(for: call, accepting: NDJSON.contentType)
        let response = try await executor.perform(request, body: call.body)
        let status = response.head.status
        var body = response.body
        guard status.kind == .successful else {
            let bytes = try await body.collect()
            throw RPCError(status, body: bytes.span)
        }
        return LineReader(body: body)
    }

    private func request(for call: borrowing RPCCall, accepting accept: String) async throws -> HTTPRequest {
        var headerFields = HTTPFields([
            HTTPField(name: .contentType, value: "application/json"),
            HTTPField(name: .accept, value: accept),
        ])

        try await options.headerFields(&headerFields)

        return HTTPRequest(
            method: .post,
            scheme: nil,
            authority: nil,
            path: options.basePath + call.path,
            headerFields: headerFields
        )
    }
}

extension RPCBodyReader where Self: ~Copyable {
    /// Reads the rest of the body.
    nonisolated(nonsending) mutating func collect() async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while try await read(into: &bytes) == nil {}
        return bytes
    }
}

/// Reads a stream's values from its lines as the body arrives.
private final class LineReader<Body: RPCBodyReader & ~Copyable>: RPCStreamReader {
    private var body: Body
    private var lines = NDJSON.Lines()
    private var bodyEnded = false

    init(body: consuming Body) {
        self.body = body
    }

    nonisolated(nonsending) func next(_ element: (Span<UInt8>) throws -> Void) async throws -> Bool {
        while true {
            // Whether more follow, or `nil` for a skipped line.
            while let more = try lines.next({ line -> Bool? in
                switch NDJSON.frame(line) {
                case .element(let value):
                    try element(line.extracting(value))
                    return true
                case .end: return false
                case .failure(let error): throw error
                case .skipped: return nil
                }
            }) {
                guard let more else { continue }
                if !more { try await readToEnd() }
                return more
            }
            guard !bodyEnded else { throw RPCError.interruptedStream }
            lines.removeRead()
            bodyEnded = try await body.read(into: &lines.bytes) != nil
        }
    }

    /// Reads past the end line, so the request completes rather than being aborted.
    private nonisolated(nonsending) func readToEnd() async throws {
        var rest: [UInt8] = []
        while !bodyEnded {
            rest.removeAll(keepingCapacity: true)
            bodyEnded = try await body.read(into: &rest) != nil
        }
    }
}

extension RPCError {
    static let interruptedStream = Self(.unavailable, "The stream ended before the server finished it.")

    /// The error a failed response carries.
    fileprivate init(_ status: HTTPResponse.Status, body: Span<UInt8>) {
        if let error = RPCError(json: body) {
            self = error
        } else {
            // Not from an RPCServer, e.g. a proxy's error page.
            let page = try? String(copying: UTF8Span(validating: body))
            self.init(Code(status), page ?? "")
        }
    }
}
