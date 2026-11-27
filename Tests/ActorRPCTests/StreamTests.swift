import Distributed
import Synchronization
import Testing

@testable import ActorRPC

private struct Refusal: RPCErrorConvertible, CustomStringConvertible {
    var description: String { "Refused." }
}

private struct Hidden: Error {}

@Resolvable
protocol Streams: RPCService {
    distributed func count(to last: Int) async throws -> RPCStream<Int>
    distributed func nothing() async throws -> RPCStream<String>
    distributed func refuse() async throws -> RPCStream<Int>
    distributed func fail(after count: Int) async throws -> RPCStream<Int>
    distributed func leak() async throws -> RPCStream<Int>
    distributed func endless() async throws -> RPCStream<Int>
    distributed func clicks() async throws -> RPCStream<Int>
    distributed func click() async throws
    distributed func slow() async throws -> RPCStream<Int>
}

extension Streams {
    static var serviceName: String { "streams" }
}

distributed actor StreamActor: Streams {
    /// Told when `endless` stops producing.
    private let stopped: AsyncStream<Void>.Continuation?
    private var clickCount = 0
    private var subscribers: [Int: AsyncStream<Int>.Continuation] = [:]
    private var nextSubscriber = 0

    init(actorSystem: RPCActorSystem, stopped: AsyncStream<Void>.Continuation? = nil) {
        self.actorSystem = actorSystem
        self.stopped = stopped
    }

    distributed func count(to last: Int) -> RPCStream<Int> {
        RPCStream { write in
            for value in 1...last { try await write(value) }
        }
    }

    distributed func nothing() -> RPCStream<String> {
        RPCStream(AsyncStream { $0.finish() })
    }

    distributed func refuse() throws -> RPCStream<Int> {
        throw RPCError(.permissionDenied, "Not yours.")
    }

    distributed func fail(after count: Int) -> RPCStream<Int> {
        RPCStream { write in
            for value in 0..<count { try await write(value) }
            throw Refusal()
        }
    }

    distributed func leak() -> RPCStream<Int> {
        RPCStream { _ in throw Hidden() }
    }

    distributed func endless() -> RPCStream<Int> {
        let stopped = stopped
        return RPCStream { write in
            defer { stopped?.yield() }
            var value = 0
            while true {
                try await write(value)
                value += 1
            }
        }
    }

    distributed func clicks() -> RPCStream<Int> {
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        let id = nextSubscriber
        nextSubscriber += 1
        subscribers[id] = continuation
        continuation.yield(clickCount)
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return RPCStream(stream)
    }

    distributed func click() {
        clickCount += 1
        for subscriber in subscribers.values { subscriber.yield(clickCount) }
    }

    distributed func slow() -> RPCStream<Int> {
        RPCStream { write in
            try await write(1)
            try await Task.sleep(for: .milliseconds(60))
            try await write(2)
        }
    }

    private func unsubscribe(_ id: Int) {
        subscribers[id] = nil
    }

    var subscriberCount: Int { subscribers.count }
}

private func streams(
    stopped: AsyncStream<Void>.Continuation? = nil,
    onError: @escaping @Sendable (any Error) -> Void = { _ in }
) -> $Streams {
    var server = RPCServer(onError: onError)
    server.serve(perCall: { StreamActor(actorSystem: $0, stopped: stopped) })
    return RPCClient(server: server).resolve($Streams.self)
}

func collect<Element>(_ stream: RPCStream<Element>) async throws(RPCError) -> [Element] {
    var values: [Element] = []
    for try await value in stream { values.append(value) }
    return values
}

@Test func streamDeliversItsValuesInOrder() async throws {
    #expect(try await collect(streams().count(to: 5)) == [1, 2, 3, 4, 5])
}

@Test func streamCanBeEmpty() async throws {
    #expect(try await collect(streams().nothing()).isEmpty)
}

@Test func errorBeforeTheStreamIsThrownByTheCall() async throws {
    await #expect(throws: RPCError(.permissionDenied, "Not yours.")) { _ = try await streams().refuse() }
}

@Test func droppingAnUnreadStreamStopsTheProducer() async throws {
    let (stopped, continuation) = AsyncStream<Void>.makeStream()
    _ = try await streams(stopped: continuation).endless()
    var iterator = stopped.makeAsyncIterator()
    await iterator.next()
}

@Test func errorMidStreamEndsItAfterTheValuesBefore() async throws {
    var values: [Int] = []
    let error = await #expect(throws: RPCError.self) {
        for try await value in try await streams().fail(after: 2) { values.append(value) }
    }
    #expect(values == [0, 1])
    #expect(error == RPCError(.failedPrecondition, "Refused."))
}

@Test func otherErrorsMidStreamAreHidden() async throws {
    let seen = Mutex<[String]>([])
    let stream = try await streams { error in seen.withLock { $0.append("\(error)") } }.leak()
    await #expect(throws: RPCError.opaque) { _ = try await collect(stream) }
    #expect(seen.withLock { $0 } == ["Hidden()"])
}

@Test func leavingTheLoopStopsTheProducer() async throws {
    let (stopped, continuation) = AsyncStream<Void>.makeStream()
    for try await value in try await streams(stopped: continuation).endless() where value == 3 {
        break
    }
    var iterator = stopped.makeAsyncIterator()
    await iterator.next()
}

@Test func cancellingTheTaskStopsTheProducerAndThrowsCancelled() async throws {
    let (stopped, continuation) = AsyncStream<Void>.makeStream()
    let endless = try await streams(stopped: continuation).endless()
    let task = Task {
        for try await _ in endless {}
    }
    try await Task.sleep(for: .milliseconds(20))
    task.cancel()
    await #expect(throws: RPCError.cancelled) { try await task.value }
    var iterator = stopped.makeAsyncIterator()
    await iterator.next()
}

@Test func sharedActorFansOutToSubscribers() async throws {
    var server = RPCServer()
    server.serve(shared: { StreamActor(actorSystem: $0) })
    let client = RPCClient(server: server).resolve($Streams.self)

    var first = try await client.clicks().makeAsyncIterator()
    var second = try await client.clicks().makeAsyncIterator()
    #expect(try await first.next() == 0)
    #expect(try await second.next() == 0)

    try await client.click()
    #expect(try await first.next() == 1)
    #expect(try await second.next() == 1)
}

@Test func unaryHandleRefusesAStream() async throws {
    var server = RPCServer()
    server.serve(perCall: { StreamActor(actorSystem: $0) })
    final class Capture: RPCTransport {
        let recorded = Mutex<(RPCActorID, [UInt8])?>(nil)
        func send(_ call: sending RPCCall, reply: (Span<UInt8>) -> Void) async throws {}
        func stream(_ call: sending RPCCall) async throws -> sending any RPCStreamReader & ~Copyable {
            recorded.withLock { $0 = (call.actorID, Array(copying: call.target.span)) }
            return Ended()
        }
    }
    struct Ended: RPCStreamReader {
        func next(_ element: (Span<UInt8>) throws -> Void) async throws -> Bool { false }
    }
    let capture = Capture()
    _ = try await collect(RPCClient(transport: capture).resolve($Streams.self).count(to: 1))
    let (actorID, target) = try #require(capture.recorded.withLock { $0 })
    let body = Array("[1]".utf8)
    await #expect(throws: RPCError.unexpectedStream) {
        try await server.handle(RPCCall(actorID: actorID, target: UTF8Span(validating: target.span), body: body.span)) { _ in }
    }
}
