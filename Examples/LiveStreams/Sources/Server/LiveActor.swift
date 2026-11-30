import CovalentRPC
import Distributed
import Logging
import Shared

/// Served as one shared actor, so every page sees the same clicks.
distributed actor LiveActor: Live {
    private static let longestCountdown = 100
    private static let logger = Logger(label: "live")

    private var clickCount = 0
    private var subscribers: [Int: AsyncStream<Int>.Continuation] = [:]
    private var nextSubscriber = 0

    distributed func countdown(from start: Int) throws -> RPCStream<Int> {
        guard (0...Self.longestCountdown).contains(start) else {
            throw RPCError(.invalidArgument, "Count down from 0 to \(Self.longestCountdown).")
        }
        return RPCStream { write in
            for value in (0...start).reversed() {
                try await write(value)
                if value > 0 { try await Task.sleep(for: .milliseconds(200)) }
            }
        }
    }

    distributed func clicks() -> RPCStream<Int> {
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriber
        nextSubscriber += 1
        subscribers[id] = continuation
        Self.logger.info("Subscribed: \(subscribers.count) listening")
        continuation.yield(clickCount)
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return RPCStream(stream)
    }

    distributed func click() {
        clickCount += 1
        for subscriber in subscribers.values { subscriber.yield(clickCount) }
    }

    private func unsubscribe(_ id: Int) {
        subscribers[id] = nil
        Self.logger.info("Unsubscribed: \(subscribers.count) listening")
    }

    var listenerCount: Int { subscribers.count }
}
