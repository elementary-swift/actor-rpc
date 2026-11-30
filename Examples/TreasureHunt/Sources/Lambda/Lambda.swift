import AWSLambdaEvents
import AWSLambdaRuntime
import CovalentRPC
import HTTPTypes

@main
struct TreasureHuntLambda {
    static func main() async throws {
        var server = CovalentServer(basePath: "/rpc") { error in print("Call failed: \(error)") }
        server.serve(perCall: TreasureHuntActor.init)
        let rpc = server

        try await LambdaRuntime { (event: APIGatewayV2Request, context: LambdaContext) in
            let response = await rpc.respond(to: HTTPRequest(event), body: event.bodyText.utf8Span.span)
            return try APIGatewayV2Response(response)
        }.run()
    }
}
