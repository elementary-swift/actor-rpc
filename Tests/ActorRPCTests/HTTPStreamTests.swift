import HTTPTypes
import NewCodable
import Synchronization
import Testing

@testable import ActorRPC

/// Lends its chunks one by one.
struct ChunkReader: RPCBodyReader {
    private var chunks: [[UInt8]]

    init(_ chunks: [[UInt8]]) {
        self.chunks = chunks
    }

    mutating func next(_ chunk: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard !chunks.isEmpty else { return false }
        let bytes = chunks.removeFirst()
        try chunk(bytes.span)
        return true
    }
}

/// Answers every request with the same response.
struct StaticHTTPExecutor: RPCHTTPExecutor {
    var status: HTTPResponse.Status
    var body: String

    func perform(_ request: HTTPRequest, body _: Span<UInt8>) async throws -> sending RPCHTTPResponse<ChunkReader> {
        RPCHTTPResponse(head: HTTPResponse(status: status), body: ChunkReader([Array(body.utf8)]))
    }
}

/// Runs the server next to the client, connected the way a socket would be.
final class StreamingLoopback: RPCHTTPExecutor {
    let server: RPCServer
    /// Splits every write into chunks of this many bytes, to cut lines apart.
    let chunkSize: Int?
    let requests = Mutex<[HTTPRequest]>([])

    init(server: RPCServer, chunkSize: Int? = nil) {
        self.server = server
        self.chunkSize = chunkSize
    }

    func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> sending RPCHTTPResponse<PipeReader> {
        requests.withLock { $0.append(request) }
        let response = await server.respond(to: request, body: body)
        let head = response.head
        let (chunks, pipe) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        let task = Task { [chunkSize] in
            do {
                try await response.body.write { bytes in
                    var start = 0
                    while start < bytes.count {
                        let end = min(bytes.count, start + (chunkSize ?? bytes.count))
                        guard case .enqueued = pipe.yield(Array(copying: bytes.extracting(start..<end))) else {
                            throw CancellationError()
                        }
                        start = end
                    }
                }
                pipe.finish()
            } catch {
                pipe.finish(throwing: error)
            }
        }
        return RPCHTTPResponse(head: head, body: PipeReader(chunks: chunks.makeAsyncIterator(), task: task))
    }
}

/// Cancels the server's response once released, like a closed connection.
struct PipeReader: RPCBodyReader, ~Copyable {
    var chunks: AsyncThrowingStream<[UInt8], any Error>.Iterator
    let task: Task<Void, Never>

    mutating func next(_ chunk: (Span<UInt8>) throws -> Void) async throws -> Bool {
        guard let bytes = try await chunks.next(isolation: #isolation) else { return false }
        try chunk(bytes.span)
        return true
    }

    deinit {
        task.cancel()
    }
}

/// A whole response, written as a host would.
struct Recorded {
    var head: HTTPResponse
    var body: [UInt8] = []

    var text: String { String(decoding: body, as: UTF8.self) }

    init(_ server: RPCServer, answering request: HTTPRequest, body: Span<UInt8>) async throws {
        let response = await server.respond(to: request, body: body)
        head = response.head
        var written: [UInt8] = []
        try await response.body.write { written += Array(copying: $0) }
        self.body = written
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

    func perform(_ request: HTTPRequest, body: Span<UInt8>) async throws -> sending RPCHTTPResponse<ChunkReader> {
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

private func respond(to sent: Sent, server: RPCServer = streamServer()) async throws -> Recorded {
    try await Recorded(server, answering: sent.request, body: sent.body.span)
}

// MARK: - Streams over HTTP

@Test(arguments: [nil, 1, 3, 64])
func streamRoundTripsOverHTTP(chunkSize: Int?) async throws {
    let executor = StreamingLoopback(server: streamServer(), chunkSize: chunkSize)
    #expect(try await collect(httpStreams(executor).count(to: 5)) == [1, 2, 3, 4, 5])
    let request = try #require(executor.requests.withLock { $0.first })
    #expect(request.headerFields[.accept] == "application/jsonl")
}

@Test func emptyStreamRoundTripsOverHTTP() async throws {
    #expect(try await collect(httpStreams(StreamingLoopback(server: streamServer())).nothing()).isEmpty)
}

@Test func unaryCallsStillWorkThroughStreamingRespond() async throws {
    try await httpStreams(StreamingLoopback(server: streamServer())).click()
}

@Test func errorBeforeTheStreamKeepsItsStatus() async throws {
    let refuse = try await sent { _ = try await $0.refuse() }
    let recorded = try await respond(to: refuse)
    #expect(recorded.head.status == .forbidden)
    #expect(recorded.text == #"{"code":"permission_denied","message":"Not yours."}"#)

    await #expect(throws: RPCError(.permissionDenied, "Not yours.")) {
        _ = try await httpStreams(StreamingLoopback(server: streamServer())).refuse()
    }
}

@Test func errorMidStreamIsTheLastLine() async throws {
    let fail = try await sent { _ = try await $0.fail(after: 1) }
    let recorded = try await respond(to: fail)
    #expect(recorded.head.status == .ok)
    #expect(recorded.head.headerFields[.contentType] == "application/jsonl")
    #expect(recorded.text == "[0]\n{\"code\":\"failed_precondition\",\"message\":\"Refused.\"}\n")

    var values: [Int] = []
    await #expect(throws: RPCError(.failedPrecondition, "Refused.")) {
        for try await value in try await httpStreams(StreamingLoopback(server: streamServer())).fail(after: 2) {
            values.append(value)
        }
    }
    #expect(values == [0, 1])
}

@Test func streamEndsWithANullLine() async throws {
    let count = try await sent { _ = try await $0.count(to: 2) }
    let recorded = try await respond(to: count)
    #expect(recorded.text == "[1]\n[2]\nnull\n")
}

@Test func nilValuesAreValuesNotTheEnd() async throws {
    let gaps = try await sent { _ = try await $0.gaps() }
    let recorded = try await respond(to: gaps)
    #expect(recorded.text == "[1]\n[null]\n[3]\nnull\n")
    #expect(try await collect(httpStreams(StreamingLoopback(server: streamServer())).gaps()) == [1, nil, 3])
}

@Test func heartbeatsGoOutWhileTheStreamWaits() async throws {
    let slow = try await sent { _ = try await $0.slow() }
    let recorded = try await respond(to: slow, server: streamServer(heartbeat: .milliseconds(10)))
    #expect(recorded.text.hasPrefix("[1]\n[]\n"))
    #expect(recorded.text.hasSuffix("[2]\nnull\n"))

    let executor = StreamingLoopback(server: streamServer(heartbeat: .milliseconds(10)), chunkSize: 2)
    #expect(try await collect(httpStreams(executor).slow()) == [1, 2])
}

@Test func streamWithoutAnEndLineIsInterrupted() async throws {
    let cut = StaticHTTPExecutor(status: .ok, body: "[1]\n[2")
    var values: [Int] = []
    await #expect(throws: RPCError.interruptedStream) {
        for try await value in try await httpStreams(cut).count(to: 3) { values.append(value) }
    }
    #expect(values == [1])
}

@Test func framesMayHaveWhitespaceAround() async throws {
    let spaced = StaticHTTPExecutor(status: .ok, body: "[1]\r\n [ ] \r\n [ 2 ] \n\tnull\r\n")
    #expect(try await collect(httpStreams(spaced).count(to: 2)) == [1, 2])
}

@Test(arguments: ["[1,2]", #"{"later":1}"#, #""text""#, "true", "", "nul", "[1"])
func lineThatIsNoFrameFailsTheStream(line: String) async throws {
    let unknown = StaticHTTPExecutor(status: .ok, body: "[1]\n\(line)\n[2]\nnull\n")
    var values: [Int] = []
    await #expect(throws: RPCError.malformedResponse) {
        for try await value in try await httpStreams(unknown).count(to: 2) { values.append(value) }
    }
    #expect(values == [1])
}

@Test func linesAfterTheEndAreIgnored() async throws {
    let after = StaticHTTPExecutor(status: .ok, body: "[1]\nnull\n[2]\n")
    #expect(try await collect(httpStreams(after).count(to: 2)) == [1])
}

@Test func failedResponseHeadThrowsItsError() async throws {
    let denied = StaticHTTPExecutor(status: .unauthorized, body: #"{"code":"unauthenticated","message":"Sign in."}"#)
    await #expect(throws: RPCError(.unauthenticated, "Sign in.")) { _ = try await collect(httpStreams(denied).count(to: 1)) }

    let proxy = StaticHTTPExecutor(status: .badGateway, body: "Upstream down.")
    await #expect(throws: RPCError(.unavailable, "Upstream down.")) { _ = try await collect(httpStreams(proxy).count(to: 1)) }
}

@Test func undecodableValueIsMalformed() async throws {
    let wrong = StaticHTTPExecutor(status: .ok, body: "[\"one\"]\nnull\n")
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

/// Answers as a host that sends a response in one piece.
private func collected(_ sent: Sent) async throws -> (HTTPResponse, String) {
    let response = await streamServer().respond(to: sent.request, body: sent.body.span)
    return (response.head, String(decoding: Array(copying: try response.collectedBody), as: UTF8.self))
}

@Test func collectedBodyIsTheWholeBody() async throws {
    let value = try await collected(sent { _ = try await $0.maybe(false) })
    #expect(value.0.status == .ok)
    #expect(value.1 == "null")

    let void = try await collected(sent { try await $0.click() })
    #expect(void.0.status == .noContent)
    #expect(void.1.isEmpty)

    let failure = try await collected(sent { _ = try await $0.refuse() })
    #expect(failure.0.status == .forbidden)
    #expect(RPCError(json: Array(failure.1.utf8).span) == RPCError(.permissionDenied, "Not yours."))
}

@Test func collectingAStreamStopsADebugBuild() async throws {
    let exit = try await #require(processExitsWith: .failure, observing: [\.standardErrorContent]) {
        _ = try? await collected(sent { _ = try await $0.count(to: 1) })
    }
    #expect(String(decoding: exit.standardErrorContent, as: UTF8.self).contains(RPCError.uncollectableStream.message))
}

@Test func collectingStopsPastItsLimit() async throws {
    var body = ChunkReader([Array(repeating: 1, count: 3), Array(repeating: 2, count: 3)])
    await #expect(throws: RPCError.bodyTooLarge(maxBytes: 5)) { _ = try await body.collect(maxBytes: 5) }
    var exact = ChunkReader([Array(repeating: 1, count: 3), Array(repeating: 2, count: 2)])
    #expect(try await exact.collect(maxBytes: 5).count == 5)
}
