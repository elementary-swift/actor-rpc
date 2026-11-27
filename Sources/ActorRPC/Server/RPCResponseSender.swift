#if !hasFeature(Embedded)

public import HTTPTypes

/// Sends a response head and hands out a writer for its body, like `HTTPResponseSender` of the
/// Swift HTTP API proposal.
public protocol RPCResponseSender: ~Copyable {
    associatedtype Writer: RPCBodyWriter, ~Copyable

    /// Sends the response head. The writer must be finished, or the response is aborted.
    @concurrent consuming func send(_ response: HTTPResponse) async throws -> Writer
}

/// Writes a body chunk by chunk, like `CallerAsyncWriter` of the Swift async streaming proposal.
public protocol RPCBodyWriter: ~Copyable {
    /// Writes `bytes`, waiting until the connection takes them. Throws once the client is gone.
    @concurrent mutating func write(_ bytes: Span<UInt8>) async throws

    /// Ends the body, with the trailer fields, if any.
    @concurrent consuming func finish(trailer: HTTPFields?) async throws
}

#endif
