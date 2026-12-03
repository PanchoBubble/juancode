import { constants, closeSync, fstatSync, openSync, readSync } from "node:fs";
import { join } from "node:path";
import { z } from "zod";
import {
  boundedSourceJson,
  calendarSelectionSchema,
  CALENDAR_READONLY_SCOPE,
  createCalendarSource,
} from "./assistant-calendar-source.ts";
import { createGmailSource, GMAIL_READONLY_SCOPE } from "./assistant-gmail-source.ts";
import { slackConnectorFetch } from "./assistant-slack-connector.ts";
import { createSlackSource, historyScopes } from "./assistant-slack-source.ts";
import type { AssistantStore } from "./assistant-store.ts";
import type { ReadOnlySourceAdapter } from "./assistant-sources.ts";
import { oracleDir } from "./oracle.ts";

const secret = z
  .string()
  .min(1)
  .max(4096)
  .regex(/^[^\s]+$/);
const googleGrant = z
  .object({
    clientId: secret,
    clientSecret: secret,
    refreshToken: secret,
  })
  .strict();
const window = { from: z.string().datetime(), to: z.string().datetime() };
const gmail = z
  .object({
    accountId: z.string().email(),
    labelIds: z.array(z.string()).min(1).max(20),
    excludedLabelIds: z.array(z.string()).max(20).optional(),
    ...window,
    grant: googleGrant,
  })
  .strict();
const slack = z
  .object({
    workspaceId: z.string(),
    ownerUserId: z.string(),
    credentialBindingId: z.string(),
    channels: z.array(
      z.object({ id: z.string(), kind: z.enum(["public", "private", "im", "mpim"]) }).strict(),
    ),
    ...window,
    accessToken: secret,
    scopes: z.array(z.string()).min(1).max(4),
    expiresAt: z.string().datetime(),
  })
  .strict();
// Temporary: Slack read through the owner's claude.ai connector (assistant-slack-connector.ts).
const slackConnector = slack
  .omit({ credentialBindingId: true, accessToken: true, scopes: true, expiresAt: true })
  .extend({ domain: z.string().regex(/^[a-z0-9-]{1,64}$/) })
  .strict();
const calendar = calendarSelectionSchema.innerType().extend({ grant: googleGrant }).strict();
export const assistantConnectionsSchema = z
  .object({
    version: z.literal(1),
    gmail: gmail.optional(),
    slack: slack.optional(),
    slackConnector: slackConnector.optional(),
    calendar: calendar.optional(),
  })
  .strict()
  .refine((c) => !(c.slack && c.slackConnector), "Configure either slack or slackConnector");
const tokenResponse = z.object({
  access_token: secret,
  token_type: z.string().regex(/^bearer$/i),
  expires_in: z.number().int().positive().max(86_400),
  scope: z.string().optional(),
});

function googleCredential(
  grant: z.infer<typeof googleGrant>,
  scope: string,
  transport: typeof fetch,
) {
  let token: { accessToken: string; scopes: string[]; expiresAt: string } | null = null;
  return async (signal: AbortSignal) => {
    signal.throwIfAborted();
    if (token && Date.parse(token.expiresAt) - Date.now() > 30_000) return token;
    const response = await transport("https://oauth2.googleapis.com/token", {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.any([signal, AbortSignal.timeout(8000)]),
      body: new URLSearchParams({
        grant_type: "refresh_token",
        client_id: grant.clientId,
        client_secret: grant.clientSecret,
        refresh_token: grant.refreshToken,
      }),
    });
    if (!response.ok) {
      await response.body?.cancel();
      return null;
    }
    const data = tokenResponse.parse(await boundedSourceJson(response, 16_384));
    // Gmail and Calendar grants are independent. Combined or unverified scopes
    // must not be represented to either adapter as a single approved scope.
    if (data.scope !== scope) return null;
    token = {
      accessToken: data.access_token,
      scopes: [scope],
      expiresAt: new Date(Date.now() + data.expires_in * 1000).toISOString(),
    };
    return token;
  };
}

export function createConnectedSources(
  raw: unknown,
  store: AssistantStore,
  transport: typeof fetch = fetch,
): ReadOnlySourceAdapter[] {
  const config = assistantConnectionsSchema.parse(raw);
  const sources: ReadOnlySourceAdapter[] = [];
  if (config.gmail) {
    const { grant, ...selection } = config.gmail;
    const credential = googleCredential(grant, GMAIL_READONLY_SCOPE, transport);
    sources.push(
      createGmailSource(
        { ...selection, readAndAnalyze: true, synthetic: false },
        {
          store,
          fetch: transport,
          credential: async (signal) => {
            const approved = await credential(signal);
            return approved && { ...approved, accountId: selection.accountId };
          },
        },
      ),
    );
  }
  if (config.slack) {
    const { accessToken, scopes, expiresAt, ...selection } = config.slack;
    const { workspaceId, ownerUserId, credentialBindingId } = selection;
    sources.push(
      createSlackSource(
        { ...selection, readAndAnalyze: true, synthetic: false },
        {
          store,
          fetch: async (url, init) => {
            const response = await transport(url, init);
            if (String(url) === "https://slack.com/api/auth.test" && response.ok) {
              const actual = (response.headers.get("x-oauth-scopes") ?? "")
                .split(",")
                .map((value) => value.trim())
                .filter((value) => value && value !== "identify");
              if (
                actual.length !== scopes.length ||
                scopes.some((scope) => !actual.includes(scope))
              ) {
                await response.body?.cancel();
                return new Response(null, { status: 401 });
              }
            }
            return response;
          },
          credential: async () => ({
            accessToken,
            scopes,
            expiresAt,
            workspaceId,
            ownerUserId,
            credentialBindingId,
          }),
        },
      ),
    );
  }
  if (config.slackConnector) {
    const { domain, ...selection } = config.slackConnector;
    const { workspaceId, ownerUserId } = selection;
    const credentialBindingId = "claude-connector";
    sources.push(
      createSlackSource(
        { ...selection, credentialBindingId, readAndAnalyze: true, synthetic: false },
        {
          store,
          // One `claude -p` per Slack call; the service's poll deadline stays the outer bound.
          timeoutMs: 55_000,
          fetch: slackConnectorFetch({ workspaceId, domain }),
          // No token here: the connector holds the login. The adapter's token checks are
          // satisfied with exactly the scopes its channels need; identity is still checked
          // against the connector's own user.
          credential: async () => ({
            accessToken: credentialBindingId,
            scopes: [...new Set(selection.channels.map((c) => historyScopes[c.kind]))],
            expiresAt: new Date(Date.now() + 3_600_000).toISOString(),
            workspaceId,
            ownerUserId,
            credentialBindingId,
          }),
        },
      ),
    );
  }
  if (config.calendar) {
    const { grant, ...selection } = config.calendar;
    sources.push(
      createCalendarSource(selection, {
        store,
        fetch: transport,
        credential: googleCredential(grant, CALENDAR_READONLY_SCOPE, transport),
      }),
    );
  }
  return sources;
}

export function loadConnectedSources(
  store: AssistantStore,
  path = join(oracleDir(), "assistant-connections.json"),
): ReadOnlySourceAdapter[] {
  try {
    return createConnectedSources(readConnectionFile(path) ?? { version: 1 }, store);
  } catch {
    console.warn("Assistant connections unavailable: check owner-only settings and permissions");
    return [];
  }
}

export function readConnectionFile(path: string): unknown {
  let fd: number | undefined;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stats = fstatSync(fd);
    if (!stats.isFile() || stats.uid !== process.getuid?.() || (stats.mode & 0o077) !== 0)
      throw new Error("Insecure Assistant connection file");
    const bytes = Buffer.alloc(32_769);
    let size = 0;
    while (size < bytes.length) {
      const next = readSync(fd, bytes, size, bytes.length - size, null);
      if (!next) break;
      size += next;
    }
    if (size >= bytes.length) throw new Error("Assistant connection file too large");
    return JSON.parse(bytes.subarray(0, size).toString("utf8")) as unknown;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
    throw error;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}
