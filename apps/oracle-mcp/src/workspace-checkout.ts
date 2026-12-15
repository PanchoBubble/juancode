import { execFile } from "node:child_process";
import { realpath } from "node:fs/promises";
import { isAbsolute, resolve } from "node:path";
import { promisify } from "node:util";
import { z } from "zod";

export const workspaceCheckoutSchema = z.discriminatedUnion("mode", [
  z.object({ mode: z.literal("current"), branch: z.string().min(1).optional() }).strict(),
  z
    .object({
      mode: z.literal("existing"),
      path: z.string().refine(isAbsolute),
      branch: z.string().min(1).optional(),
    })
    .strict(),
  z
    .object({
      mode: z.literal("new"),
      branch: z.string().min(1).optional(),
      base: z.string().min(1).optional(),
    })
    .strict(),
]);
export type WorkspaceCheckout = z.infer<typeof workspaceCheckoutSchema>;
const exec = promisify(execFile);
async function git(cwd: string, ...args: string[]): Promise<string> {
  const { stdout } = await exec("git", args, { cwd, timeout: 10_000, maxBuffer: 1024 * 1024 });
  return stdout.trim();
}
async function common(cwd: string): Promise<string> {
  return realpath(resolve(cwd, await git(cwd, "rev-parse", "--git-common-dir")));
}

/** Read-only preflight, frozen in the routing plan. Resolve base to a commit so
 * a retry cannot silently move it. No fetch, switch or worktree creation here. */
export async function inspectCheckout(
  project: string,
  raw: WorkspaceCheckout,
): Promise<WorkspaceCheckout> {
  const checkout = workspaceCheckoutSchema.parse(raw);
  if (checkout.mode === "new") {
    await common(project);
    if (checkout.branch) {
      if (checkout.branch.startsWith("-")) throw new Error("Invalid new branch");
      if ((await git(project, "check-ref-format", "--branch", checkout.branch)) !== checkout.branch)
        throw new Error("New branch must be an exact name");
      const branches = await git(
        project,
        "for-each-ref",
        "--format=%(refname)",
        `refs/heads/${checkout.branch}`,
      );
      if (branches.split("\n").includes(`refs/heads/${checkout.branch}`))
        throw new Error("Requested new branch already exists");
    }
    return {
      ...checkout,
      ...(checkout.base
        ? {
            base: await git(
              project,
              "rev-parse",
              "--verify",
              "--end-of-options",
              `${checkout.base}^{commit}`,
            ),
          }
        : {}),
    };
  }
  const path = checkout.mode === "existing" ? await realpath(checkout.path) : project;
  if ((await common(project)) !== (await common(path)))
    throw new Error("Checkout does not belong to the selected project");
  const branch = await git(path, "symbolic-ref", "--short", "HEAD").catch(() => undefined);
  if (checkout.branch && checkout.branch !== branch) throw new Error("Checkout branch changed");
  return {
    ...checkout,
    ...(checkout.mode === "existing" ? { path } : {}),
    ...(branch ? { branch } : {}),
  };
}

export async function checkoutMatches(
  project: string,
  cwd: string,
  selection: WorkspaceCheckout,
): Promise<boolean> {
  if (selection.mode === "new") return false;
  const expected = selection.mode === "existing" ? selection.path : project;
  if ((await common(project)) !== (await common(cwd))) return false;
  if ((await realpath(cwd)) !== (await realpath(expected))) return false;
  return (
    !selection.branch || (await git(cwd, "symbolic-ref", "--short", "HEAD")) === selection.branch
  );
}
