import express from "express";
import { chmod, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Server } from "node:http";
import { afterEach, expect, it, vi } from "vitest";
import { registerAssistantRoutes } from "./assistant-routes.ts";
import { bindBeadsBrief } from "./beads-brief.ts";
import { listProjects } from "./oracle.ts";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantService } from "./assistant-service.ts";
import { mobileAssistantCredentialBoundary } from "./assistant-mobile.ts";
import type { AssistantBriefDependencies, AssistantBriefResponse } from "./assistant-brief.ts";

const cleanup: (() => Promise<unknown>)[] = [];
afterEach(async () => {
  vi.unstubAllEnvs();
  for (const close of cleanup.splice(0).reverse()) await close();
});
const headers = { Authorization: "Bearer synthetic-owner", "X-Juancode-Assistant": "1" };
const projects = ["/synthetic/A", "/synthetic/B"].map((path) => ({
  path,
  name: path.at(-1)!,
  sessions: 1,
}));
async function listen(app: express.Express) {
  const server: Server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));
  cleanup.push(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });
  return `http://127.0.0.1:${(server.address() as { port: number }).port}`;
}
async function host(deps: AssistantBriefDependencies) {
  const store = new AssistantStore(":memory:");
  const generate = vi.fn(async () => {
    throw new Error("No models");
  });
  const service = new AssistantService(store, { generate });
  const before = service.snapshot();
  cleanup.push(async () => {
    expect(service.snapshot()).toEqual(before);
    expect(store.actions("owner")).toEqual([]);
    expect(generate).not.toHaveBeenCalled();
    await service.stop();
    store.close();
  });
  const app = express();
  app.use(mobileAssistantCredentialBoundary);
  registerAssistantRoutes(app, service, "synthetic-owner", deps);
  return `${await listen(app)}/api/assistant`;
}

it("denies owner-boundary violations before discovery or binding on every read route", async () => {
  const discover = vi.fn(async () => projects);
  const bind = vi.fn(bindBeadsBrief);
  const url = await host({ projects: discover, bind });
  for (const route of [
    "projects",
    "brief?project=/synthetic/A",
    "ticket?project=/synthetic/A&id=a",
  ]) {
    for (const bad of [
      {},
      { ...headers, Authorization: "Bearer wrong" },
      { ...headers, Authorization: `Bearer jca1.device.${"a".repeat(64)}` },
      { ...headers, Origin: "http://localhost" },
      { ...headers, Forwarded: "for=127.0.0.1" },
      { ...headers, "X-Forwarded-Host": "local" },
      { ...headers, "Tailscale-User-Login": "owner" },
      { ...headers, "CF-Access-Jwt-Assertion": "owner" },
    ])
      expect((await fetch(`${url}/${route}`, { headers: bad })).status).toBe(403);
  }
  expect(discover).not.toHaveBeenCalled();
  expect(bind).not.toHaveBeenCalled();
});

it("requires exact explicit selections and valid detail IDs, with no implicit store reads", async () => {
  const discover = vi.fn(async () => projects);
  const bind = vi.fn(bindBeadsBrief);
  const url = await host({ projects: discover, bind });
  for (const path of [
    "brief",
    "brief?project=",
    "brief?project=relative",
    "brief?project=/synthetic/A/../B",
    "brief?project=/synthetic/A&project=/synthetic/B",
    "brief?project=/synthetic/A&store=/elsewhere",
    "ticket?project=/synthetic/A",
    "ticket?project=/synthetic/A&id=--all",
    "ticket?project=/synthetic/A&id=a&id=b",
  ]) {
    expect((await fetch(`${url}/${path}`, { headers })).status).toBe(400);
  }
  expect(discover).not.toHaveBeenCalled();
  expect((await fetch(`${url}/brief?project=/synthetic/unknown`, { headers })).status).toBe(404);
  expect(bind).not.toHaveBeenCalled();
});

it("keeps concurrent A/B bindings, timing, caps and detail results intact", async () => {
  const result = {
    state: "empty" as const,
    issues: [],
    recentCompleted: [],
    coverage: {
      issues: "partial" as const,
      ready: "complete" as const,
      recentCompleted: "complete" as const,
      limits: { issues: 1000 as const, ready: 1000 as const, recentCompleted: 20 as const },
      scope: "Sequential synthetic evidence",
    },
  };
  const calls: string[] = [];
  const bind: AssistantBriefDependencies["bind"] = async (binding, env) => {
    expect(env).toBe(process.env);
    expect(binding.store).toBe(join(binding.project, ".beads"));
    return {
      binding,
      board: async () => {
        await new Promise((resolve) => setTimeout(resolve, binding.project.endsWith("A") ? 20 : 1));
        calls.push(binding.project);
        return result;
      },
      detail: async (id) => {
        calls.push(`${binding.project}:${id}`);
        return { state: "not_found", id };
      },
    };
  };
  const url = await host({ projects: async () => projects, bind });
  const responses = await Promise.all(
    [
      "brief?project=/synthetic/A",
      "brief?project=/synthetic/B",
      "ticket?project=/synthetic/A&id=a",
    ].map(async (path) => {
      const response = await fetch(`${url}/${path}`, { headers });
      expect(response.headers.get("cache-control")).toBe("no-store");
      return (await response.json()) as AssistantBriefResponse;
    }),
  );
  expect(new Set(responses.map((r) => r.requestId)).size).toBe(3);
  expect(responses.map((r) => r.project.path)).toEqual([
    projects[0]!.path,
    projects[1]!.path,
    projects[0]!.path,
  ]);
  for (const response of responses) {
    expect(response.binding?.project).toBe(response.project.path);
    expect(Date.parse(response.fetchedAt)).toBeGreaterThanOrEqual(Date.parse(response.requestedAt));
  }
  expect(responses[0]!.result).toEqual(result);
  expect(responses[2]!.result).toEqual({ state: "not_found", id: "a" });
  expect(calls).toHaveLength(3);
});

it("sanitizes discovery, binding and read exceptions without fabricating empty evidence", async () => {
  const discover = vi.fn(async () => projects);
  const bind = vi
    .fn<AssistantBriefDependencies["bind"]>()
    .mockRejectedValue(new Error("SECRET path /private/db"));
  const url = await host({ projects: discover, bind });
  for (const route of ["brief?project=/synthetic/A", "ticket?project=/synthetic/A&id=a"]) {
    const response = await fetch(`${url}/${route}`, { headers });
    const body = (await response.json()) as AssistantBriefResponse;
    expect(body.binding).toBeNull();
    expect(body.result).toEqual({
      state: "unavailable",
      reason: "Bound Beads store or read evidence unavailable",
    });
    expect(JSON.stringify(body)).not.toContain("SECRET");
  }
  bind.mockImplementation(async (binding) => ({
    binding,
    board: async () => {
      throw new Error("SECRET");
    },
    detail: async () => {
      throw new Error("SECRET");
    },
  }));
  expect(
    (
      (await (
        await fetch(`${url}/brief?project=/synthetic/A`, { headers })
      ).json()) as AssistantBriefResponse
    ).result.state,
  ).toBe("unavailable");
  discover.mockRejectedValue(new Error("SECRET"));
  for (const route of ["projects", "brief?project=/synthetic/A"]) {
    const response = await fetch(`${url}/${route}`, { headers });
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "projects_unavailable" });
  }
});

it("discovers only synthetic session/path metadata and uses the actual bound reader for board/detail", async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), "assistant-brief-")));
  cleanup.push(() => rm(root, { recursive: true, force: true }));
  const project = join(root, "project");
  const home = join(root, "home");
  const bin = join(root, "bin");
  await Promise.all([
    mkdir(join(project, ".beads", "embeddeddolt"), { recursive: true }),
    mkdir(home),
    mkdir(bin),
  ]);
  await writeFile(join(project, ".beads", "config.yaml"), "# synthetic\n");
  await writeFile(
    join(project, ".beads", "metadata.json"),
    JSON.stringify({
      database: "dolt",
      backend: "dolt",
      dolt_mode: "embedded",
      dolt_database: "fixture",
      project_id: "678c8cb0-a46c-4e1d-b581-a86d8da72466",
    }),
  );
  const calls = join(root, "calls");
  const rowsPath = join(root, "rows.json");
  const row = {
    id: "fixture-ready",
    title: "Synthetic ticket",
    status: "open",
    priority: 2,
    dependency_count: 0,
    updated_at: "2026-12-01T12:00:00Z",
    description: "Untrusted synthetic description",
  };
  await writeFile(rowsPath, JSON.stringify([row]));
  await writeFile(
    join(bin, "bd"),
    `#!${process.execPath}
const fs = require('node:fs');
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(calls)}, JSON.stringify({args, cwd: process.cwd()})+'\\n');
const rows = JSON.parse(fs.readFileSync(${JSON.stringify(rowsPath)}, 'utf8'));
let result = [];
if (args[4] === 'where') result = {path: process.env.BEADS_DIR, database_path: process.env.BEADS_DB};
else if (args[4] === 'list' && !args.includes('--status') || args[4] === 'ready') result = rows;
else if (args[4] === 'show') result = rows.filter(row => row.id === args[5]);
console.log(JSON.stringify(result));
`,
  );
  await chmod(join(bin, "bd"), 0o700);
  const native = express();
  native.get("/api/sessions", (_req, res) => res.json([{ cwd: project }]));
  vi.stubEnv("JUANCODE_API", await listen(native));
  const bind = vi.fn<AssistantBriefDependencies["bind"]>((binding) =>
    bindBeadsBrief(binding, { PATH: bin, HOME: home, TMPDIR: process.env.TMPDIR }),
  );
  const url = await host({ projects: listProjects, bind });
  const discovery = await fetch(`${url}/projects`, { headers });
  expect(await discovery.json()).toEqual({
    version: 1,
    projects: [{ path: project, name: "project", sessions: 1 }],
  });
  expect(bind).not.toHaveBeenCalled();
  await expect(readFile(calls)).rejects.toThrow();
  for (const route of [
    `brief?project=${encodeURIComponent(project)}`,
    `ticket?project=${encodeURIComponent(project)}&id=fixture-ready`,
  ]) {
    const response = await fetch(`${url}/${route}`, { headers });
    const body = (await response.json()) as AssistantBriefResponse;
    expect(body.binding).toEqual({ project, store: join(project, ".beads") });
    expect(body.result.state).toBe("available");
    expect(body.ticketId).toBe(route.startsWith("brief") ? null : "fixture-ready");
    if (body.result.state === "available" && "ticket" in body.result) {
      expect(body.result.ticket.description).toBe(row.description);
      expect(body.result.ticket.id).toBe(row.id);
    }
  }
  const showsBefore = (await readFile(calls, "utf8"))
    .split("\n")
    .filter((line) => line.includes('"show"')).length;
  const missing = (await (
    await fetch(`${url}/ticket?project=${encodeURIComponent(project)}&id=missing`, { headers })
  ).json()) as AssistantBriefResponse;
  expect(missing.result).toEqual({ state: "not_found", id: "missing" });
  expect(
    (await readFile(calls, "utf8")).split("\n").filter((line) => line.includes('"show"')),
  ).toHaveLength(showsBefore);
  await writeFile(rowsPath, "[]");
  const refreshed = (await (
    await fetch(`${url}/brief?project=${encodeURIComponent(project)}`, { headers })
  ).json()) as AssistantBriefResponse;
  expect(refreshed.result.state).toBe("empty");
  const reads = (await readFile(calls, "utf8"))
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line));
  expect(reads.length).toBeGreaterThan(0);
  for (const read of reads) {
    expect(read.cwd).toBe(project);
    expect(read.args.slice(0, 4)).toEqual([
      "--readonly",
      "--sandbox",
      "--db",
      join(project, ".beads", "embeddeddolt"),
    ]);
    expect(read.args.at(-1)).toBe("--json");
    expect(["where", "list", "ready", "dep", "show"]).toContain(read.args[4]);
  }
}, 30_000); // starts over a dozen real bd stubs
