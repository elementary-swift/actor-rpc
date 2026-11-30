# ActorRPC - Distributed actors over HTTP

Define your API as a Swift protocol, implement it as a [distributed actor](https://developer.apple.com/documentation/distributed) on the server, and call it from any client. No schema, no codegen.

Works with Embedded Swift in the browser!

> [!WARNING]
> **Early proof of concept. Not ready for use.**
> No releases yet. The API and the wire format will change without notice. Requires a Swift `main` snapshot and the experimental `NewCodable` branch of swift-foundation.

## Live demo

[**>> TreasureHunt <<**](https://treasure-hunt.examples.elementary.codes) is a browser game that calls its server on AWS Lambda. Source in [Examples/TreasureHunt](Examples/TreasureHunt).

## What it looks like

**Shared:** the contract.

```swift
@Resolvable
public protocol DeepThought: RPCService {
    distributed func answer(to question: String) async throws -> Int
}

extension DeepThought {
    public static var serviceName: String { "deep-thought" }
}
```

**Server:** implement it.

```swift
distributed actor DeepThoughtActor: DeepThought {
    distributed func answer(to question: String) async throws -> Int {
        try await Task.sleep(for: .seconds(7_500_000 * 365 * 24 * 60 * 60))
        return 42
    }
}
```

**Browser:** call it.

```swift
let deepThought = RPCClient(transport: transport).resolve($DeepThought.self)

let answer = try await deepThought.answer(to: "Life, the Universe and Everything") // 42
```

## Streams

A method that returns an `RPCStream` sends its values one by one, as they come:

```swift
@Resolvable
public protocol Ticker: RPCService {
    distributed func ticks() async throws -> RPCStream<Int>
}

distributed actor TickerActor: Ticker {
    distributed func ticks() -> RPCStream<Int> {
        RPCStream { write in
            for tick in 1... {
                try await write(tick)
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

for try await tick in try await ticker.ticks() { print(tick) }
```

Over HTTP the values arrive as [JSON Lines](https://jsonlines.org), with a heartbeat line while the stream is idle. Cancelling the iterating task cancels the call on the server; a client that disappears is noticed within a heartbeat or two. A dropped connection fails the stream with `RPCError.Code.unavailable`. See [Examples/LiveStreams](Examples/LiveStreams).

Bodies are lent chunk by chunk as a `Span`, both ways: the client's body reader lends each chunk it reads, and the server's response body lends each chunk to the host's writer. The response sender follows the [Swift HTTP API proposal](https://github.com/apple/swift-http-api-proposal). The executor returns its response instead of lending it, so a stream is read value by value in the iterating task.

## Setup

The browser sends calls with `fetch`, from `ActorRPCFetch`:

```swift
let transport = RPCHTTPTransport(executor: FetchExecutor(), options: .init(basePath: "/rpc"))
```

The server answers them from your HTTP handler:

```swift
var server = RPCServer(basePath: "/rpc")
server.serve(perCall: DeepThoughtActor.init)

// In your handler for POST /rpc/*:
let response = await server.respond(to: request, body: body)
// Answer with `response.head`, then write the body into your framework's:
try await response.body.write { bytes in try await writer.write(bytes) }
```

A host that sends a response in one piece, e.g. a Lambda function behind an API Gateway HTTP API, takes the whole body at once instead. That throws for a method that returns an `RPCStream`, which such a host can't serve:

```swift
let json = String(copying: try UTF8Span(validating: response.collectedBody))
```
