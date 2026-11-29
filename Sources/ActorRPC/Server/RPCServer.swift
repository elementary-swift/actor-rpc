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
    private let onError: @Sendable (any Error) -> Void

    /// - Parameters:
    ///   - basePath: Where the host mounts ActorRPC, e.g. `/rpc`. No trailing slash.
    ///   - heartbeat: How often an idle stream sends a `[]` line, so proxies keep it open. `nil` sends none.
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
        let handler = RPCResultHandler()
        do {
            var decoder = try RPCInvocationDecoder(call, actorType: Act.self)
            try await system.executeDistributedTarget(
                on: actor,
                target: RemoteCallTarget(runtimeName(call.target)),
                invocationDecoder: &decoder,
                handler: handler
            )
            return try handler.takeReply()
        } catch {
            return .failure(callerError(for: error))
        }
    }

    /// Runs a stream a call returned and hands each value to `body`, as `[<value>]`. Returns what
    /// the stream failed with, as its caller sees it, or `nil` once it ends. Throws only what
    /// `body` throws, e.g. once the client is gone.
    func forEachValue(
        of stream: any RPCEncodedStream,
        _ body: (consuming GrowableEncodingBytes) async throws -> Void
    ) async throws -> RPCError? {
        var bodyFailed = false
        do {
            try await stream.forEachValue { value in
                do {
                    try await body(value)
                } catch {
                    bodyFailed = true
                    throw error
                }
            }
            return nil
        } catch where !bodyFailed {
            return callerError(for: error)
        }
    }

    /// What the caller sees of an error a call or its stream failed with. The details of an error
    /// that isn't meant for the caller go to `onError` only.
    private func callerError(for error: any Error) -> RPCError {
        switch error {
        case let error as any RPCErrorConvertible:
            return error.rpcError
        case is CancellationError:
            return .cancelled
        case let error as ExecuteDistributedTargetError:
            // The runtime's message names its internals.
            onError(error)
            return error.errorCode == .targetAccessorNotFound ? .unknownMethod : .mismatchedCall
        default:
            onError(error)
            return .opaque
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

/// Calls a server in the same process.
struct InProcessTransport: RPCTransport {
    let server: RPCServer

    func call(_ call: sending RPCCall, expecting reply: RPCReplyKind) async throws -> sending any RPCReplyReader & ~Copyable {
        try Reader(await server.reply(to: call), expecting: reply, server: server)
    }

    /// Reads a reply the server made in the same process: a value straight from the encoder's
    /// buffer, a stream as it runs.
    struct Reader: RPCReplyReader, ~Copyable {
        private var value: GrowableEncodingBytes?
        private var stream: PushedStreamReader?

        init(_ reply: consuming RPCReply, expecting kind: RPCReplyKind, server: RPCServer) throws {
            switch consume reply {
            case .value(let json):
                guard kind == .value else { throw RPCError.mismatchedCall }
                value = consume json
                stream = nil
            case .void:
                guard kind == .value else { throw RPCError.mismatchedCall }
                value = nil
                stream = nil
            case .stream(let encoded):
                guard kind == .stream else { throw RPCError.mismatchedCall }
                value = nil
                stream = PushedStreamReader { write in
                    if let failure = try await server.forEachValue(of: encoded, write) { throw failure }
                }
            case .failure(let error):
                throw error
            }
        }

        mutating func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool {
            if let json = self.value.take() {
                try value(json.span)
                return true
            }
            guard var stream = stream.take() else { return false }
            guard try await stream.next(value) else { return false }
            self.stream = consume stream
            return true
        }
    }
}

#endif
