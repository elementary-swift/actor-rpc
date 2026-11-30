import CovalentRPC
import Hummingbird
import Logging

@main
struct LiveServer {
    static func main() async throws {
        let logger = Logger(label: "rpc")
        var rpc = CovalentServer(basePath: "/rpc") { logger.error("Call failed: \($0)") }
        rpc.serve(shared: LiveActor.init)
        let server = rpc

        let router = Router()
        router.post("rpc/**") { request, _ -> Response in
            let body = try await request.body.collect(upTo: 1 << 20)
            let response = await server.respond(to: request.head, body: body.readableBytesUInt8Span)
            return Response(
                status: response.head.status,
                headers: response.head.headerFields,
                body: ResponseBody { writer in
                    try await response.streamBody { try await writer.write(ByteBuffer(copying: $0)) }
                    try await writer.finish(nil)
                }
            )
        }

        let port = Int(Environment().get("PORT") ?? "") ?? 8080
        try await Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: port)))
            .runService()
    }
}

extension ByteBuffer {
    init(copying bytes: Span<UInt8>) {
        self.init()
        writeBytes(bytes.bytes)
    }
}
