import { execFile, spawn } from "node:child_process";
import { createServer, request, type Server } from "node:http";
import {
  chmod,
  mkdir,
  mkdtemp,
  readFile,
  realpath,
  rename,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { afterEach, expect, it } from "vitest";
import { bindBeadsBrief } from "./beads-brief.ts";
import { bindNodBoard } from "./nod-board.ts";
import { createNodApp } from "./nod-mcp.ts";

const token = "a3".repeat(32);
const nextToken = "c9".repeat(32);
const cleanup: (() => Promise<unknown>)[] = [];
afterEach(async () => {
  for (const close of cleanup.splice(0).reverse()) await close();
});
const issue = (id: string, extra = {}) => ({
  id,
  title: id,
  status: "open",
  priority: 2,
  dependency_count: 0,
  updated_at: "2026-12-01T12:00:00Z",
  ...extra,
});
async function fixture() {
  const project = await realpath(await mkdtemp(join(tmpdir(), "nod-synthetic-")));
  cleanup.push(() => rm(project, { recursive: true, force: true }));
  const store = join(project, ".beads");
  await mkdir(join(store, "embeddeddolt"), { recursive: true });
  await writeFile(join(store, "config.yaml"), "# minimal synthetic fixture\n");
  await writeFile(
    join(store, "metadata.json"),
    JSON.stringify({
      database: "dolt",
      backend: "dolt",
      dolt_mode: "embedded",
      dolt_database: "synthetic",
      project_id: "678c8cb0-a46c-4e1d-b581-a86d8da72466",
    }),
  );
  const bin = join(project, "bin");
  await mkdir(bin);
  await writeFile(
    join(bin, "bd"),
    `#!${process.execPath}
const fs = require('node:fs');
const path = require('node:path');
const args = process.argv.slice(2);
const cwd = process.cwd();
const data = JSON.parse(fs.readFileSync(path.join(cwd, 'responses.json'), 'utf8'));
const store = process.env.BEADS_DIR;
const prefix = ['--readonly', '--sandbox', '--db', path.join(store, 'embeddeddolt')];
if (process.env.BEADS_DB !== prefix[3]) process.exit(94);
if (JSON.stringify(args.slice(0,4)) !== JSON.stringify(prefix) || args.at(-1) !== '--json') process.exit(91);
if (process.env.JUANCODE_NOD_TOKEN || process.env.NOD_AUTH_TOKEN || process.env.JUANCODE_BD_BIN || process.env.BEADS_DATABASE) process.exit(92);
const command = args[4];
fs.appendFileSync(path.join(cwd, 'calls.jsonl'), JSON.stringify(args) + '\\n');
if (data.fail === command || (data.fail === 'closed' && args.includes('--status'))) { console.error('sensitive backend diagnostic'); process.exit(3); }
if (data.hang === command) { fs.writeFileSync(path.join(cwd, 'child.pid'), String(process.pid)); setTimeout(() => process.exit(0), 30000); return; }
if (data.large === command) { console.log('x'.repeat(9 * 1024 * 1024)); return; }
let result;
if (command === 'where' && args.length === 6) result = data.where || {path: store, database_path: prefix[3]};
else if (command === 'list' && JSON.stringify(args.slice(5,-1)) === JSON.stringify(['--brief','--all','--limit','1001'])) result = data.all;
else if (command === 'list' && JSON.stringify(args.slice(5,-1)) === JSON.stringify(['--brief','--status','closed','--sort','closed','--limit','21'])) result = data.closed;
else if (command === 'ready' && JSON.stringify(args.slice(5,-1)) === JSON.stringify(['--brief','--limit','1001'])) result = data.ready;
else if (command === 'dep' && args[5] === 'list' && args.slice(6,-1).every(id => data.all.some(row => row.id === id))) { const ids = args.slice(6,-1); const found = data.edges.filter(e => ids.includes(e.issue_id)); result = ids.length === 1 ? (Object.hasOwn(data, 'singleton') ? data.singleton : found.map(e => ({...data.all.find(r => r.id === e.depends_on_id), id: e.depends_on_id, dependency_type: e.type}))) : found; }
else if (command === 'show' && args.length === 7) result = data.detail || data.all.concat(data.closed).filter(r => r.id === args[5]);
else process.exit(93);
console.log(JSON.stringify(result));
`,
  );
  await chmod(join(bin, "bd"), 0o700);
  const env: NodeJS.ProcessEnv = {
    PATH: bin,
    HOME: process.env.HOME,
    TMPDIR: process.env.TMPDIR,
    JUANCODE_NOD_PROJECT: project,
    JUANCODE_NOD_STORE: store,
    JUANCODE_NOD_PORT: "19499",
    JUANCODE_NOD_TOKEN: token,
    NOD_AUTH_TOKEN: "must-not-be-reused",
    JUANCODE_BD_BIN: "must-not-run",
  };
  const data = {
    all: [
      issue("fixture-ready", { owner: "DO_NOT_EXPOSE", description: "DO_NOT_EXPOSE" }),
      issue("fixture-blocked", { dependency_count: 1 }),
      issue("fixture-progress", { status: "in_progress" }),
      issue("fixture-deferred", { status: "deferred" }),
    ],
    ready: [issue("fixture-ready")],
    closed: [issue("fixture-done", { status: "closed", closed_at: "2026-12-01T12:30:00Z" })],
    edges: [{ issue_id: "fixture-blocked", depends_on_id: "fixture-ready", type: "blocks" }],
  };
  const setData = (value: unknown) =>
    writeFile(join(project, "responses.json"), JSON.stringify(value));
  await setData(data);
  return { project, store, env, data, setData };
}

async function host(env: NodeJS.ProcessEnv) {
  const server: Server = createServer();
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  cleanup.push(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });
  const port = (server.address() as { port: number }).port;
  const { app } = await createNodApp({ ...env, JUANCODE_NOD_PORT: String(port) });
  server.on("request", app);
  return {
    server,
    port,
    send: (
      body?: unknown,
      extra: string[] = [],
      path = "/mcp",
      method = body === undefined ? "GET" : "POST",
      bearer = token,
    ) =>
      new Promise<{ status: number; text: string; headers: Record<string, unknown> }>(
        (resolve, reject) => {
          const payload = body === undefined ? undefined : JSON.stringify(body);
          const req = request(
            {
              host: "127.0.0.1",
              port,
              path,
              method,
              agent: false,
              headers: [
                "Host",
                `127.0.0.1:${port}`,
                "Authorization",
                `Bearer ${bearer}`,
                "Content-Type",
                "application/json",
                "Accept",
                "application/json, text/event-stream",
                "Connection",
                "close",
                ...(payload ? ["Content-Length", String(Buffer.byteLength(payload))] : []),
                ...extra,
              ],
            },
            (res) => {
              let text = "";
              res.setEncoding("utf8");
              res.on("data", (chunk: string) => {
                text += chunk;
              });
              res.on("error", reject);
              res.on("end", () => resolve({ status: res.statusCode!, text, headers: res.headers }));
            },
          );
          req.on("error", reject);
          req.end(payload);
        },
      ),
  };
}
const rpc = (method: string, params?: unknown) => ({ jsonrpc: "2.0", id: 1, method, params });
const call = (name = "project_board", args = {}) => rpc("tools/call", { name, arguments: args });

it("serves only the board, with evidence-based ready/blocked/completed and no sensitive fields", async () => {
  const f = await fixture();
  const { send } = await host(f.env);
  const init = await send(
    rpc("initialize", {
      protocolVersion: "2025-11-25",
      capabilities: {},
      clientInfo: { name: "synthetic", version: "1" },
    }),
  );
  expect(init.status).toBe(200);
  expect(init.headers["mcp-session-id"]).toBeUndefined();
  const list = JSON.parse((await send(rpc("tools/list"))).text);
  expect(list.result.tools.map((t: { name: string }) => t.name)).toEqual(["project_board"]);
  expect(list.result.tools[0].inputSchema.additionalProperties).toBe(false);
  const response = await send(call());
  const board = JSON.parse(JSON.parse(response.text).result.content[0].text);
  expect(board.state).toBe("available");
  expect(board.issues.find((r: { id: string }) => r.id === "fixture-ready")).toMatchObject({
    ready: true,
    blocked: false,
  });
  expect(board.issues.find((r: { id: string }) => r.id === "fixture-blocked")).toMatchObject({
    ready: false,
    blocked: true,
    blockingEdges: [{ id: "fixture-ready", status: "open" }],
  });
  expect(board.issues.find((r: { id: string }) => r.id === "fixture-progress")).toMatchObject({
    ready: false,
    blocked: false,
  });
  expect(board.issues.find((r: { id: string }) => r.id === "fixture-deferred")).toMatchObject({
    ready: false,
    blocked: false,
  });
  expect(board.recentCompleted[0]).toMatchObject({
    status: "closed",
    closedAt: "2026-12-01T12:30:00Z",
  });
  expect(board.coverage).toMatchObject({
    issues: "complete",
    ready: "complete",
    recentCompleted: "complete",
  });
  expect(response.text).not.toContain("DO_NOT_EXPOSE");
  expect(response.text).not.toContain(f.project);
  const callsBefore = await readFile(join(f.project, "calls.jsonl"), "utf8");
  for (const name of [
    "dispatch",
    "oracle_issues",
    "project_overview",
    "bd_create",
    "project_board/../dispatch",
  ]) {
    expect(JSON.parse((await send(call(name))).text).result.isError).toBe(true);
  }
  for (const args of [
    { project: "/another" },
    { path: "../" },
    { command: "create" },
    { store: f.store },
  ]) {
    expect(JSON.parse((await send(call("project_board", args))).text).result.isError).toBe(true);
  }
  expect(await readFile(join(f.project, "calls.jsonl"), "utf8")).toBe(callsBefore);
});

it("checks Host/Origin/auth/extra credentials before every MCP operation and session method", async () => {
  const f = await fixture();
  const { send, port } = await host(f.env);
  const before = await readFile(join(f.project, "calls.jsonl"), "utf8");
  const attacks = [
    ["Host", "evil.example"],
    ["Host", `127.0.0.1:${port}`],
    ["Origin", "https://evil.example"],
    ["Origin", "null"],
    ["Origin", `http://127.0.0.1:${port}`, "Origin", `http://127.0.0.1:${port}`],
    ["Authorization", `Bearer ${token}`],
    ["Authorization", `Bearer ${nextToken}`],
    ["Cookie", `token=${token}`],
    ["X-API-Key", token],
    ["X-Auth-Token", token],
    ["CF-Access-Authenticated-User-Email", "synthetic@example.invalid"],
    ["X-Forwarded-Host", `127.0.0.1:${port}`],
    ["Forwarded", "for=127.0.0.1"],
    ["Proxy-Authorization", `Bearer ${token}`],
  ];
  for (const body of [rpc("initialize", {}), rpc("tools/list"), call()]) {
    for (const headers of attacks)
      expect((await send(body, headers)).status).toBeGreaterThanOrEqual(400);
    expect((await send(body, [], "/mcp", "POST", nextToken)).status).toBe(401);
    for (const path of [
      "/mcp?token=anything",
      "/mcp?project=other",
      "/mcp/",
      "/api/dispatch",
      "/../mcp",
    ]) {
      expect((await send(body, [], path)).status).toBe(403);
    }
    expect((await send(body, ["Mcp-Session-Id", "old-session"])).status).toBe(400);
  }
  for (const method of ["GET", "DELETE", "OPTIONS"]) {
    expect((await send(undefined, [], "/mcp", method, nextToken)).status).toBe(401);
    expect((await send(undefined, [], "/mcp", method)).status).toBe(405);
  }
  expect(await readFile(join(f.project, "calls.jsonl"), "utf8")).toBe(before);
  expect((await send(rpc("tools/list"), ["Origin", `http://127.0.0.1:${port}`])).status).toBe(200);
});

it("accepts a case-insensitive Bearer scheme but no missing, malformed or alternate credential", async () => {
  const f = await fixture();
  const { port } = await host(f.env);
  async function auth(value?: string) {
    return new Promise<number>((resolve, reject) => {
      const req = request(
        {
          host: "127.0.0.1",
          port,
          path: "/mcp",
          method: "GET",
          headers: {
            Host: `127.0.0.1:${port}`,
            ...(value === undefined ? {} : { Authorization: value }),
          },
        },
        (res) => {
          res.resume();
          res.on("end", () => resolve(res.statusCode!));
        },
      );
      req.on("error", reject);
      req.end();
    });
  }
  for (const scheme of ["bearer", "BEARER", "bEaReR"])
    expect(await auth(`${scheme} ${token}`)).toBe(405);
  for (const value of [
    undefined,
    "",
    `Basic ${token}`,
    `Bearer  ${token}`,
    `Bearer ${token}, Bearer ${token}`,
    `Bearer ${token} extra`,
    "Bearer must-not-be-reused",
  ]) {
    expect(await auth(value)).toBe(401);
  }
});

it("uses fresh process credentials: old access and session IDs do not authorize a replacement", async () => {
  const f = await fixture();
  const { send } = await host({ ...f.env, JUANCODE_NOD_TOKEN: nextToken });
  expect((await send(rpc("tools/list"))).status).toBe(401);
  expect((await send(rpc("tools/list"), [], "/mcp", "POST", nextToken)).status).toBe(200);
  expect(
    (await send(rpc("tools/list"), ["Mcp-Session-Id", "previous"], "/mcp", "POST", nextToken))
      .status,
  ).toBe(400);
});

it("distinguishes empty, bounded partial/unknown and unavailable without fabricating evidence", async () => {
  const f = await fixture();
  const board = await bindNodBoard(f.env);
  await f.setData({ all: [], ready: [], closed: [], edges: [] });
  expect(await board()).toMatchObject({ state: "empty", issues: [], recentCompleted: [] });
  const all = Array.from({ length: 1001 }, (_, n) => issue(`fixture-${n}`));
  all[0] = issue("fixture-0", { dependency_count: 1 });
  await f.setData({
    all,
    ready: Array.from({ length: 1001 }, (_, n) => issue(`ready-${n}`)),
    closed: Array.from({ length: 21 }, (_, n) =>
      issue(`closed-${n}`, { status: "closed", closed_at: "2026-12-01T12:00:00Z" }),
    ),
    edges: [{ issue_id: "fixture-0", depends_on_id: "not-covered", type: "blocks" }],
  });
  const partial = await board();
  expect(partial).toMatchObject({
    state: "available",
    coverage: { issues: "partial", ready: "partial", recentCompleted: "partial" },
  });
  expect("issues" in partial && partial.issues?.length).toBe(1000);
  expect("issues" in partial && partial.issues?.[0]).toMatchObject({ ready: null, blocked: null });
  expect("recentCompleted" in partial && partial.recentCompleted?.length).toBe(20);
  for (const fail of ["ready", "list", "dep", "where", "closed"]) {
    await f.setData({ ...f.data, fail });
    expect(await board()).toEqual({
      state: "unavailable",
      reason: "Bound Beads store or read evidence unavailable",
    });
  }
  for (const invalid of [
    { ...f.data, ready: null },
    { ...f.data, ready: [f.data.ready[0], f.data.ready[0]] },
    { ...f.data, all: [], ready: f.data.ready, edges: [] },
    { ...f.data, closed: [f.data.closed[0], f.data.closed[0]] },
    { ...f.data, closed: null },
    { ...f.data, closed: [issue("done", { status: "closed" })] },
    { ...f.data, closed: [issue("done", { status: "closed", closed_at: "1" })] },
    { ...f.data, edges: [] },
    { ...f.data, all: [f.data.all[0], f.data.all[0]] },
    { ...f.data, where: { path: "/other", database_path: "/other/db" } },
  ]) {
    await f.setData(invalid);
    expect(await board()).toMatchObject({ state: "unavailable" });
  }
});

it("shares the scoped reader with the pilot and resolves only evidenced ticket IDs", async () => {
  const f = await fixture();
  const other = await fixture();
  const reader = await bindBeadsBrief({ project: f.project, store: f.store }, f.env);
  expect(reader.binding).toEqual({ project: f.project, store: f.store });
  expect(await reader.board()).toEqual(await (await bindNodBoard(f.env))());
  const parent = issue("fixture-parent");
  const unknown = issue("fixture-unknown", { dependency_count: 1 });
  await f.setData({
    ...f.data,
    all: [...f.data.all, parent, unknown],
    edges: [
      ...f.data.edges,
      { issue_id: parent.id, depends_on_id: "fixture-ready", type: "parent-child" },
      { issue_id: unknown.id, depends_on_id: "other-project-id", type: "blocks" },
    ],
  });
  const board = await reader.board();
  expect(
    board.state !== "unavailable" && board.issues.find((r) => r.id === parent.id),
  ).toMatchObject({ ready: false, blocked: false, blockingEdges: [] });
  expect(
    board.state !== "unavailable" && board.issues.find((r) => r.id === unknown.id),
  ).toMatchObject({
    blocked: null,
    blockingEdges: [{ id: "other-project-id", status: "unknown" }],
  });
  expect(await reader.detail("fixture-ready")).toMatchObject({
    state: "available",
    ticket: { id: "fixture-ready", description: "DO_NOT_EXPOSE", ready: true },
  });
  expect(await reader.detail("fixture-done")).toMatchObject({
    state: "available",
    ticket: { status: "closed" },
  });
  const before = await readFile(join(f.project, "calls.jsonl"), "utf8");
  for (const id of ["--help", "../other", "bad/id", "x".repeat(82)]) {
    expect(await reader.detail(id)).toMatchObject({ state: "unavailable" });
  }
  expect(await readFile(join(f.project, "calls.jsonl"), "utf8")).toBe(before);
  expect(await reader.detail("other-project-id")).toEqual({
    state: "not_found",
    id: "other-project-id",
  });
  const calls = await readFile(join(f.project, "calls.jsonl"), "utf8");
  expect(calls).not.toContain('"show","other-project-id"');
  expect(await readFile(join(other.project, "calls.jsonl"), "utf8").catch(() => "")).toBe("");
  const mixed = {
    ...f.data,
    all: [issue("proof", { dependency_count: 1 }), issue("target"), issue("parent")],
    ready: [],
    closed: [],
    edges: [
      { issue_id: "proof", depends_on_id: "target", type: "blocks" },
      { issue_id: "proof", depends_on_id: "parent", type: "parent-child" },
    ],
  };
  await f.setData(mixed);
  expect(await reader.board()).toMatchObject({ state: "available" });
  for (const edges of [
    mixed.edges.slice(1),
    [...mixed.edges, mixed.edges[0]],
    [...mixed.edges, { ...mixed.edges[0], type: "related" }],
    [{ ...mixed.edges[0], type: "related" }],
  ]) {
    await f.setData({ ...mixed, edges });
    expect(await reader.board()).toMatchObject({ state: "unavailable" });
    expect(await reader.detail("proof")).toMatchObject({ state: "unavailable" });
  }
  for (const detail of [
    [],
    [issue("wrong-id")],
    [issue("fixture-ready", { description: 7 })],
    [issue("fixture-ready", { updated_at: "2026-12-02T12:00:00Z" })],
  ]) {
    await f.setData({ ...f.data, detail });
    expect(await reader.detail("fixture-ready")).toMatchObject({ state: "unavailable" });
  }
});

it("sorts recent completions before capping and refuses detail outside partial evidence", async () => {
  const f = await fixture();
  const reader = await bindBeadsBrief({ project: f.project, store: f.store }, f.env);
  await f.setData({
    ...f.data,
    closed: Array.from({ length: 21 }, (_, n) =>
      issue(`done-${n}`, {
        status: "closed",
        closed_at: `2026-12-${String(n + 1).padStart(2, "0")}T12:00:00Z`,
      }),
    ),
  });
  const board = await reader.board();
  expect(board.state !== "unavailable" && board.recentCompleted.map((r) => r.id)).toEqual(
    Array.from({ length: 20 }, (_, n) => `done-${20 - n}`),
  );
  expect(await reader.detail("done-0")).toMatchObject({ state: "unavailable" });
});

it("bounds output and kills a timed-out reader subprocess", async () => {
  const f = await fixture();
  const reader = await bindBeadsBrief({ project: f.project, store: f.store }, f.env);
  await f.setData({ ...f.data, large: "ready" });
  expect(await reader.board()).toMatchObject({ state: "unavailable" });
  await f.setData({ ...f.data, hang: "ready" });
  try {
    expect(await reader.board()).toMatchObject({ state: "unavailable" });
    const pid = Number(await readFile(join(f.project, "child.pid"), "utf8"));
    expect(() => process.kill(pid, 0)).toThrow();
  } finally {
    const pid = Number(await readFile(join(f.project, "child.pid"), "utf8").catch(() => "0"));
    if (pid > 0) {
      try {
        process.kill(pid, "SIGKILL");
      } catch {
        /* already reaped */
      }
    }
  }
}, 25000);

it("fails closed on environment, canonical path, store, redirect, backend and config escapes", async () => {
  const f = await fixture();
  const other = await fixture();
  for (const name of ["config.local.yaml", "routes.jsonl"]) {
    await writeFile(join(f.store, name), "database: /other");
    await expect(bindNodBoard(f.env)).rejects.toThrow();
    await rm(join(f.store, name));
  }
  const before = await readFile(join(other.project, "calls.jsonl"), "utf8").catch(() => "");
  for (const key of [
    "BEADS_DIR",
    "BEADS_DB",
    "BEADS_DATABASE",
    "BD_DB",
    "DOLT_ROOT_PATH",
    "BEADS_DOLT_SERVER_HOST",
  ]) {
    await expect(bindNodBoard({ ...f.env, [key]: other.store })).rejects.toThrow();
  }
  for (const project of ["relative", `${f.project}/../${f.project.split("/").at(-1)}`]) {
    await expect(bindNodBoard({ ...f.env, JUANCODE_NOD_PROJECT: project })).rejects.toThrow();
  }
  await expect(bindNodBoard({ ...f.env, JUANCODE_NOD_STORE: other.store })).rejects.toThrow();
  await symlink(other.project, join(f.project, "escape"));
  await expect(
    bindNodBoard({ ...f.env, JUANCODE_NOD_STORE: join(f.project, "escape", ".beads") }),
  ).rejects.toThrow();
  const board = await bindNodBoard(f.env);
  await writeFile(join(f.store, "redirect"), other.store);
  expect(await board()).toMatchObject({ state: "unavailable" });
  await expect(bindNodBoard(f.env)).rejects.toThrow();
  await rm(join(f.store, "redirect"));
  for (const config of [
    "dolt.server-host: remote.example\n",
    "repos:\n  additional: [/other]\n",
    "database: /other\n",
    "no-db: true\n",
  ]) {
    await writeFile(join(f.store, "config.yaml"), config);
    await expect(bindNodBoard(f.env)).rejects.toThrow();
  }
  await writeFile(join(f.store, "config.yaml"), "# minimal synthetic fixture\n");
  const original = await readFile(join(f.store, "metadata.json"), "utf8");
  for (const replacement of [
    { dolt_mode: "server" },
    { dolt_mode: "proxied-server" },
    { dolt_data_dir: other.store },
    { backend: "http" },
  ]) {
    await writeFile(
      join(f.store, "metadata.json"),
      JSON.stringify({ ...JSON.parse(original), ...replacement }),
    );
    await expect(bindNodBoard(f.env)).rejects.toThrow();
  }
  await writeFile(join(f.store, "metadata.json"), original);
  await symlink(other.store, join(f.store, "embeddeddolt", "escape"));
  expect(await board()).toMatchObject({ state: "unavailable" });
  expect(await readFile(join(other.project, "calls.jsonl"), "utf8").catch(() => "")).toBe(before);
});

it("honors only a direct in-project redirect to the explicitly bound canonical store", async () => {
  const f = await fixture();
  const other = await fixture();
  const nested = join(f.project, "accepted");
  await mkdir(nested);
  const selected = join(nested, ".beads");
  await rename(f.store, selected);
  await mkdir(f.store);
  await writeFile(join(f.store, "redirect"), "../accepted/.beads\n");
  const board = await bindNodBoard({ ...f.env, JUANCODE_NOD_STORE: selected });
  expect(await board()).toMatchObject({ state: "available" });
  await writeFile(join(f.store, "redirect"), other.store);
  expect(await board()).toMatchObject({ state: "unavailable" });
  await expect(bindNodBoard({ ...f.env, JUANCODE_NOD_STORE: selected })).rejects.toThrow();
  expect(await readFile(join(other.project, "calls.jsonl"), "utf8").catch(() => "")).toBe("");
});

it("rejects store identity replacement and changed settings after startup", async () => {
  const f = await fixture();
  const board = await bindNodBoard(f.env);
  const metadata = JSON.parse(await readFile(join(f.store, "metadata.json"), "utf8"));
  await writeFile(
    join(f.store, "metadata.json"),
    JSON.stringify({ ...metadata, project_id: "fe9dc8c5-89dd-4db7-b075-9548dfe05e00" }),
  );
  expect(await board()).toMatchObject({ state: "unavailable" });
  await writeFile(join(f.store, "metadata.json"), JSON.stringify(metadata));
  await rm(join(f.store, "embeddeddolt"), { recursive: true });
  await mkdir(join(f.store, "embeddeddolt"));
  expect(await board()).toMatchObject({ state: "unavailable" });
});

it("refuses default/weak token, production/nonexplicit ports, and binds no socket on bad config", async () => {
  const f = await fixture();
  for (const name of [
    "NOD_AUTH_TOKEN",
    "ORACLE_MCP_TOKEN",
    "CLOUDFLARE_ACCESS_TOKEN",
    "OPENAI_API_KEY",
    "JUANCODE_PAIRING_TOKEN",
  ]) {
    await expect(createNodApp({ ...f.env, [name]: token })).rejects.toThrow();
  }
  for (const bad of ["", "default", "ab".repeat(31), "A3".repeat(32)]) {
    await expect(createNodApp({ ...f.env, JUANCODE_NOD_TOKEN: bad })).rejects.toThrow();
  }
  for (const bad of [
    "",
    "0",
    "80",
    "4280",
    "4281",
    "65536",
    "019499",
    "19499.0",
    "localhost:19499",
  ]) {
    await expect(createNodApp({ ...f.env, JUANCODE_NOD_PORT: bad })).rejects.toThrow();
  }
});

it("runs the standalone entrypoint and stops it without loading Oracle", async () => {
  const f = await fixture();
  const reservation = createServer();
  await new Promise<void>((resolve) => reservation.listen(0, "127.0.0.1", resolve));
  const port = (reservation.address() as { port: number }).port;
  await new Promise<void>((resolve) => reservation.close(() => resolve()));
  const child = spawn(process.execPath, ["--import", "tsx", "src/nod-main.ts"], {
    cwd: new URL("..", import.meta.url),
    env: { ...f.env, JUANCODE_NOD_PORT: String(port) },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const closed = new Promise<number | null>((resolve) => child.once("close", resolve));
  let output = "";
  child.stdout.on("data", (chunk) => {
    output += String(chunk);
  });
  child.stderr.on("data", (chunk) => {
    output += String(chunk);
  });
  try {
    await new Promise<void>((resolve, reject) => {
      const timeout = setTimeout(
        () => reject(new Error("Standalone pilot startup timed out")),
        10000,
      );
      child.stdout.on("data", () => {
        if (output.includes("nod-readonly listening")) {
          clearTimeout(timeout);
          resolve();
        }
      });
      child.once("error", (err) => {
        clearTimeout(timeout);
        reject(err);
      });
      child.once("exit", () => {
        clearTimeout(timeout);
        reject(new Error("Pilot exited before listening"));
      });
    });
    expect(output).toContain(`http://127.0.0.1:${port}/mcp`);
    expect(output).not.toContain(token);
    expect(output).not.toContain("oracle-mcp listening");
  } finally {
    child.kill("SIGTERM");
    await closed;
  }
  expect(child.exitCode).toBe(0);
}, 15000);

async function embeddedFixture() {
  const project = await realpath(await mkdtemp(join(tmpdir(), "nod-real-synthetic-")));
  cleanup.push(() => rm(project, { recursive: true, force: true }));
  const home = join(project, "home");
  await mkdir(home);
  const env = {
    PATH: process.env.PATH,
    HOME: home,
    TMPDIR: process.env.TMPDIR,
    BEADS_ACTOR: "Synthetic pilot test",
    DO_NOT_TRACK: "1",
    BEADS_NO_TELEMETRY: "1",
  };
  const exec = promisify(execFile);
  const bd = async (...args: string[]) =>
    JSON.parse(
      (await exec("bd", args, { cwd: project, env, timeout: 15000, maxBuffer: 1024 * 1024 }))
        .stdout,
    );
  await exec(
    "bd",
    ["init", "--prefix", "fixture", "--non-interactive", "--skip-hooks", "--skip-agents"],
    { cwd: project, env, timeout: 30000 },
  );
  // bd sql cannot inspect embedded stores; use the local Dolt CLI only in this fixture.
  async function sql(query: string): Promise<Record<string, unknown>[]> {
    const { stdout } = await exec("dolt", ["sql", "-r", "json", "-q", query], {
      cwd: join(project, ".beads", "embeddeddolt"),
      env,
      timeout: 15000,
      maxBuffer: 8 * 1024 * 1024,
    });
    const result = JSON.parse(stdout);
    return result.rows ?? [];
  }
  async function snapshot() {
    const tables = await sql("SHOW TABLES");
    const result: Record<string, unknown> = {};
    for (const table of tables.map((r) => String(Object.values(r)[0]))) {
      if (!/^[a-z_]+$/.test(table)) throw new Error("Unexpected fixture table");
      result[table] = (await sql(`SELECT * FROM \`${table}\``))
        .map((r) => JSON.stringify(r))
        .sort();
    }
    result.revisions = await sql("SELECT commit_hash FROM dolt_log");
    result.branches = await sql("SELECT * FROM dolt_branches");
    result.status = await sql("SELECT * FROM dolt_status");
    result.remotes = await sql("SELECT * FROM dolt_remotes");
    for (const name of ["config.yaml", "metadata.json"]) {
      result[name] = await readFile(join(project, ".beads", name), "utf8");
    }
    return result;
  }
  const readArgs = ["--readonly", "--sandbox", "--db", join(project, ".beads", "embeddeddolt")];
  const reader = await bindBeadsBrief(
    { project, store: join(project, ".beads") },
    { PATH: env.PATH, HOME: env.HOME, TMPDIR: env.TMPDIR },
  );
  return { project, env, bd, readArgs, reader, snapshot };
}

it("reads real embedded hierarchy and mixed edges without changing logical rows or revisions", async () => {
  const { project, env, bd, readArgs, snapshot } = await embeddedFixture();
  const a = await bd("create", "--title", "Synthetic ready", "--type", "task", "--json");
  const b = await bd("create", "--title", "Synthetic blocked", "--type", "task", "--json");
  const c = await bd("create", "--title", "Synthetic completed", "--type", "task", "--json");
  const child = await bd("create", "--title", "Synthetic child", "--type", "task", "--json");
  await bd("dep", "add", child.id, a.id, "--type", "parent-child", "--json");
  const conditional = await bd(
    "create",
    "--title",
    "Synthetic conditional target",
    "--type",
    "task",
    "--json",
  );
  const waits = await bd("create", "--title", "Synthetic wait target", "--type", "task", "--json");
  await bd("dep", "add", b.id, a.id, "--json");
  await bd("dep", "add", b.id, waits.id, "--type", "parent-child", "--json");
  await bd("dep", "add", b.id, child.id, "--type", "related", "--json");
  await bd("dep", "add", b.id, conditional.id, "--type", "conditional-blocks", "--json");
  await bd("dep", "add", b.id, c.id, "--type", "waits-for", "--json");
  await bd("close", c.id, "--json");
  const listed = await bd(...readArgs, "list", "--brief", "--all", "--limit", "1001", "--json");
  expect(listed.find((r: { id: string }) => r.id === child.id)).toMatchObject({
    dependency_count: 0,
  });
  expect(await bd(...readArgs, "dep", "list", child.id, a.id, "--json")).toEqual([
    expect.objectContaining({ issue_id: child.id, depends_on_id: a.id, type: "parent-child" }),
  ]);
  expect(listed.find((r: { id: string }) => r.id === b.id)).toMatchObject({ dependency_count: 1 });
  expect(await bd(...readArgs, "dep", "list", b.id, a.id, "--json")).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ issue_id: b.id, depends_on_id: a.id, type: "blocks" }),
      expect.objectContaining({ issue_id: b.id, depends_on_id: waits.id, type: "parent-child" }),
      expect.objectContaining({ issue_id: b.id, depends_on_id: child.id, type: "related" }),
      expect.objectContaining({
        issue_id: b.id,
        depends_on_id: conditional.id,
        type: "conditional-blocks",
      }),
      expect.objectContaining({ issue_id: b.id, depends_on_id: c.id, type: "waits-for" }),
    ]),
  );
  const before = await snapshot();
  const board = await bindNodBoard({
    PATH: env.PATH,
    HOME: env.HOME,
    TMPDIR: env.TMPDIR,
    JUANCODE_NOD_PROJECT: project,
    JUANCODE_NOD_STORE: join(project, ".beads"),
  });
  const reader = await bindBeadsBrief(
    { project, store: join(project, ".beads") },
    {
      PATH: env.PATH,
      HOME: env.HOME,
      TMPDIR: env.TMPDIR,
    },
  );
  for (let n = 0; n < 2; n++) {
    const hierarchyDetail = await reader.detail(child.id);
    const result = await board();
    expect(hierarchyDetail).toMatchObject({
      state: "available",
      ticket: { id: child.id, blocked: false, blockingEdges: [] },
    });
    expect(await reader.detail(a.id)).toMatchObject({ state: "available", ticket: { id: a.id } });
    expect(await reader.detail(b.id)).toMatchObject({
      state: "available",
      ticket: { id: b.id, blocked: true, blockingEdges: [{ id: a.id, status: "open" }] },
    });
    expect(result).toMatchObject({ state: "available" });
    expect("issues" in result && result.issues).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ id: a.id, ready: true, blocked: false }),
        expect.objectContaining({ id: b.id, ready: false, blocked: true }),
        expect.objectContaining({ id: child.id, blocked: false, blockingEdges: [] }),
      ]),
    );
    expect("recentCompleted" in result && result.recentCompleted).toEqual([
      expect.objectContaining({ id: c.id, status: "closed", closedAt: expect.any(String) }),
    ]);
  }
  expect(await snapshot()).toEqual(before);
}, 90000);

it("reads real embedded singleton and 101-issue final-batch boards and details without writes", async () => {
  const { bd, readArgs, reader, snapshot } = await embeddedFixture();
  const target = await bd(
    "create",
    "--id",
    "fixture-target",
    "--title",
    "Synthetic target",
    "--type",
    "task",
    "--priority",
    "0",
    "--json",
  );
  expect(await bd(...readArgs, "dep", "list", target.id, "--json")).toEqual([]);
  const singleBefore = await snapshot();
  expect(await reader.board()).toMatchObject({
    state: "available",
    issues: [{ id: target.id, ready: true, blocked: false, blockingEdges: [] }],
    coverage: { issues: "complete", ready: "complete" },
  });
  expect(await reader.detail(target.id)).toMatchObject({
    state: "available",
    ticket: { id: target.id, blocked: false },
  });
  expect(await reader.detail("fixture-missing")).toEqual({
    state: "not_found",
    id: "fixture-missing",
  });
  expect(await snapshot()).toEqual(singleBefore);
  for (let n = 0; n < 100; n++) {
    await bd(
      "create",
      "--id",
      `fixture-bulk-${n}`,
      "--title",
      `Controlled batch ${n}`,
      "--type",
      "task",
      "--priority",
      "4",
      "--deps",
      target.id,
      "--json",
    );
  }
  const listed = await bd(...readArgs, "list", "--brief", "--all", "--limit", "1001", "--json");
  expect(listed).toHaveLength(101);
  const last = listed.at(-1);
  expect(last).toMatchObject({ dependency_count: 1 });
  expect(await bd(...readArgs, "dep", "list", last.id, "--json")).toEqual([
    expect.objectContaining({ id: target.id, dependency_type: "blocks" }),
  ]);
  const before = await snapshot();
  const board = await reader.board();
  expect(board).toMatchObject({
    state: "available",
    coverage: { issues: "complete", ready: "complete" },
  });
  expect(board.state !== "unavailable" && board.issues).toHaveLength(101);
  expect(board.state !== "unavailable" && board.issues.find((r) => r.id === last.id)).toMatchObject(
    {
      ready: false,
      blocked: true,
      blockingEdges: [{ id: target.id, status: "open" }],
    },
  );
  expect(await reader.detail(last.id)).toMatchObject({
    state: "available",
    ticket: {
      id: last.id,
      ready: false,
      blocked: true,
      blockingEdges: [{ id: target.id, status: "open" }],
    },
  });
  expect(await reader.detail(target.id)).toMatchObject({
    state: "available",
    ticket: { id: target.id, ready: true, blocked: false, blockingEdges: [] },
  });
  expect(await reader.detail("fixture-missing")).toEqual({
    state: "not_found",
    id: "fixture-missing",
  });
  expect(await snapshot()).toEqual(before);
}, 180000);

it("fails closed on missing singleton evidence and keeps uncovered targets unknown", async () => {
  const f = await fixture();
  const source = issue("fixture-only", { dependency_count: 1 });
  const data = {
    all: [source],
    ready: [],
    closed: [],
    edges: [{ issue_id: source.id, depends_on_id: "fixture-uncovered", type: "blocks" }],
  };
  await f.setData(data);
  const reader = await bindBeadsBrief({ project: f.project, store: f.store }, f.env);
  expect(await reader.board()).toMatchObject({
    state: "available",
    issues: [
      {
        id: source.id,
        ready: false,
        blocked: null,
        blockingEdges: [{ id: "fixture-uncovered", status: "unknown" }],
      },
    ],
  });
  expect(await reader.detail(source.id)).toMatchObject({
    state: "available",
    ticket: { id: source.id, blocked: null },
  });
  expect(await reader.detail("fixture-uncovered")).toEqual({
    state: "not_found",
    id: "fixture-uncovered",
  });
  expect(await readFile(join(f.project, "calls.jsonl"), "utf8")).not.toContain(
    '"show","fixture-uncovered"',
  );
  for (const singleton of [
    null,
    [],
    [{}],
    [{ id: "fixture-uncovered" }],
    [{ dependency_type: "blocks" }],
    [{ id: "../unsafe", dependency_type: "blocks" }],
    [{ id: "fixture-uncovered", dependency_type: "" }],
    [{ id: "fixture-uncovered", dependency_type: "related" }],
    Array(2).fill({ id: "fixture-uncovered", dependency_type: "blocks" }),
    Array(10001).fill({ id: "fixture-uncovered", dependency_type: "blocks" }),
  ]) {
    await f.setData({ ...data, singleton });
    expect(await reader.board()).toMatchObject({ state: "unavailable" });
    expect(await reader.detail(source.id)).toMatchObject({ state: "unavailable" });
  }
});
