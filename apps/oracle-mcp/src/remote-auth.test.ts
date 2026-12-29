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
const post = (headers: Record<string, string>) =>
  new Promise<number>((resolve, reject) => {
    const { port } = server.address() as { port: number };
    httpRequest(
      { host: "127.0.0.1", port, path: "/api/chat/reset", method: "POST", agent: false, headers },
      (res) => {
        res.resume();
        resolve(res.statusCode!);
      },
    )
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

it.each([
  ["no Origin", { host: "127.0.0.1:4281" }],
  ["the loopback console", { host: "127.0.0.1:4281", origin: "http://127.0.0.1:4281" }],
  ["the localhost console", { host: "localhost:4281", origin: "http://localhost:4281" }],
  ["tailscale without Origin", tailscale],
  ["the tailscale console", { ...tailscale, origin: "https://mac.tail.ts.net:8443" }],
  ["the tunnel console", { ...tunnel, origin: "https://oracle.example.com" }],
])("serves %s", async (_name, headers) => {
  expect(await post(headers)).toBe(200);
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
  ["a foreign site with the token", { ...tailscale, origin: "https://evil.example" }],
  ["the wrong tailscale port", { ...tailscale, origin: "https://mac.tail.ts.net" }],
  ["the wrong scheme", { ...tunnel, origin: "http://oracle.example.com" }],
  ["a foreign site through the tunnel", { ...tunnel, origin: "https://evil.example" }],
])("refuses %s before any route", async (_name, headers) => {
  handler.mockClear();
  expect(await post(headers)).toBe(403);
  expect(handler).not.toHaveBeenCalled();
});
