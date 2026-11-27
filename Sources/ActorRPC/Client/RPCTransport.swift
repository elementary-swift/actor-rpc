/// Delivers a call to a server and lends `reply` the JSON it answers with, or no bytes for `Void`.
///
/// The call borrows its target and body, and `reply` borrows the answer, so copy them to keep
/// them. Calls `reply` once on success; a failed call throws ``RPCError`` instead.
public protocol RPCTransport: Sendable {
    nonisolated(nonsending) func send(_ call: sending RPCCall, reply: (Span<UInt8>) -> Void) async throws

    /// Delivers a call that returns an ``RPCStream``, and returns once the server has started it.
    ///
    /// Throws ``RPCError`` when the call fails before its stream starts. The default throws
    /// ``RPCError/Code/unimplemented``.
    nonisolated(nonsending) func stream(_ call: sending RPCCall) async throws -> any RPCStreamReader
}

extension RPCTransport {
    public nonisolated(nonsending) func stream(_ call: sending RPCCall) async throws -> any RPCStreamReader {
        throw RPCError.streamingUnsupported
    }
}

/// Reads the values of a running stream one at a time, in the task that iterates it.
///
/// Releasing it before the stream ends cancels the call.
public protocol RPCStreamReader: AnyObject {
    /// Lends the next value, as JSON, to `element`. Returns `false` once the stream ends, and throws
    /// ``RPCError`` when it fails. Rethrows what `element` throws.
    nonisolated(nonsending) func next(_ element: (Span<UInt8>) throws -> Void) async throws -> Bool
}
