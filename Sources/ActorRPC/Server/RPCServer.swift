#if !hasFeature(Embedded)

public import Distributed
import NewCodable

/// Hosts services and answers calls to them. Plug ``response(to:body:)`` into any HTTP server.
///
/// ```swift
/// var server = RPCServer(basePath: "/rpc")
/// server.serve(perCall: GreeterActor.init)
///
/// // In the HTTP handler for POST /rpc/*:
/// let response = await server.response(to: request, body: body)
/// // Answer with `response.head`, then write the body into the host's:
/// try await response.body.write { bytes in try await writer.write(bytes) }
/// ```
///
/// A call runs in the task that asks for the response, and a stream in the one that writes its
/// body, so task-locals the host binds (e.g. the signed-in user from its auth middleware) are
/// visible inside the distributed method.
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
    ///   - heartbeat: How often an idle stream sends a `{}` line, so proxies keep it open. `nil` sends none.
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

    /// Runs a call up to its reply. A stream runs once its reply is sent.
    func reply(to call: RPCCall) async -> RPCReply {
        switch services[call.actorID] {
        case .perCall(let make): return await reply(to: call, on: make(system))
        case .shared(let actor): return await reply(to: call, on: actor)
        case nil: return .failure(.unknownActor(call.actorID))
        }
    }

    private func reply<Act: DistributedActor>(to call: RPCCall, on actor: Act) async -> RPCReply {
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
            return .failure(RPCError(reporting: error, to: onError))
        }
        return handler.takeReply()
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

/// Calls a server in the same process.
struct InProcessTransport: RPCTransport {
    let server: RPCServer

    func send(_ call: sending RPCCall, reply: (Span<UInt8>) -> Void) async throws {
        try await self.call(call, reply: reply)
    }

    /// Like ``send(_:reply:)``, with the call only borrowed.
    func call(_ call: RPCCall, reply: (Span<UInt8>) -> Void) async throws {
        switch await server.reply(to: call) {
        case .value(let json): reply(json.span)
        case .void: reply(Span())
        case .stream: throw RPCError.mismatchedCall
        case .failure(let error): throw error
        }
    }

    func stream(_ call: sending RPCCall) async throws -> sending any RPCStreamReader & ~Copyable {
        switch await server.reply(to: call) {
        case .stream(let stream):
            return PushedStreamReader { write in
                if let failure = try await stream.run(write) { throw failure }
            }
        case .value: throw RPCError.mismatchedCall
        case .void: throw RPCError.mismatchedCall
        case .failure(let error): throw error
        }
    }
}

#endif
