import HTTPTypes
import Synchronization
import Testing

@testable import ActorRPC

/// Reads its chunks one by one; the last one ends the body.
struct ChunkReader: RPCBodyReader {
    private var chunks: [[UInt8]]

    init(_ chunks: [[UInt8]]) {
        self.chunks = chunks
    }

    mutating func read(into buffer: inout [UInt8]) async throws -> HTTPFields?? {
        if !chunks.isEmpty { buffer += chunks.removeFirst() }
        return chunks.isEmpty ? .some(nil) : nil
    }
}

/// Answers every request with the same response.
struct StaticHTTPExecutor: RPCHTTPExecutor {
    var status: HTTPResponse.Status
    var body: String

    func perform(_ request: HTTPRequest, body _: Span<UInt8>) async throws -> RPCHTTPResponse<ChunkReader> {
        RPCHTTPResponse(head: HTTPResponse(status: status), body: ChunkReader([Array(body.utf8)]))
    }
}

/// Runs the server's streaming `respond` next to the client, connected the way a socket would be.
final class StreamingLoopback: RPCHTTPExecutor {
    let server: RPCServer
    /// Splits every write into chunks of this many bytes, to cut lines apart.
    let chunkSize: Int?
    let requests = Mutex<[HTTPRequest]>([])

    init(server: RPCServer, chunkSize: Int? = nil) {
        self.server = server
        self.chunkSize = chunkSize
    }

    func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> RPCHTTPResponse<PipeReader> {
        requests.withLock { $0.append(request) }
        let body = Array(copying: body)
        let (heads, head) = AsyncStream<HTTPResponse>.makeStream()
        let pipe = Handoff()
        let server = server
        let sender = PipeSender(head: head, pipe: pipe, chunkSize: chunkSize)
        let task = Task { try await server.respond(to: request, body: body.span, sender: sender) }
        var iterator = heads.makeAsyncIterator()
        guard let response = await iterator.next() else {
            task.cancel()
            throw CancellationError()
        }
        return RPCHTTPResponse(head: response, body: PipeReader(pipe: pipe, task: task))
    }
}

struct PipeSender: RPCResponseSender, Sendable {
    let head: AsyncStream<HTTPResponse>.Continuation
    let pipe: Handoff
    let chunkSize: Int?

    func send(_ response: HTTPResponse) async throws -> PipeWriter {
        head.yield(response)
        return PipeWriter(pipe: pipe, chunkSize: chunkSize)
    }
}

struct PipeWriter: RPCBodyWriter {
    let pipe: Handoff
    let chunkSize: Int?

    mutating func write(_ bytes: Span<UInt8>) async throws {
        let bytes = Array(copying: bytes)
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + (chunkSize ?? bytes.count))
            try await pipe.put(Array(bytes[start..<end]))
            start = end
        }
    }

    func finish(trailer: HTTPFields?) async throws {
        pipe.finish(throwing: nil)
    }
}

/// Cancels the server's response once released, like a closed connection.
struct PipeReader: RPCBodyReader, ~Copyable {
    let pipe: Handoff
    let task: Task<Void, any Error>

    mutating func read(into buffer: inout [UInt8]) async throws -> HTTPFields?? {
        guard let chunk = try await pipe.take() else { return .some(nil) }
        buffer += chunk
        return nil
    }

    deinit {
        task.cancel()
        pipe.close()
    }
}

/// Records what `respond` sends, in one piece.
final class RecordingSender: RPCResponseSender, @unchecked Sendable {
    var head: HTTPResponse?
    var body: [UInt8] = []
    var finished = false

    func send(_ response: HTTPResponse) async throws -> RecordingWriter {
        head = response
        return RecordingWriter(sender: self)
    }

    var text: String { String(decoding: body, as: UTF8.self) }
}

struct RecordingWriter: RPCBodyWriter {
    let sender: RecordingSender

    mutating func write(_ bytes: Span<UInt8>) async throws {
        sender.body.append(copying: bytes)
    }

    func finish(trailer: HTTPFields?) async throws {
        sender.finished = true
    }
}

private func streamServer(
    heartbeat: Duration? = .seconds(15),
    stopped: AsyncStream<Void>.Continuation? = nil
) -> RPCServer {
    var server = RPCServer(basePath: "/rpc", heartbeat: heartbeat)
    server.serve(perCall: { StreamActor(actorSystem: $0, stopped: stopped) })
    return server
}

private func httpStreams(_ executor: some RPCHTTPExecutor) -> $Streams {
    RPCClient(transport: RPCHTTPTransport(executor: executor, options: .init(basePath: "/rpc"))).resolve($Streams.self)
}

/// A request the client sent, kept to send it again.
private struct Sent {
    var request: HTTPRequest
    var body: [UInt8]
}

/// Records the request the client sends for `call`, without answering it.
private final class RequestRecorder: RPCHTTPExecutor {
    let sent = Mutex<Sent?>(nil)

    func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> RPCHTTPResponse<ChunkReader> {
        let body = Array(copying: body)
        sent.withLock { $0 = Sent(request: request, body: body) }
        throw CancellationError()
    }
}

private func sent(_ call: (any Streams) async throws -> Void) async throws -> Sent {
    let recorder = RequestRecorder()
    try? await call(httpStreams(recorder))
    return try #require(recorder.sent.withLock { $0 })
}

private func respond(to sent: Sent, server: RPCServer = streamServer()) async throws -> RecordingSender {
    let sender = RecordingSender()
    try await server.respond(to: sent.request, body: sent.body.span, sender: sender)
    return sender
}

// MARK: - Streams over HTTP

@Test(arguments: [nil, 1, 3, 64])
func streamRoundTripsOverHTTP(chunkSize: Int?) async throws {
    let executor = StreamingLoopback(server: streamServer(), chunkSize: chunkSize)
    #expect(try await collect(httpStreams(executor).count(to: 5)) == [1, 2, 3, 4, 5])
    let request = try #require(executor.requests.withLock { $0.first })
    #expect(request.headerFields[.accept] == "application/x-ndjson")
}

@Test func emptyStreamRoundTripsOverHTTP() async throws {
    #expect(try await collect(httpStreams(StreamingLoopback(server: streamServer())).nothing()).isEmpty)
}

@Test func unaryCallsStillWorkThroughStreamingRespond() async throws {
    try await httpStreams(StreamingLoopback(server: streamServer())).click()
}

@Test func errorBeforeTheStreamKeepsItsStatus() async throws {
    let refuse = try await sent { _ = try await collect($0.refuse()) }
    let sender = try await respond(to: refuse)
    #expect(sender.head?.status == .forbidden)
    #expect(sender.text == #"{"code":"permission_denied","message":"Not yours."}"#)

    let stream = try await httpStreams(StreamingLoopback(server: streamServer())).refuse()
    await #expect(throws: RPCError(.permissionDenied, "Not yours.")) { _ = try await collect(stream) }
}

@Test func errorMidStreamIsTheLastLine() async throws {
    let fail = try await sent { _ = try await collect($0.fail(after: 1)) }
    let sender = try await respond(to: fail)
    #expect(sender.head?.status == .ok)
    #expect(sender.head?.headerFields[.contentType] == "application/x-ndjson")
    #expect(sender.text == "{\"v\":0}\n{\"e\":{\"code\":\"failed_precondition\",\"message\":\"Refused.\"}}\n")
    #expect(sender.finished)

    var values: [Int] = []
    await #expect(throws: RPCError(.failedPrecondition, "Refused.")) {
        for try await value in try await httpStreams(StreamingLoopback(server: streamServer())).fail(after: 2) {
            values.append(value)
        }
    }
    #expect(values == [0, 1])
}

@Test func streamEndsWithAnEndLine() async throws {
    let count = try await sent { _ = try await collect($0.count(to: 2)) }
    let sender = try await respond(to: count)
    #expect(sender.text == "{\"v\":1}\n{\"v\":2}\n{\"end\":true}\n")
}

@Test func heartbeatsGoOutWhileTheStreamWaits() async throws {
    let slow = try await sent { _ = try await collect($0.slow()) }
    let sender = try await respond(to: slow, server: streamServer(heartbeat: .milliseconds(10)))
    #expect(sender.text.hasPrefix("{\"v\":1}\n\n"))
    #expect(sender.text.hasSuffix("{\"v\":2}\n{\"end\":true}\n"))

    let executor = StreamingLoopback(server: streamServer(heartbeat: .milliseconds(10)), chunkSize: 2)
    #expect(try await collect(httpStreams(executor).slow()) == [1, 2])
}

@Test func bufferedRespondSendsTheWholeStream() async throws {
    let count = try await sent { _ = try await collect($0.count(to: 2)) }
    let (head, text) = await streamServer().respond(to: count.request, body: count.body.span) {
        ($0, String(decoding: Array(copying: $1), as: UTF8.self))
    }
    #expect(head.status == .ok)
    #expect(text == "{\"v\":1}\n{\"v\":2}\n{\"end\":true}\n")

    let buffered = StaticHTTPExecutor(status: .ok, body: text)
    #expect(try await collect(httpStreams(buffered).count(to: 2)) == [1, 2])
}

@Test func streamWithoutAnEndLineIsInterrupted() async throws {
    let cut = StaticHTTPExecutor(status: .ok, body: "{\"v\":1}\n{\"v\":2")
    var values: [Int] = []
    await #expect(throws: RPCError.interruptedStream) {
        for try await value in try await httpStreams(cut).count(to: 3) { values.append(value) }
    }
    #expect(values == [1])
}

@Test func unknownLinesAreSkipped() async throws {
    let future = StaticHTTPExecutor(status: .ok, body: "{\"v\":1}\n\r\n{\"later\":1}\n{\"v\":2}\r\n{\"end\":true}\n")
    #expect(try await collect(httpStreams(future).count(to: 2)) == [1, 2])
}

@Test func failedResponseHeadThrowsItsError() async throws {
    let denied = StaticHTTPExecutor(status: .unauthorized, body: #"{"code":"unauthenticated","message":"Sign in."}"#)
    await #expect(throws: RPCError(.unauthenticated, "Sign in.")) { _ = try await collect(httpStreams(denied).count(to: 1)) }

    let proxy = StaticHTTPExecutor(status: .badGateway, body: "Upstream down.")
    await #expect(throws: RPCError(.unavailable, "Upstream down.")) { _ = try await collect(httpStreams(proxy).count(to: 1)) }
}

@Test func undecodableValueIsMalformed() async throws {
    let wrong = StaticHTTPExecutor(status: .ok, body: "{\"v\":\"one\"}\n{\"end\":true}\n")
    await #expect(throws: RPCError.malformedResponse) { _ = try await collect(httpStreams(wrong).count(to: 1)) }
}

@Test func leavingTheLoopStopsTheProducerOverHTTP() async throws {
    let (stopped, continuation) = AsyncStream<Void>.makeStream()
    let executor = StreamingLoopback(server: streamServer(stopped: continuation), chunkSize: 5)
    for try await value in try await httpStreams(executor).endless() where value == 3 {
        break
    }
    var iterator = stopped.makeAsyncIterator()
    await iterator.next()
}
