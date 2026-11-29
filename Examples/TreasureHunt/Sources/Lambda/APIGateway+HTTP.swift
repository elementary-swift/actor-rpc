import AWSLambdaEvents
import AWSLambdaRuntime
import HTTPTypes
import NIOCore

extension APIGatewayRequest {
    /// The body, empty without one. A span can't borrow from the optional `body` itself.
    var bodyText: String {
        // API Gateway only base64-encodes binary bodies, and calls are JSON.
        precondition(!isBase64Encoded, "Calls are JSON, not base64.")
        return body ?? ""
    }
}

extension HTTPRequest {
    init(_ event: APIGatewayRequest) {
        self.init(
            method: event.httpMethod,
            scheme: nil,
            authority: nil,
            path: event.path,
            headerFields: HTTPFields(
                event.headers.compactMap { name, value in
                    HTTPField.Name(name).map { HTTPField(name: $0, value: value) }
                }
            )
        )
    }
}

extension StreamingLambdaStatusAndHeadersResponse {
    init(_ response: HTTPResponse) {
        self.init(
            statusCode: response.status.code,
            headers: Dictionary(response.headerFields.map { ($0.name.canonicalName, $0.value) }) { $1 }
        )
    }
}

extension ByteBuffer {
    init(copying bytes: Span<UInt8>) {
        self.init()
        writeBytes(bytes.bytes)
    }
}
