// Pairing token for remote clients (juancode-3aq8.3), the sidecar half of
// apps/native/Sources/JuancodeServer/RemoteAuth.swift. Same file, same rules: a
// request that came through a reverse proxy (`tailscale serve` forwards to
// 127.0.0.1) or from a non-loopback peer must carry the token; loopback tools don't.
import { randomBytes, timingSafeEqual } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { NextFunction, Request, Response } from "express";

export const tokenPath = () => join(homedir(), ".juancode", "remote-token");

/** Read the token, minting it once if missing; `wx` lets a race with the app resolve to one file. */
export function loadOrCreateToken(path = tokenPath()): string {
  try {
    const t = readFileSync(path, "utf8").trim();
    if (t) return t;
  } catch {
    // missing: mint below
  }
  mkdirSync(dirname(path), { recursive: true });
  try {
    writeFileSync(path, randomBytes(32).toString("hex"), { flag: "wx", mode: 0o600 });
  } catch {
    // lost the race to the app; read what it wrote
  }
  return readFileSync(path, "utf8").trim();
}

const LOOPBACK = new Set(["127.0.0.1", "::1", "::ffff:127.0.0.1"]);

function isRemote(req: Request): boolean {
  if (!LOOPBACK.has(req.socket.remoteAddress ?? "")) return true;
  const names = Object.keys(req.headers);
  if (names.some((n) => n.startsWith("tailscale-"))) return true;
  // shortcut: a Cloudflare Access request (the documented tunnel path) is left to Access,
  // since claude.ai's connector cannot send our token; drop this once that path is retired.
  if (req.headers["cf-access-jwt-assertion"]) return false;
  return names.includes("x-forwarded-for") || names.includes("forwarded");
}

const LOOPBACK_NAMES = new Set(["127.0.0.1", "localhost", "[::1]"]);

/** True without an Origin (native clients, curl) or with exactly the origin this request was served on. */
function originAllowed(req: Request): boolean {
  const origin = req.headers.origin;
  if (origin === undefined) return true;
  const proto = req.headers["x-forwarded-proto"] ?? "http";
  // Any other scheme has the opaque origin "null", which would match `Origin: null`.
  if (proto !== "http" && proto !== "https") return false;
  let served: URL;
  try {
    served = new URL(`${proto}://${req.headers.host}`);
  } catch {
    return false;
  }
  if (origin !== served.origin) return false;
  // A foreign name straight on loopback is DNS rebinding: its page matches its own Host.
  return (
    LOOPBACK_NAMES.has(served.hostname) ||
    isRemote(req) ||
    req.headers["cf-access-jwt-assertion"] !== undefined
  );
}

/** Refuses other websites' requests (juancode-wq6i.1); register before every route. */
export function originGuard(req: Request, res: Response, next: NextFunction) {
  if (!originAllowed(req)) {
    res.status(403).json({ error: "requests from another web origin are refused" });
    return;
  }
  next();
}

/** Inspect the wire values: Node drops duplicate Authorization headers from req.headers. */
export function requestCredentials(req: Request) {
  const authorizations: string[] = [];
  for (let i = 0; i < req.rawHeaders.length; i += 2) {
    if (req.rawHeaders[i]!.toLowerCase() === "authorization")
      authorizations.push(req.rawHeaders[i + 1]!);
  }
  // Read all query entries, independently of Express's parser and parameter limit.
  const query = [...new URLSearchParams(req.originalUrl.split("?").slice(1).join("?"))].filter(
    ([key]) => key === "token" || key.startsWith("token["),
  );
  const bearer = /^[ \t]*Bearer[ \t]+([^\s,]+)[ \t]*$/i.exec(authorizations[0] ?? "")?.[1];
  const ambiguous =
    authorizations.length + query.length > 1 ||
    authorizations.some((value) => value.includes(",")) ||
    query.some(([key]) => key !== "token");
  return {
    bearer: ambiguous ? undefined : bearer,
    token: ambiguous ? undefined : (bearer ?? query[0]?.[1]),
    ambiguous,
    // Classify even malformed/alternate presentations conservatively; never fall back to Access.
    mobile: [...authorizations, ...query.map(([, value]) => value)].some((value) =>
      value.includes("jca1."),
    ),
  };
}

function matches(given: string | undefined, expected: string): boolean {
  if (!given) return false;
  const a = Buffer.from(given);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

export function remoteAuth(token: string) {
  return (req: Request, res: Response, next: NextFunction) => {
    const credentials = requestCredentials(req);
    if (credentials.ambiguous || (isRemote(req) && !matches(credentials.token, token))) {
      res.status(401).json({ error: "remote clients need the pairing token" });
      return;
    }
    next();
  };
}
