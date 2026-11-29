import NewCodable

/// What a call answered with. A value stays in the encoder's buffer, so a transport copies it
/// only once: into its own.
enum RPCReply: ~Copyable, Sendable {
    // TODO: GrowableEncodingBytes is likely to leave NewCodable; switch to whatever owns the bytes then.
    case value(GrowableEncodingBytes)
    case void
    /// Runs once the reply is sent, through ``RPCServer/forEachValue(of:_:)``.
    case stream(any RPCEncodedStream)
    case failure(RPCError)
}
