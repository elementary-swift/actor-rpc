import type { IncomingMessage, ServerResponse } from "node:http";
import type { Connect, Plugin } from "vite";

export type LambdaProxyTarget = {
  port?: number;
  uri?: string;
};

const mount = "/rpc";

/** Forward `/rpc` to `sam local start-api`. The gateway sees the full path. */
export function samProxy(target: LambdaProxyTarget = {}): Plugin {
  const base = resolveURI(target, 3000);
  return rpcPlugin("sam-lambda-proxy", (req, res, path) =>
    forwardHTTP(req, res, `${base}${req.url ?? path}`, {
      hint: "sam local start-api is not running. Start it with: npm run api",
    }),
  );
}

/**
 * Wrap `/rpc` as an API Gateway REST API event, POST it to the runtime's `/invoke`
 * endpoint (`swift run Lambda`), and relay the response stream.
 */
export function directProxy(target: LambdaProxyTarget = {}): Plugin {
  const invoke = invocationURL(resolveURI(target, 7000));
  return rpcPlugin("direct-lambda-proxy", (req, res, path) =>
    forwardInvoke(req, res, path, invoke),
  );
}

function rpcPlugin(
  name: string,
  handle: (req: IncomingMessage, res: ServerResponse, path: string) => Promise<void>,
): Plugin {
  const middleware: Connect.NextHandleFunction = (req, res, next) => {
    const path = (req.url ?? "").split("?")[0];
    if (path !== mount && !path.startsWith(`${mount}/`)) {
      next();
      return;
    }
    void handle(req, res, path);
  };
  return {
    name,
    configureServer(server) {
      server.middlewares.use(middleware);
    },
    configurePreviewServer(server) {
      server.middlewares.use(middleware);
    },
  };
}

function resolveURI(target: LambdaProxyTarget, defaultPort: number): string {
  const uri = target.uri?.trim();
  if (uri) {
    return uri.endsWith("/") ? uri.slice(0, -1) : uri;
  }
  return `http://127.0.0.1:${target.port ?? defaultPort}`;
}

function invocationURL(base: string): string {
  return base.endsWith("/invoke") ? base : `${base}/invoke`;
}

async function forwardHTTP(
  req: IncomingMessage,
  res: ServerResponse,
  url: string,
  { hint }: { hint: string },
) {
  try {
    const body = req.method === "GET" || req.method === "HEAD" ? undefined : await readBody(req);
    const upstream = await fetch(url, {
      method: req.method,
      headers: outgoingHeaders(req),
      body,
    });
    res.statusCode = upstream.status;
    upstream.headers.forEach((value, name) => {
      if (name === "transfer-encoding") {
        return;
      }
      res.setHeader(name, value);
    });
    res.end(Buffer.from(await upstream.arrayBuffer()));
  } catch {
    fail(res, hint);
  }
}

async function forwardInvoke(
  req: IncomingMessage,
  res: ServerResponse,
  path: string,
  invoke: string,
) {
  const body = await readBody(req);
  const event = gatewayEvent(req, path, body);
  const aborted = new AbortController();
  res.on("close", () => aborted.abort());
  try {
    const lambda = await fetch(invoke, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(event),
      signal: aborted.signal,
    });
    await relayStream(lambda, res);
  } catch {
    if (res.headersSent) {
      res.destroy();
      return;
    }
    fail(
      res,
      "The local Lambda server is not running. Start it with: swift run Lambda",
    );
  }
}

/** A streamed response starts with its status and headers as JSON, then eight NUL bytes. */
async function relayStream(lambda: Response, res: ServerResponse) {
  if (!lambda.body) {
    throw new Error("The Lambda answered without a body.");
  }
  const separator = Buffer.alloc(8);
  let head = Buffer.alloc(0);
  let started = false;
  for await (const chunk of lambda.body) {
    if (started) {
      res.write(chunk);
      continue;
    }
    head = Buffer.concat([head, chunk]);
    const end = head.indexOf(separator);
    if (end === -1) {
      continue;
    }
    const prelude = JSON.parse(head.subarray(0, end).toString("utf8")) as {
      statusCode: number;
      headers?: Record<string, string>;
    };
    res.statusCode = prelude.statusCode;
    for (const [name, value] of Object.entries(prelude.headers ?? {})) {
      res.setHeader(name, value);
    }
    res.flushHeaders();
    started = true;
    const rest = head.subarray(end + separator.length);
    if (rest.length > 0) {
      res.write(rest);
    }
  }
  if (!started) {
    throw new Error("The response ended before its head.");
  }
  res.end();
}

function gatewayEvent(req: IncomingMessage, path: string, body: Buffer) {
  const method = req.method ?? "POST";
  const resource = `${mount}/{proxy+}`;
  return {
    resource,
    path,
    httpMethod: method,
    headers: incomingHeaders(req),
    pathParameters: { proxy: path.slice(mount.length + 1) },
    requestContext: {
      resourceId: "local",
      apiId: "local",
      domainName: "localhost",
      resourcePath: resource,
      httpMethod: method,
      requestId: "local",
      accountId: "local",
      stage: "local",
      identity: {
        sourceIp: req.socket.remoteAddress ?? "127.0.0.1",
        userAgent: req.headers["user-agent"] ?? "vite",
      },
      path,
    },
    body: body.length === 0 ? undefined : body.toString("utf8"),
    isBase64Encoded: false,
  };
}

async function readBody(req: IncomingMessage): Promise<Buffer> {
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks);
}

function incomingHeaders(req: IncomingMessage): Record<string, string> {
  const headers: Record<string, string> = {};
  for (const [name, value] of Object.entries(req.headers)) {
    if (value === undefined) {
      continue;
    }
    headers[name] = headerValue(value);
  }
  return headers;
}

function outgoingHeaders(req: IncomingMessage): Headers {
  const headers = new Headers();
  for (const [name, value] of Object.entries(req.headers)) {
    if (value === undefined || name === "host" || name === "content-length") {
      continue;
    }
    headers.set(name, headerValue(value));
  }
  return headers;
}

function headerValue(value: string | string[]): string {
  return Array.isArray(value) ? value.join(",") : value;
}

function fail(res: ServerResponse, message: string) {
  res.statusCode = 502;
  res.setHeader("content-type", "text/plain; charset=utf-8");
  res.end(message);
}
