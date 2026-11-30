public import CovalentRPC
public import HTTPTypes
import JavaScriptKit

/// Sends requests with the browser's `fetch`, and reads responses as they arrive.
///
/// Cancelling the task that waits for a response or reads its body aborts its request.
///
/// ```swift
/// let transport = RPCHTTPTransport(
///     executor: FetchExecutor(origin: "https://api.example.com"),
///     options: .init(basePath: "/rpc")
/// )
/// ```
public struct FetchExecutor: RPCHTTPExecutor {
    /// Prefixed to every request path, e.g. `https://api.example.com`. Empty sends to the page's own origin.
    public var origin: String

    public init(origin: String = "") {
        self.origin = origin
    }

    public nonisolated(nonsending) func perform(
        _ request: HTTPRequest,
        body: Span<UInt8>
    ) async throws -> sending RPCHTTPResponse<BodyReader> {
        let headers = try Headers()
        for field in request.headerFields {
            try headers.append(field.name.rawName, field.value)
        }
        let abort = Abort(controller: try AbortController())
        let options = RequestInit(
            method: request.method.rawValue,
            headers: headers,
            body: JSTypedArray(copying: body),
            signal: try abort.controller.signal
        )
        let fetched = try await abort.onCancel { try await fetch(origin + (request.path ?? ""), options) }
        let head = HTTPResponse(status: HTTPResponse.Status(code: try fetched.status))
        // JavaScriptKit's glue hands JavaScript the stream's handle, not the stream, so a temporary
        // can be freed before `getReader` runs. Held across the call until the glue does that itself.
        let stream = try fetched.body
        let reader = try withExtendedLifetime(stream) { try stream?.getReader() }
        return RPCHTTPResponse(head: head, body: BodyReader(reader: reader, abort: abort))
    }

    /// Reads a response body as `fetch` receives it. Releasing it before the body ends aborts the request.
    public struct BodyReader: RPCBodyReader, ~Copyable {
        /// `nil` for a response without a body.
        let reader: ReadableStreamDefaultReader?
        let abort: Abort
        var ended = false
        /// Holds each chunk while it is lent, copied in from JavaScript.
        var buffer = UniqueArray<UInt8>()

        public nonisolated(nonsending) mutating func next(_ chunk: (Span<UInt8>) throws -> Void) async throws -> Bool {
            guard let reader else {
                ended = true
                return false
            }
            while true {
                let result = try await abort.onCancel { try await reader.read() }
                if result.done {
                    ended = true
                    return false
                }
                guard let value = result.value else { continue }
                let count = value.length
                buffer.removeAll()
                buffer.append(addingCount: count) { output in
                    unsafe output.withUnsafeMutableBufferPointer { bytes, initialized in
                        unsafe value.copyMemory(to: bytes.extracting(..<count))
                        initialized = count
                    }
                }
                try chunk(buffer.span)
                return true
            }
        }

        deinit {
            if !ended { try? abort.controller.abort() }
        }
    }
}

/// The page runs on one thread, so the controller is only ever used from it.
struct Abort: @unchecked Sendable {
    let controller: AbortController

    /// Runs `operation`, and aborts the request if the task is cancelled meanwhile.
    nonisolated(nonsending) func onCancel<Return>(_ operation: () async throws -> Return) async throws -> Return {
        do {
            return try await withTaskCancellationHandler(operation: operation) {
                try? controller.abort()
            }
        } catch let error as JSException {
            // Aborting rejects whatever was waiting with an `AbortError`.
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
}

@JS struct RequestInit {
    var method: String
    var headers: Headers
    var body: JSTypedArray<UInt8>
    var signal: AbortSignal
}

@JS struct ReadResult {
    var done: Bool
    var value: JSTypedArray<UInt8>?
}

@JSClass(from: .global)
struct Headers {
    @JSFunction init() throws(JSException)
    @JSFunction func append(_ name: String, _ value: String) throws(JSException)
}

@JSClass(from: .global)
struct AbortController {
    @JSFunction init() throws(JSException)
    @JSGetter var signal: AbortSignal
    @JSFunction func abort() throws(JSException)
}

@JSClass(from: .global)
struct AbortSignal {}

@JSClass(from: .global)
struct Response {
    @JSGetter var status: Int
    @JSGetter var body: ReadableStream?
}

@JSClass(from: .global)
struct ReadableStream {
    @JSFunction func getReader() throws(JSException) -> ReadableStreamDefaultReader
}

@JSClass(from: .global)
struct ReadableStreamDefaultReader {
    @JSFunction func read() async throws(JSException) -> ReadResult
}

@JSFunction(from: .global)
func fetch(_ input: String, _ init: RequestInit) async throws(JSException) -> Response

extension JSTypedArray<UInt8> {
    /// JavaScriptKit copies from a pointer, not a span; the pointer doesn't outlive the copy.
    fileprivate convenience init(copying bytes: Span<UInt8>) {
        self.init(unsafelyWrapping: bytes.withUnsafeBufferPointer { JSTypedArray(buffer: $0).jsObject })
    }
}
