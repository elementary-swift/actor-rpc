import Distributed
import Synchronization
import Testing

@testable import CovalentRPC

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
    distributed func gaps() async throws -> RPCStream<Int?>
    distributed func maybe(_ present: Bool) async throws -> RPCStream<Int>?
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

    init(actorSystem: CovalentActorSystem, stopped: AsyncStream<Void>.Continuation? = nil) {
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

    distributed func gaps() -> RPCStream<Int?> {
        RPCStream { write in
            for value in [1, nil, 3] { try await write(value) }
        }
    }

    distributed func maybe(_ present: Bool) -> RPCStream<Int>? {
        present ? RPCStream { write in try await write(1) } : nil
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
    var server = CovalentServer(onError: onError)
    server.serve(perCall: { StreamActor(actorSystem: $0, stopped: stopped) })
    return CovalentClient(server: server).resolve($Streams.self)
}

func values<Element>(of stream: RPCStream<Element>) async throws(RPCError) -> [Element] {
    var values: [Element] = []
    for try await value in stream { values.append(value) }
    return values
}

@Test func streamDeliversItsValuesInOrder() async throws {
    #expect(try await values(of: streams().count(to: 5)) == [1, 2, 3, 4, 5])
}

@Test func streamCanBeEmpty() async throws {
    #expect(try await values(of: streams().nothing()).isEmpty)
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
    await #expect(throws: RPCError.opaque) { _ = try await values(of: stream) }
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

@Test func writeWaitsUntilTheValueIsRead() async throws {
    let written = Mutex(0)
    let stream = RPCStream<Int> { write in
        for value in 0..<100 {
            try await write(value)
            written.withLock { $0 += 1 }
        }
    }
    var values = stream.makeAsyncIterator()
    #expect(try await values.next() == 0)
    try await Task.sleep(for: .milliseconds(20))
    // The first write returned once its value was taken; the second waits for the next read.
    #expect(written.withLock { $0 } == 1)
    #expect(try await values.next() == 1)
}

@Test func droppingTheIteratorStopsTheProducer() async throws {
    let (stopped, continuation) = AsyncStream<Void>.makeStream()
    let stream = RPCStream<Int> { write in
        defer { continuation.yield() }
        var value = 0
        while true {
            try await write(value)
            value += 1
        }
    }
    do {
        var values = stream.makeAsyncIterator()
        #expect(try await values.next() == 0)
    }
    var iterator = stopped.makeAsyncIterator()
    await iterator.next()
}

@Test func sharedActorFansOutToSubscribers() async throws {
    var server = CovalentServer()
    server.serve(shared: { StreamActor(actorSystem: $0) })
    let client = CovalentClient(server: server).resolve($Streams.self)

    var first = try await client.clicks().makeAsyncIterator()
    var second = try await client.clicks().makeAsyncIterator()
    #expect(try await first.next() == 0)
    #expect(try await second.next() == 0)

    try await client.click()
    #expect(try await first.next() == 1)
    #expect(try await second.next() == 1)
}

@Test func optionalStreamIsAValueThatOnlyNilEncodes() async throws {
    let seen = Mutex<[String]>([])
    let streams = streams { error in seen.withLock { $0.append("\(error)") } }
    #expect(try await streams.maybe(false) == nil)
    await #expect(throws: RPCError.opaque) { _ = try await streams.maybe(true) }
    #expect(seen.withLock { $0.count } == 1)
}

@Test func iteratingAStreamAgainThrows() async throws {
    let remote = try await streams().count(to: 2)
    #expect(try await values(of: remote) == [1, 2])
    await #expect(throws: RPCError.iteratedTwice) { _ = try await values(of: remote) }

    let local = RPCStream<Int> { write in try await write(1) }
    #expect(try await values(of: local) == [1])
    await #expect(throws: RPCError.iteratedTwice) { _ = try await values(of: local) }
}

@Test func localStreamFailsAsTheCallerWouldSee() async throws {
    let actor = StreamActor(actorSystem: CovalentActorSystem(transport: nil))
    let stream = try await actor.fail(after: 1)
    await #expect(throws: RPCError(.failedPrecondition, "Refused.")) { _ = try await values(of: stream) }
}
