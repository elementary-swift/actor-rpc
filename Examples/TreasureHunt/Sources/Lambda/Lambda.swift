import AWSLambdaEvents
import AWSLambdaRuntime
import ActorRPC
import HTTPTypes
import NIOCore

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@main
struct TreasureHuntLambda {
    static func main() async throws {
        var server = RPCServer(basePath: "/rpc") { error in print("Call failed: \(error)") }
        server.serve(perCall: TreasureHuntActor.init)
        let rpc = server

        try await LambdaRuntime { event, writer, context in
            let request = try LambdaJSONEventDecoder(JSONDecoder()).decode(APIGatewayRequest.self, from: event)
            let response = await rpc.response(to: HTTPRequest(request), body: request.bodyText.utf8Span.span)
            try await writer.writeStatusAndHeaders(StreamingLambdaStatusAndHeadersResponse(response.head))
            try await response.body.write { try await writer.write(ByteBuffer(copying: $0)) }
            try await writer.finish()
        }.run()
    }
}
