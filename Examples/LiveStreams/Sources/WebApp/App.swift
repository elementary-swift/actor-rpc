import CovalentRPC
import CovalentRPCFetch
import ElementaryUI
import JavaScriptEventLoop
import JavaScriptKit
import Shared

@main
struct App {
    static func main() {
        JavaScriptEventLoop.installGlobalExecutor()

        // /rpc on the page's own origin: Vite forwards it to the server.
        let transport = RPCHTTPTransport(executor: FetchExecutor(), options: .init(basePath: "/rpc"))

        let live = CovalentClient(transport: transport).resolve($Live.self)
        Application(ContentView(live: live))
            .mount(in: .body)
    }
}
