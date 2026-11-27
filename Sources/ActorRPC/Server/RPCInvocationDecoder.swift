public import Distributed
public import NewCodable

public struct RPCInvocationDecoder: DistributedTargetInvocationDecoder {
    public typealias SerializationRequirement = JSONCodable

    private let body: [UInt8]
    private let elements: [Range<Int>]
    private var next = 0
    private let actorType: any DistributedActor.Type

    #if !hasFeature(Embedded)
    init(_ call: RPCCall, actorType: any DistributedActor.Type) throws(RPCError) {
        guard isStubMethod(call.target.span) else { throw .unsupportedTarget }
        guard let elements = JSONArray.elements(of: call.body) else { throw .malformedBody }
        // The runtime requires an escapable decoder, so it can't borrow the arguments.
        self.body = Array(copying: call.body)
        self.elements = elements
        self.actorType = actorType
    }
    #endif

    /// A `@Resolvable` protocol's methods are generic over the actor, so the served actor's type
    /// is the one substitution, and the runtime checks that it conforms to the protocol.
    ///
    /// The runtime checks nothing for a method that isn't generic: it would run a method of any
    /// other actor type on the served actor. So `init` only lets a protocol's methods through.
    public mutating func decodeGenericSubstitutions() throws -> [Any.Type] { [actorType] }

    /// Arguments past the method's last are ignored: the runtime doesn't say which one is the last.
    public mutating func decodeNextArgument<Argument: JSONCodable>() throws -> Argument {
        guard next < elements.count else { throw RPCError.missingArgument }
        let range = elements[next]
        next += 1
        do {
            return try NewJSONDecoder().decode(Argument.self, from: body.span.bytes.extracting(range))
        } catch {
            throw RPCError(.invalidArgument, "Argument \(next) does not decode: \(error)")
        }
    }

    public mutating func decodeErrorType() throws -> Any.Type? { nil }

    public mutating func decodeReturnType() throws -> Any.Type? { nil }
}

public final class RPCResultHandler: DistributedTargetInvocationResultHandler {
    public typealias SerializationRequirement = JSONCodable

    /// How a call ended. A result stays in the encoder's buffer until the server hands it out.
    enum Outcome: ~Copyable {
        // TODO: GrowableEncodingBytes is likely to leave NewCodable; switch to whatever owns the bytes then.
        case value(GrowableEncodingBytes)
        case void
        /// The method returned an ``RPCStream``, which runs once the server sends it.
        case stream(any RPCStreamProducer)
        case failure(RPCError)
    }

    private(set) var outcome: Outcome = .failure(.opaque)
    private let onError: (any Error) -> Void

    init(onError: @escaping (any Error) -> Void) {
        self.onError = onError
    }

    public func onReturn<Success: JSONCodable>(value: Success) async throws {
        #if !hasFeature(Embedded)
        if let stream = value as? any RPCStreamProducer {
            outcome = .stream(stream)
            return
        }
        #endif
        outcome = .value(try NewJSONEncoder().encode(value))
    }

    public func onReturnVoid() async throws {
        outcome = .void
    }

    #if hasFeature(Embedded)
    // Embedded Swift only calls remote actors, so it never runs a call to report on.
    public func onThrow(error: any Error) async throws {
        outcome = .failure(.opaque)
    }
    #else
    public func onThrow<Err: Error>(error: Err) async throws {
        fail(with: error)
    }

    func fail(with error: any Error) {
        outcome = .failure(RPCError(reporting: error, to: onError))
    }

    /// Hands out the outcome, leaving a failure in its place.
    func takeOutcome() -> Outcome {
        var outcome = Outcome.failure(.opaque)
        swap(&outcome, &self.outcome)
        return outcome
    }
    #endif
}

#if !hasFeature(Embedded)
/// Whether a target is a method of a `@Resolvable` protocol's stub, which mangles as
/// `<length><module><length>$<protocol>…`. Only a macro can declare a `$` name.
private func isStubMethod(_ target: Span<UInt8>) -> Bool {
    var position = 0
    var moduleLength = 0
    while position < target.count, let digit = target[position].digit {
        moduleLength = moduleLength * 10 + digit
        guard moduleLength <= target.count else { return false }
        position += 1
    }
    guard position > 0 else { return false }
    position += moduleLength
    // A leading 0 marks a name that repeats words of the module's, e.g. `$Greeter` in `Greeter`.
    if position < target.count, target[position] == UInt8(ascii: "0") { position += 1 }
    while position < target.count, target[position].digit != nil { position += 1 }
    return position < target.count && target[position] == UInt8(ascii: "$")
}

extension RPCError {
    /// What the caller sees of an error a call failed with. Errors that aren't meant for the
    /// caller go to `onError`, and the caller sees ``opaque``.
    init(reporting error: any Error, to onError: (any Error) -> Void) {
        switch error {
        case let error as any RPCErrorConvertible:
            self = error.rpcError
        case is CancellationError:
            self = .cancelled
        case let error as ExecuteDistributedTargetError:
            // The runtime's message names its internals, so only `onError` sees it.
            onError(error)
            self = error.errorCode == .targetAccessorNotFound ? .unknownMethod : .mismatchedCall
        default:
            onError(error)
            self = .opaque
        }
    }
}

extension UInt8 {
    fileprivate var digit: Int? {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self) ? Int(self &- UInt8(ascii: "0")) : nil
    }
}
#endif
