public import HTTPTypes

/// Executes HTTP requests, e.g. with `fetch`, `URLSession`, or AsyncHTTPClient.
public protocol RPCHTTPExecutor: Sendable {
    associatedtype Reader: RPCBodyReader, ~Copyable

    /// Sends `request` with `body`, and returns once the response head arrives.
    ///
    /// `request` has no scheme or authority; the executor sends it to its server. `body` is
    /// borrowed. Cancelling the task that waits for the head or reads the body aborts the request,
    /// as does releasing the reader before the body ends.
    func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> RPCHTTPResponse<Reader>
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

/// Reads a body chunk by chunk, in the task that reads it.
public protocol RPCBodyReader: ~Copyable {
    /// Lends the next chunk to `chunk`. Returns `false` once the body has ended. Rethrows what
    /// `chunk` throws.
    mutating func next(_ chunk: (Span<UInt8>) throws -> Void) async throws -> Bool
}

extension RPCBodyReader where Self: ~Copyable {
    /// Reads the rest of the body into one buffer.
    mutating func readToEnd() async throws -> UniqueArray<UInt8> {
        var bytes = UniqueArray<UInt8>()
        while try await next({ bytes.append(copying: $0) }) {}
        return bytes
    }
}

/// Delivers calls over HTTP: `POST <basePath>/<serviceName>/<target>`, with the JSON array of the
/// arguments as the body.
///
/// A call that returns an ``RPCStream`` gets its values as JSON Lines.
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

    public func call(
        _ call: sending RPCCall,
        expecting reply: RPCReplyKind
    ) async throws -> sending any RPCReplyReader & ~Copyable {
        let request = try await request(for: call, expecting: reply)
        let response = try await executor.perform(request, body: call.body)
        let status = response.head.status
        var body = response.body
        guard status.kind == .successful else {
            let bytes = try await body.readToEnd()
            throw RPCError(status, body: bytes.span)
        }
        switch reply {
        case .value: return ValueReader(body)
        case .stream: return JSONLinesReader(body)
        }
    }

    private func request(for call: borrowing RPCCall, expecting reply: RPCReplyKind) async throws -> HTTPRequest {
        var headerFields = HTTPFields([
            HTTPField(name: .contentType, value: "application/json"),
            HTTPField(name: .accept, value: reply == .stream ? JSONLines.contentType : "application/json"),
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

    /// Reads a value reply: the whole body is the value, and an empty one is none, as for `Void`.
    struct ValueReader: RPCReplyReader, ~Copyable {
        private var body: Executor.Reader?

        fileprivate init(_ body: consuming Executor.Reader) {
            self.body = Optional(body)
        }

        mutating func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
            guard var body = body.take() else { return false }
            let json = try await body.readToEnd()
            guard !json.isEmpty else { return false }
            try value(json.span)
            return true
        }
    }
}

extension RPCError {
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
