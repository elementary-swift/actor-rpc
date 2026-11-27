#if !hasFeature(Embedded)

public import HTTPTypes
import NewCodable

extension RPCServer {
    /// Answers a `POST` to `<basePath>/<serviceName>/<target>` through `sender`, like ``response(to:body:)``.
    ///
    /// Throws what `sender` or its writer throws, e.g. once the client is gone, which stops a stream.
    @concurrent public func respond<Sender: RPCResponseSender & ~Copyable>(
        to request: HTTPRequest,
        body: Span<UInt8>,
        sender: consuming Sender
    ) async throws {
        let response = await response(to: request, body: body)
        var writer = try await sender.send(response.head)
        try await response.body.write(into: &writer)
        try await writer.finish(trailer: nil)
    }

    /// Answers a `POST` to `<basePath>/<serviceName>/<target>`, for hosts that send the head before
    /// they write the body.
    ///
    /// - A result is `200` with JSON, or `204` for `Void`.
    /// - An ``RPCStream`` is `200` with JSON Lines, written as the values come, with a heartbeat
    ///   line while none do.
    /// - A failure is JSON of its `code` and `message`, with the status that fits the code.
    ///
    /// The request must be `application/json`, which a page on another origin can only send if the
    /// host's CORS policy allows it.
    public func response(to request: HTTPRequest, body: Span<UInt8>) async -> Response {
        do throws(Failure) {
            let outcome = try await outcome(of: request, body: body)
            switch consume outcome {
            case .value(let result): return Response(head: .json, body: Body(.bytes(Array(copying: result.span))))
            case .void: return Response(head: .noContent, body: Body(.bytes([])))
            case .stream(let stream): return Response(head: .stream, body: Body(.stream(stream, self)))
            case .failure(let error): throw Failure(error)
            }
        } catch {
            return Response(head: .failure(error.status), body: Body(.bytes(error.error.withJSON { Array(copying: $0) })))
        }
    }

    public struct Response: Sendable {
        public var head: HTTPResponse
        public var body: Body
    }

    public struct Body: Sendable {
        fileprivate enum Source: Sendable {
            case bytes([UInt8])
            case stream(any RPCStreamProducer, RPCServer)
        }

        private let source: Source

        fileprivate init(_ source: Source) {
            self.source = source
        }

        /// A stream runs while it is written, and stops when a write throws.
        @concurrent public func write<Writer: RPCBodyWriter & ~Copyable>(into writer: inout Writer) async throws {
            switch source {
            case .bytes(let bytes) where bytes.isEmpty: break
            case .bytes(let bytes): try await writer.write(bytes.span)
            case .stream(let stream, let server): try await server.write(stream, into: &writer)
            }
        }
    }

    /// Answers a `POST` to `<basePath>/<serviceName>/<target>` in one piece, for hosts that can't
    /// stream, e.g. AWS Lambda behind API Gateway.
    ///
    /// Answers like ``response(to:body:)``, except that a stream answers once it ends, without
    /// heartbeats, so a stream that never ends never answers. Both bodies are borrowed.
    @concurrent public func respond<Response>(
        to request: HTTPRequest,
        body: Span<UInt8>,
        _ makeResponse: (HTTPResponse, Span<UInt8>) -> Response
    ) async -> Response {
        do throws(Failure) {
            let outcome = try await outcome(of: request, body: body)
            switch consume outcome {
            case .value(let result): return makeResponse(.json, result.span)
            case .void: return makeResponse(.noContent, Span())
            case .stream(let stream):
                var lines: [UInt8] = []
                // Appending never throws.
                try? await writeLines(of: stream) { lines.append(copying: $0) }
                return makeResponse(.stream, lines.span)
            case .failure(let error): throw Failure(error)
            }
        } catch {
            return error.error.withJSON { makeResponse(.failure(error.status), $0) }
        }
    }

    /// Runs the call `request` makes up to its result.
    private func outcome(
        of request: HTTPRequest,
        body: Span<UInt8>
    ) async throws(Failure) -> RPCResultHandler.Outcome {
        guard request.method == .post else {
            throw Failure(RPCError(.invalidArgument, "Calls are POST requests."), status: .methodNotAllowed)
        }
        guard request.headerFields[.contentType]?.lowercased().hasPrefix("application/json") == true else {
            throw Failure(RPCError(.invalidArgument, "Calls are application/json."), status: .unsupportedMediaType)
        }
        guard let path = request.path else { throw Failure(.malformedPath) }
        guard let call = RPCCall(path: path.utf8Span, basePath: basePath, body: body) else {
            throw Failure(.malformedPath)
        }
        do {
            return try await execute(call)
        } catch {
            throw Failure(error)
        }
    }

    /// Writes a stream's lines into `writer` as its values come.
    @concurrent fileprivate func write<Writer: RPCBodyWriter & ~Copyable>(
        _ stream: any RPCStreamProducer,
        into writer: inout Writer
    ) async throws {
        guard let heartbeat else {
            try await writeLines(of: stream) { try await writer.write($0) }
            return
        }
        // The stream writes its lines from a child task, so a heartbeat can go out while it waits
        // for a value.
        let lines = Handoff()
        try await withThrowingTaskGroup { group in
            group.addTask { await lines.produce { try await writeLines(of: stream, $0) } }
            group.addTask {
                while (try? await Task.sleep(for: heartbeat)) != nil { lines.pulse() }
            }
            while let line = try await lines.take() {
                try await writer.write((line.isEmpty ? JSONLines.heartbeat : line).span)
            }
            group.cancelAll()
        }
    }

    /// Lends `line` a line for each value of a stream, then one for its end or failure. Rethrows
    /// what `line` throws.
    private func writeLines(of stream: any RPCStreamProducer, _ line: (Span<UInt8>) async throws -> Void) async throws {
        var buffer: [UInt8] = []
        var lineFailed = false
        do {
            try await stream.run { value in
                JSONLines.element(value, into: &buffer)
                do {
                    try await line(buffer.span)
                } catch {
                    lineFailed = true
                    throw error
                }
            }
            JSONLines.end(into: &buffer)
        } catch where !lineFailed {
            JSONLines.failure(RPCError(reporting: error, to: onError), into: &buffer)
        }
        try await line(buffer.span)
    }
}

/// A call's failure, with the status to answer it with.
private struct Failure: Error {
    var error: RPCError
    var status: HTTPResponse.Status

    init(_ error: RPCError, status: HTTPResponse.Status? = nil) {
        self.error = error
        self.status = status ?? error.code.status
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
