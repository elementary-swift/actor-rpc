import NewCodable

/// What a call answered with. A value stays in the encoder's buffer, so a transport copies it
/// only once: into its own.
enum RPCReply: ~Copyable, Sendable {
    // TODO: GrowableEncodingBytes is likely to leave NewCodable; switch to whatever owns the bytes then.
    case value(GrowableEncodingBytes)
    case void
    case stream(RPCStreamBody)
    case failure(RPCError)
}

/// A stream a method returned, with its element type erased, which runs once the reply is sent.
struct RPCStreamBody: Sendable {
    /// Runs the stream and lends each value, as JSON, to `write`. Returns what the stream failed
    /// with, as its caller sees it, or `nil` once it ends. Throws only what `write` throws.
    let run: @Sendable (_ write: (Span<UInt8>) async throws -> Void) async throws -> RPCError?
}
