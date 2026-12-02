import { spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { closeSync, mkdirSync, openSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { z } from "zod";
import { boundedSourceJson, CALENDAR_READONLY_SCOPE } from "./assistant-calendar-source.ts";
import { assistantConnectionsSchema, readConnectionFile } from "./assistant-connected-sources.ts";
import { GMAIL_READONLY_SCOPE } from "./assistant-gmail-source.ts";
import { oracleDir } from "./oracle.ts";

const googleClient = z.object({
  installed: z.object({
    client_id: z.string().endsWith(".apps.googleusercontent.com"),
    client_secret: z.string().min(1).max(4096),
  }),
});
const token = z.object({
  refresh_token: z
    .string()
    .min(1)
    .max(4096)
    .regex(/^[^\s]+$/),
  scope: z.string(),
});

export async function authorizeGoogle(
  client: z.infer<typeof googleClient>["installed"],
  scope: typeof GMAIL_READONLY_SCOPE | typeof CALENDAR_READONLY_SCOPE,
  account: string,
  openBrowser: (url: URL) => void,
  fetchToken: typeof fetch = fetch,
) {
  const verifier = randomBytes(32).toString("base64url");
  const state = randomBytes(32).toString("base64url");
  const signal = AbortSignal.timeout(180_000);
  let accept: (code: string) => void;
  let reject: (error: Error) => void;
  const callback = new Promise<string>((resolve, refuse) => {
    accept = resolve;
    reject = refuse;
  });
  const server = createServer((req, res) => {
    res.setHeader("Cache-Control", "no-store");
    res.setHeader("Content-Type", "text/plain; charset=utf-8");
    const url = URL.parse(req.url ?? "/", "http://127.0.0.1");
    const codes = url?.searchParams.getAll("code") ?? [];
    if (
      signal.aborted ||
      req.method !== "GET" ||
      url?.pathname !== "/oauth/callback" ||
      req.headers.host !== host ||
      url.searchParams.getAll("state").length !== 1 ||
      url.searchParams.get("state") !== state
    ) {
      res.writeHead(400).end("This authorization response did not match the current request.");
      return;
    }
    if (
      codes.length !== 1 ||
      !codes[0] ||
      codes[0].length > 4096 ||
      url.searchParams.has("error")
    ) {
      res.writeHead(400).end("Authorization was declined or incomplete. Return to Juancode.");
      reject(new Error("Google authorization did not return a single code"));
      return;
    }
    res.end("Authorization received. You can close this window and return to Juancode.");
    accept(codes[0]);
  });
  let host = "";
  const cancel = () => reject(new Error("Google authorization timed out"));
  try {
    await new Promise<void>((resolve, error) => {
      server.once("error", error);
      server.listen(0, "127.0.0.1", resolve);
    });
    const address = server.address();
    if (!address || typeof address === "string") throw new Error("Loopback unavailable");
    host = `127.0.0.1:${address.port}`;
    const redirect = `http://${host}/oauth/callback`;
    const url = new URL("https://accounts.google.com/o/oauth2/v2/auth");
    url.search = new URLSearchParams({
      client_id: client.client_id,
      response_type: "code",
      redirect_uri: redirect,
      scope,
      state,
      code_challenge: createHash("sha256").update(verifier).digest("base64url"),
      code_challenge_method: "S256",
      access_type: "offline",
      prompt: "consent",
      login_hint: account,
    }).toString();
    signal.addEventListener("abort", cancel, { once: true });
    openBrowser(url);
    const code = await callback;
    const response = await fetchToken("https://oauth2.googleapis.com/token", {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(8000),
      body: new URLSearchParams({
        client_id: client.client_id,
        client_secret: client.client_secret,
        code,
        code_verifier: verifier,
        grant_type: "authorization_code",
        redirect_uri: redirect,
      }),
    });
    if (!response.ok) {
      await response.body?.cancel();
      throw new Error("Google did not accept the authorization code");
    }
    const result = token.parse(await boundedSourceJson(response, 16_384));
    if (result.scope !== scope)
      throw new Error("Google did not grant exactly the requested read-only scope");
    return {
      clientId: client.client_id,
      clientSecret: client.client_secret,
      refreshToken: result.refresh_token,
    };
  } finally {
    signal.removeEventListener("abort", cancel);
    server.close();
    server.closeAllConnections();
  }
}

function save(kind: "gmail" | "calendar" | "slack", value: unknown) {
  const selected = assistantConnectionsSchema.parse({ version: 1, [kind]: value })[kind];
  if (!selected) throw new Error("Assistant connection is missing");
  mkdirSync(oracleDir(), { mode: 0o700, recursive: true });
  const path = join(oracleDir(), "assistant-connections.json");
  const lock = path + ".lock";
  const fd = openSync(lock, "wx", 0o600);
  const temp = path + "." + randomBytes(8).toString("hex");
  try {
    const latest = assistantConnectionsSchema.parse(readConnectionFile(path) ?? { version: 1 });
    writeFileSync(temp, JSON.stringify({ ...latest, [kind]: selected }, null, 2) + "\n", {
      flag: "wx",
      mode: 0o600,
    });
    renameSync(temp, path);
  } finally {
    closeSync(fd);
    rmSync(lock, { force: true });
    rmSync(temp, { force: true });
  }
  console.log(
    "Saved locally. Restart the Assistant sidecar and enable analysis for this source on the Mac.",
  );
}

async function main() {
  const [kind, clientPath, selectionPath] = process.argv.slice(2);
  if (kind === "slack" && clientPath && !selectionPath) {
    save(kind, readConnectionFile(clientPath));
    return;
  }
  if ((kind !== "gmail" && kind !== "calendar") || !clientPath || !selectionPath) {
    console.error(
      "Usage: pnpm assistant:connect <gmail|calendar> <private OAuth client JSON> <selection JSON>",
    );
    console.error("       pnpm assistant:connect slack <private Slack grant JSON>");
    process.exitCode = 1;
    return;
  }
  const client = googleClient.parse(readConnectionFile(clientPath)).installed;
  const selection = z
    .object({ accountId: z.string().email() })
    .passthrough()
    .parse(readConnectionFile(selectionPath));
  const placeholder = {
    clientId: "validation",
    clientSecret: "validation",
    refreshToken: "validation",
  };
  assistantConnectionsSchema.parse({ version: 1, [kind]: { ...selection, grant: placeholder } });
  assistantConnectionsSchema.parse(
    readConnectionFile(join(oracleDir(), "assistant-connections.json")) ?? { version: 1 },
  );
  console.log("Approve the requested read-only access in your browser.");
  const grant = await authorizeGoogle(
    client,
    kind === "gmail" ? GMAIL_READONLY_SCOPE : CALENDAR_READONLY_SCOPE,
    selection.accountId,
    (url) => {
      if (spawnSync("open", [url.href], { stdio: "ignore" }).status !== 0)
        throw new Error("Could not open the authorization page");
    },
  );
  save(kind, { ...selection, grant });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main().catch(() => {
    console.error(
      "Authorization did not complete. Check the private credentials, selection and browser consent.",
    );
    process.exitCode = 1;
  });
}
