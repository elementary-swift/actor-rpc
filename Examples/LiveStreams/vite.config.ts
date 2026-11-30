import { resolve } from "node:path";
import { defineConfig } from "vite";
import swiftWasm from "@elementary-swift/vite-plugin-swift-wasm";

export default defineConfig(({ command }) => ({
  resolve: {
    alias: {
      ElementaryFlow: resolve(
        import.meta.dirname,
        ".build/checkouts/elementary-flow/css/elementary-flow.css",
      ),
    },
  },
  server: {
    // `swift run Server` listens on 8080, or on $PORT.
    proxy: { "/rpc": process.env.SERVER_URI ?? "http://127.0.0.1:8080" },
  },
  plugins: [
    swiftWasm({
      useEmbeddedSDK: true,
      js: { wasiRuntime: "uwasi" },
      extraBuildArgs: command === "build" ? ["-debug-info-format", "none"] : [],
    }),
  ],
}));
