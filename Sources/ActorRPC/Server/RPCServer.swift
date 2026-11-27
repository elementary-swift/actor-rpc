#if !hasFeature(Embedded)

public import Distributed
import NewCodable

/// Hosts services and answers calls to them. Plug ``respond(to:body:sender:)`` into any HTTP server.
///
/// ```swift
/// var server = RPCServer(basePath: "/rpc")
/// server.serve(perCall: GreeterActor.init)
///
/// // In the HTTP handler for POST /rpc/*:
/// let response = await server.respond(to: request, body: body) { response, body in
///     // Build the host's response type from `response` and `body`.
/// }
/// ```
///
/// A call runs in the task that called `respond`, so task-locals the host binds (e.g. the
/// signed-in user from its auth middleware) are visible inside the distributed method.
public struct RPCServer: Sendable {
    private enum Service {
        case perCall(@Sendable (RPCActorSystem) -> any DistributedActor)
        case shared(any DistributedActor)
    }

    private let system = RPCActorSystem(transport: nil)
    private var services: [RPCActorID: Service] = [:]
    let basePath: String
    let heartbeat: Duration?
    let onError: @Sendable (any Error) -> Void

    /// - Parameters:
    ///   - basePath: Where the host mounts ActorRPC, e.g. `/rpc`. No trailing slash.
    ///   - heartbeat: How often an idle stream sends an empty line, so proxies keep it open. `nil` sends none.
    ///   - onError: Sees every error whose details a call hides from its caller.
    public init(
        basePath: String = "",
        heartbeat: Duration? = .seconds(15),
        onError: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        self.basePath = basePath
        self.heartbeat = heartbeat
        self.onError = onError
    }

    /// Serves `S.serviceName` with a new actor for each call, which lives as long as the call.
    ///
    /// Calls run concurrently.
    public mutating func serve<S: RPCService>(perCall make: @escaping @Sendable (RPCActorSystem) -> S) {
        register(S.self, .perCall(make))
    }

    /// Serves `S.serviceName` with one actor for the life of the server, for state shared between calls.
    ///
    /// Calls run one at a time, as the actor isolates them.
    public mutating func serve<S: RPCService>(shared make: (RPCActorSystem) -> S) {
        register(S.self, .shared(make(system)))
    }

    private mutating func register<S: RPCService>(_: S.Type, _ service: Service) {
        let id = RPCActorID(S.self)
        precondition(services[id] == nil, "\(id) is served twice.")
        services[id] = service
    }

    /// Runs a call and lends its result to `reply` as JSON, or as no bytes for `Void`.
    ///
    /// A method that returns an ``RPCStream`` fails with ``RPCError/Code/unimplemented``.
    public nonisolated(nonsending) func handle<Reply>(
        _ call: RPCCall,
        reply: (Span<UInt8>) -> Reply
    ) async throws(RPCError) -> Reply {
        switch try await execute(call) {
        case .value(let result): return reply(result.span)
        case .void: return reply(Span())
        case .stream: throw .unexpectedStream
        case .failure(let error): throw error
        }
    }

    /// Runs a call that returns an ``RPCStream`` up to its stream, which runs in a task of its own.
    ///
    /// Throws ``RPCError`` when the call fails; the reader throws it when the stream fails.
    func stream(_ call: RPCCall) async throws(RPCError) -> any RPCStreamReader {
        switch try await execute(call) {
        case .stream(let stream):
            return PushedStreamReader { [onError] write in
                do {
                    try await stream.run(write)
                } catch {
                    throw RPCError(reporting: error, to: onError)
                }
            }
        case .value: throw .notAStream
        case .void: throw .notAStream
        case .failure(let error): throw error
        }
    }

    /// Runs a call up to its result. A stream is returned before it runs.
    nonisolated(nonsending) func execute(_ call: RPCCall) async throws(RPCError) -> RPCResultHandler.Outcome {
        switch services[call.actorID] {
        case .perCall(let make): try await run(call, on: make(system))
        case .shared(let actor): try await run(call, on: actor)
        case nil: throw .unknownActor(call.actorID)
        }
    }

    private nonisolated(nonsending) func run<Act: DistributedActor>(
        _ call: RPCCall,
        on actor: Act
    ) async throws(RPCError) -> RPCResultHandler.Outcome {
        let handler = RPCResultHandler(onError: onError)
        do {
            var decoder = try RPCInvocationDecoder(call, actorType: Act.self)
            try await system.executeDistributedTarget(
                on: actor,
                target: RemoteCallTarget(runtimeName(call.target)),
                invocationDecoder: &decoder,
                handler: handler
            )
        } catch {
            handler.fail(with: error)
        }
        switch handler.takeOutcome() {
        case .failure(let error): throw error
        case let outcome: return outcome
        }
    }
}

extension RPCClient {
    /// Calls the server's actors in-process, e.g. in tests.
    public init(server: RPCServer) {
        self.init(transport: InProcessTransport(server: server))
    }
}

/// The standard runtime's name for a target, in one allocation.
private func runtimeName(_ target: UTF8Span) -> String {
    var name = "$s"
    name.reserveCapacity(2 + target.count)
    name.append(target)
    return name
}

private struct InProcessTransport: RPCTransport {
    let server: RPCServer

    nonisolated(nonsending) func send(_ call: sending RPCCall, reply: (Span<UInt8>) -> Void) async throws {
        try await server.handle(call, reply: reply)
    }

    nonisolated(nonsending) func stream(_ call: sending RPCCall) async throws -> any RPCStreamReader {
        try await server.stream(call)
    }
}

#endif
