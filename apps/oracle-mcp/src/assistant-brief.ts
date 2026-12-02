// Read-only project evidence; mounted only behind the Assistant owner-local guard.
import { randomUUID } from "node:crypto";
import { isAbsolute, join, normalize } from "node:path";
import type { Router } from "express";
import { z } from "zod";
import {
  bindBeadsBrief,
  type BeadsBinding,
  type BeadsBriefResult,
  type BeadsDetailResult,
} from "./beads-brief.ts";
import { listProjects, type OracleProject } from "./oracle.ts";

export interface AssistantBriefDependencies {
  projects: typeof listProjects;
  bind: typeof bindBeadsBrief;
}
const defaults: AssistantBriefDependencies = { projects: listProjects, bind: bindBeadsBrief };
const projectPath = z
  .string()
  .min(1)
  .max(4096)
  .refine(
    (path) =>
      isAbsolute(path) &&
      normalize(path) === path &&
      [...path].every((c) => c.charCodeAt(0) >= 32 && c.charCodeAt(0) !== 127),
  );
const selection = z.object({ project: projectPath }).strict();
const detailSelection = selection.extend({
  id: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$/),
});

export interface AssistantBriefResponse {
  version: 1;
  requestId: string;
  requestedAt: string;
  fetchedAt: string;
  project: OracleProject;
  binding: BeadsBinding | null;
  ticketId: string | null;
  result: BeadsBriefResult | BeadsDetailResult;
}

export function registerAssistantBriefRoutes(router: Router, deps = defaults) {
  router.get("/projects", async (req, res) => {
    if (Object.keys(req.query).length) {
      res.status(400).json({ error: "invalid_selection" });
      return;
    }
    try {
      // Discovery reads only session paths, .git pointers and .beads directory metadata.
      res.json({ version: 1, projects: await deps.projects() });
    } catch {
      res.status(503).json({ error: "projects_unavailable" });
    }
  });
  for (const route of ["brief", "ticket"] as const) {
    router.get(`/${route}`, async (req, res) => {
      const parsed = (route === "ticket" ? detailSelection : selection).safeParse(req.query);
      if (!parsed.success) {
        res.status(400).json({ error: "invalid_selection" });
        return;
      }
      const ticketId =
        "id" in parsed.data && typeof parsed.data.id === "string" ? parsed.data.id : null;
      const requestId = randomUUID();
      const requestedAt = new Date().toISOString();
      let project: OracleProject | undefined;
      try {
        project = (await deps.projects()).find((p) => p.path === parsed.data.project);
      } catch {
        res.status(503).json({ error: "projects_unavailable" });
        return;
      }
      if (!project) {
        res.status(404).json({ error: "unknown_project" });
        return;
      }
      let binding: BeadsBinding | null = null;
      let result: BeadsBriefResult | BeadsDetailResult;
      try {
        const reader = await deps.bind(
          { project: project.path, store: join(project.path, ".beads") },
          process.env,
        );
        binding = reader.binding;
        result = ticketId !== null ? await reader.detail(ticketId) : await reader.board();
      } catch {
        result = { state: "unavailable", reason: "Bound Beads store or read evidence unavailable" };
      }
      const response: AssistantBriefResponse = {
        version: 1,
        ticketId,
        requestId,
        requestedAt,
        fetchedAt: new Date().toISOString(),
        project,
        binding,
        result,
      };
      res.json(response);
    });
  }
}
