import CovalentRPC
import Distributed
import Shared
import Testing

@testable import Server

/// A client talking to a fresh server.
private func live() -> any Live {
    var server = CovalentServer()
    server.serve(shared: LiveActor.init)
    return CovalentClient(server: server).resolve($Live.self)
}

@Test func countdownEndsAtZero() async throws {
    var values: [Int] = []
    for try await value in try await live().countdown(from: 3) { values.append(value) }
    #expect(values == [3, 2, 1, 0])
}

@Test func countdownRefusesAnEndlessWait() async throws {
    await #expect(throws: RPCError.self) { _ = try await live().countdown(from: 1000) }
}

@Test func everyListenerSeesEveryClick() async throws {
    let live = live()
    var first = try await live.clicks().makeAsyncIterator()
    var second = try await live.clicks().makeAsyncIterator()
    #expect(try await first.next() == 0)
    #expect(try await second.next() == 0)

    try await live.click()
    #expect(try await first.next() == 1)
    #expect(try await second.next() == 1)
    try await live.click()
    #expect(try await first.next() == 2)
    #expect(try await second.next() == 2)
}

@Test func newListenerStartsWithTheCount() async throws {
    let live = live()
    try await live.click()
    var listener = try await live.clicks().makeAsyncIterator()
    #expect(try await listener.next() == 1)
}
