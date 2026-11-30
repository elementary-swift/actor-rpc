/// Delivers calls to a server.
public protocol RPCTransport: Sendable {
    /// Delivers a call, and returns once the server has replied, or has started the stream it
    /// replies with, with the reply's body: the JSON of a value, empty for none, or a stream's
    /// JSON Lines as they come.
    ///
    /// The call borrows its target and body, so copy them to keep them. Throws ``RPCError`` when
    /// the call fails before it replies. Dropping the body before it ends cancels the call.
    func call(
        _ call: sending RPCCall,
        expecting reply: RPCReplyKind
    ) async throws -> sending any RPCBodyReader & ~Copyable
}

/// What a call's reply holds, as the method's return type says.
public enum RPCReplyKind: Sendable {
    /// One value, or none for `Void`.
    case value
    /// The values of an ``RPCStream``, as they come.
    case stream
}

/// Reads a body chunk by chunk, in the task that reads it.
///
/// `next` runs in its caller's isolation, as `chunk` can't leave it: in a module that doesn't
/// default to that, declare it `nonisolated(nonsending)`.
public protocol RPCBodyReader: ~Copyable {
    /// Lends the next chunk to `chunk`. Returns `false` once the body has ended. Rethrows what
    /// `chunk` throws.
    mutating func next(_ chunk: (Span<UInt8>) throws -> Void) async throws -> Bool
}

extension RPCBodyReader where Self: ~Copyable {
    /// Reads the rest of the body into one buffer.
    mutating func readToEnd() async throws -> UniqueArray<UInt8> {
        var bytes = UniqueArray<UInt8>()
        while try await next({ bytes.append(copying: $0) }) {}
        return bytes
    }
}
