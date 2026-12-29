import { request as httpRequest, type Server } from "node:http";
import express from "express";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { originGuard, remoteAuth } from "./remote-auth.ts";

const handler = vi.fn();
let server: Server;
beforeAll(async () => {
  const app = express();
  app.use(originGuard);
  app.use(remoteAuth("secret"));
  app.use((_req, res) => {
    handler();
    res.json({ ok: true });
  });
  server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));
});
afterAll(() => new Promise<void>((resolve) => server.close(() => resolve())));

// Raw HTTP: fetch would not let the test choose Host or Origin.
const send = (headers: Record<string, string>, method = "POST", path = "/api/chat/reset") =>
  new Promise<number>((resolve, reject) => {
    const { port } = server.address() as { port: number };
    httpRequest({ host: "127.0.0.1", port, path, method, agent: false, headers }, (res) => {
      res.resume();
      resolve(res.statusCode!);
    })
      .on("error", reject)
      .end();
  });

const tailscale = {
  host: "mac.tail.ts.net:8443",
  "x-forwarded-for": "100.64.0.2",
  "x-forwarded-proto": "https",
  authorization: "Bearer secret",
};
const tunnel = {
  host: "oracle.example.com",
  "x-forwarded-for": "198.51.100.7",
  "x-forwarded-proto": "https",
  "cf-access-jwt-assertion": "synthetic",
};
const tokenPath = "/api/chat/reset?token=secret";

it.each([
  ["no Origin", { host: "127.0.0.1:4281" }],
  ["the loopback console", { host: "127.0.0.1:4281", origin: "http://127.0.0.1:4281" }],
  ["the localhost console", { host: "localhost:4281", origin: "http://localhost:4281" }],
  ["tailscale without Origin", tailscale],
  ["the tailscale console", { ...tailscale, origin: "https://mac.tail.ts.net:8443" }],
  ["IPv6 loopback", { host: "[::1]:4281" }],
  [
    "the tunnel with the token",
    { ...tunnel, authorization: "Bearer secret", origin: "https://oracle.example.com" },
  ],
])("serves %s", async (_name, headers) => {
  expect(await send(headers)).toBe(200);
  expect(await send(headers, "GET")).toBe(200);
});

it("serves the tunnel console with the token in the URL", async () => {
  expect(await send(tunnel, "GET", tokenPath)).toBe(200);
  expect(await send({ ...tunnel, origin: "https://oracle.example.com" }, "POST", tokenPath)).toBe(
    200,
  );
});

it.each([
  ["the tunnel without the token", tunnel],
  ["the tunnel with a wrong token", { ...tunnel, authorization: "Bearer wrong" }],
  ["tailscale without the token", { ...tailscale, authorization: "" }],
  ["a rebound name with a forged proxy header", { host: "evil.example", "x-forwarded-for": "::1" }],
])("asks %s for it", async (_name, headers) => {
  handler.mockClear();
  expect(await send(headers, "GET")).toBe(401);
  expect(handler).not.toHaveBeenCalled();
});

it.each([
  ["a foreign site", { host: "127.0.0.1:4281", origin: "https://evil.example" }],
  ["an opaque origin", { host: "127.0.0.1:4281", origin: "null" }],
  [
    "an opaque origin with an odd proto",
    { host: "127.0.0.1:4281", origin: "null", "x-forwarded-proto": "foo" },
  ],
  ["another local port", { host: "127.0.0.1:4281", origin: "http://127.0.0.1:42810" }],
  ["a lookalike host", { host: "127.0.0.1:4281", origin: "http://127.0.0.1:4281.evil.example" }],
  ["a rebound name", { host: "evil.example:4281", origin: "http://evil.example:4281" }],
  ["a rebound name without Origin", { host: "evil.example:4281" }],
  ["a loopback lookalike Host", { host: "127.0.0.1.evil.example:4281" }],
  [
    "a rebound name with a forged Access header",
    { host: "evil.example:4281", "cf-access-jwt-assertion": "forged" },
  ],
  [
    "a rebound console with a forged Access header",
    {
      host: "evil.example:4281",
      origin: "http://evil.example:4281",
      "cf-access-jwt-assertion": "forged",
    },
  ],
  ["a foreign site with the token", { ...tailscale, origin: "https://evil.example" }],
  ["the wrong tailscale port", { ...tailscale, origin: "https://mac.tail.ts.net" }],
  ["the wrong scheme", { ...tunnel, origin: "http://oracle.example.com" }],
  ["a foreign site through the tunnel", { ...tunnel, origin: "https://evil.example" }],
])("refuses %s before any route", async (_name, headers) => {
  handler.mockClear();
  expect(await send(headers)).toBe(403);
  expect(await send(headers, "GET")).toBe(403);
  expect(handler).not.toHaveBeenCalled();
});
