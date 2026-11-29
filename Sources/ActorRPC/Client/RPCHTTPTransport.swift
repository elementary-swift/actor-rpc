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
        return ReplyReader(body: body, reply: reply)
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

    /// Reads a reply as its body arrives: a value as the whole body, a stream's values as the
    /// lines of its JSON Lines, each lent in place.
    struct ReplyReader: RPCReplyReader, ~Copyable {
        private var body: Executor.Reader
        private let reply: RPCReplyKind
        private var lines = JSONLines.Lines()
        private var bodyEnded = false
        private var replyEnded = false

        fileprivate init(body: consuming Executor.Reader, reply: RPCReplyKind) {
            self.body = body
            self.reply = reply
        }

        mutating func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
            guard !replyEnded else { return false }
            switch reply {
            case .value: return try await nextValue(value)
            case .stream: return try await nextLine(value)
            }
        }

        /// Lends the whole body, unless it is empty, as for `Void`.
        private mutating func nextValue(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
            replyEnded = true
            let json = try await body.readToEnd()
            bodyEnded = true
            guard !json.isEmpty else { return false }
            try value(json.span)
            return true
        }

        private mutating func nextLine(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
            while true {
                var frame = try lines.next { try Self.frame($0, lending: value) }
                if case nil = frame {
                    guard !bodyEnded else { throw RPCError.interruptedStream }
                    let more = try await body.next { chunk in
                        frame = try lines.next(in: chunk) { try Self.frame($0, lending: value) }
                    }
                    bodyEnded = !more
                }
                switch frame {
                case .value?:
                    return true
                case .heartbeat?, nil:
                    continue
                case .end?:
                    replyEnded = true
                    // The stream is complete; a connection that breaks after it changes nothing.
                    try? await skipToEnd()
                    return false
                case .failure(let error)?:
                    replyEnded = true
                    try? await skipToEnd()
                    throw error
                }
            }
        }

        /// What `line` says. Lends a value's line to `value`.
        private static func frame(
            _ line: Span<UInt8>,
            lending value: (Span<UInt8>) throws -> Void
        ) throws -> JSONLines.Frame {
            guard let frame = JSONLines.frame(line) else { throw RPCError.malformedResponse }
            if case .value = frame { try value(line) }
            return frame
        }

        /// Reads what follows a stream's last line, so the request completes rather than being
        /// aborted.
        private mutating func skipToEnd() async throws {
            while !bodyEnded {
                bodyEnded = try await !body.next { _ in }
            }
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
