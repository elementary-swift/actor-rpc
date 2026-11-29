#if !hasFeature(Embedded)

public import HTTPTypes
import NewCodable

extension RPCServer {
    /// Answers a `POST` to `<basePath>/<serviceName>/<target>`. The host sends the head, then
    /// writes the body.
    ///
    /// - A result is `200` with JSON, or `204` for `Void`.
    /// - An ``RPCStream`` is `200` with JSON Lines, which run as the body is written, with a
    ///   heartbeat line while no value comes.
    /// - A failure is JSON of its `code` and `message`, with the status that fits the code.
    ///
    /// The request must be `application/json`, which a page on another origin can only send if the
    /// host's CORS policy allows it.
    public func response(to request: HTTPRequest, body: Span<UInt8>) async -> Response {
        guard request.method == .post else {
            return Response(RPCError(.invalidArgument, "Calls are POST requests."), status: .methodNotAllowed)
        }
        guard request.headerFields[.contentType]?.lowercased().hasPrefix("application/json") == true else {
            return Response(RPCError(.invalidArgument, "Calls are application/json."), status: .unsupportedMediaType)
        }
        guard let path = request.path, let call = RPCCall(path: path.utf8Span, basePath: basePath, body: body) else {
            return Response(.malformedPath)
        }
        return Response(await reply(to: call), server: self)
    }

    public struct Response: ~Copyable, Sendable {
        public let head: HTTPResponse
        public let body: Body

        private init(head: HTTPResponse, body: consuming Body) {
            self.head = head
            self.body = body
        }

        fileprivate init(_ reply: consuming RPCReply, server: RPCServer) {
            switch consume reply {
            case .value(let json): self.init(head: .json, body: Body(.bytes(json)))
            case .void: self.init(head: .noContent, body: Body(.bytes(GrowableEncodingBytes())))
            case .stream(let stream): self.init(head: .stream, body: Body(.stream(stream, server)))
            case .failure(let error): self.init(error)
            }
        }

        fileprivate init(_ error: RPCError, status: HTTPResponse.Status? = nil) {
            self.init(head: .failure(status ?? error.code.status), body: Body(.bytes(error.json)))
        }
    }

    /// A response's body, which the host writes into its own.
    public struct Body: ~Copyable, Sendable {
        fileprivate enum Source: ~Copyable, Sendable {
            case bytes(GrowableEncodingBytes)
            case stream(any RPCEncodedStream, RPCServer)
        }

        private let source: Source

        fileprivate init(_ source: consuming Source) {
            self.source = source
        }

        /// Lends the body to `chunk`, piece by piece. A stream runs meanwhile, and stops when
        /// `chunk` throws, e.g. once the client is gone; this rethrows what `chunk` throws.
        public func write(_ chunk: (Span<UInt8>) async throws -> Void) async throws {
            switch source {
            case .bytes(let bytes):
                guard !bytes.isEmpty else { return }
                try await chunk(bytes.span)
            case .stream(let stream, let server):
                try await server.write(stream, chunk)
            }
        }
    }
}

extension RPCServer {
    /// Writes a stream's lines as its values come, and a heartbeat line while none do.
    fileprivate func write(_ stream: any RPCEncodedStream, _ chunk: (Span<UInt8>) async throws -> Void) async throws {
        guard let heartbeat else {
            try await lines(of: stream) { try await chunk($0.span) }
            return
        }
        // The stream writes its lines from a child task, so a heartbeat can go out while it waits
        // for a value.
        let lines = Handoff()
        try await withThrowingTaskGroup { group in
            group.addTask { await lines.produce { try await self.lines(of: stream, $0) } }
            group.addTask {
                while (try? await Task.sleep(for: heartbeat)) != nil { lines.pulse() }
            }
            while let line = try await lines.take() {
                if line.isEmpty {
                    try await chunk(JSONLines.heartbeat.utf8Span.span)
                } else {
                    try await chunk(line.span)
                }
            }
            group.cancelAll()
        }
    }

    /// Hands `line` a line for each value of a stream, then one for its end or failure.
    private func lines(
        of stream: any RPCEncodedStream,
        _ line: (consuming GrowableEncodingBytes) async throws -> Void
    ) async throws {
        let failure = try await forEachValue(of: stream) { try await line(JSONLines.line(of: $0)) }
        if let failure {
            try await line(JSONLines.line(of: failure))
        } else {
            try await line(JSONLines.endLine())
        }
    }
}

extension HTTPResponse {
    fileprivate static let json = Self(status: .ok, headerFields: [.contentType: "application/json"])
    fileprivate static let noContent = Self(status: .noContent)
    fileprivate static let stream = Self(
        status: .ok,
        headerFields: [.contentType: JSONLines.contentType, .cacheControl: "no-store"]
    )

    fileprivate static func failure(_ status: Status) -> Self {
        Self(status: status, headerFields: [.contentType: "application/json"])
    }
}

extension RPCError {
    static let malformedPath = Self(.notFound, "The path is not /<serviceName>/<target>.")
}

#endif
