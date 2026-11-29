/// Delivers calls to a server.
public protocol RPCTransport: Sendable {
    /// Delivers a call, and returns once the server has replied, or has started the stream it
    /// replies with, with the reader for that reply.
    ///
    /// The call borrows its target and body, so copy them to keep them. Throws ``RPCError`` when
    /// the call fails before it replies.
    func call(
        _ call: sending RPCCall,
        expecting reply: RPCReplyKind
    ) async throws -> sending any RPCReplyReader & ~Copyable
}

/// What a call's reply holds, as the method's return type says.
public enum RPCReplyKind: Sendable {
    /// One value, or none for `Void`.
    case value
    /// The values of an ``RPCStream``, as they come.
    case stream
}

/// Reads a call's reply one value at a time, in the task that reads it: no value for `Void`, one
/// for a result, and a stream's values as they come.
///
/// A stream's values come as `[<value>]`, the way JSON Lines carries them, so a line is lent as it
/// is. Dropping the reader before the reply ends cancels the call.
public protocol RPCReplyReader: ~Copyable {
    /// Lends the next value, as JSON, to `value`. Returns `false` once the reply ends, and throws
    /// ``RPCError`` when it fails. Rethrows what `value` throws.
    mutating func next(_ value: (Span<UInt8>) throws -> Void) async throws -> Bool
}
