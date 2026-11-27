import ActorRPC
import Hummingbird
import Logging

@main
struct LiveServer {
    static func main() async throws {
        let logger = Logger(label: "rpc")
        var rpc = RPCServer(basePath: "/rpc") { logger.error("Call failed: \($0)") }
        rpc.serve(shared: LiveActor.init)
        let server = rpc

        let router = Router()
        router.post("rpc/**") { request, _ -> Response in
            let body = try await request.body.collect(upTo: 1 << 20)
            let response = await server.response(to: request.head, body: body.readableBytesUInt8Span)
            return Response(
                status: response.head.status,
                headers: response.head.headerFields,
                body: ResponseBody { writer in
                    var writer = BodyWriter(base: writer)
                    try await response.body.write(into: &writer)
                    try await writer.finish(trailer: nil)
                }
            )
        }

        let port = Int(Environment().get("PORT") ?? "") ?? 8080
        try await Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: port)))
            .runService()
    }
}

/// Writes ActorRPC's body to Hummingbird's.
struct BodyWriter: RPCBodyWriter {
    var base: any ResponseBodyWriter

    mutating func write(_ bytes: Span<UInt8>) async throws {
        var buffer = ByteBuffer()
        buffer.writeBytes(bytes.bytes)
        try await base.write(buffer)
    }

    consuming func finish(trailer: HTTPFields?) async throws {
        try await base.finish(trailer)
    }
}
