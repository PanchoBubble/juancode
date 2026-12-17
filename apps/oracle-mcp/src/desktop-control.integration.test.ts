import { afterEach, expect, it } from "vitest";
import type { Readable, Writable } from "node:stream";
import { join } from "node:path";
import { readFile } from "node:fs/promises";
import { validateDesktopSocket } from "./desktop-control-client.ts";

const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const close of cleanup.splice(0).reverse()) await close();
});

async function fixture() {
  const { spawn } = await import("node:child_process");
  const { createInterface } = await import("node:readline");
  const { Client } = await import("@modelcontextprotocol/sdk/client/index.js");
  const { StdioClientTransport } = await import("@modelcontextprotocol/sdk/client/stdio.js");
  const { createRequire } = await import("node:module");
  const { fileURLToPath } = await import("node:url");
  const { access } = await import("node:fs/promises");
  const harness = spawn(
    "/usr/bin/xcrun",
    [
      "xctest",
      "-XCTest",
      "JuancodeDesktopTests.DesktopControlHarness/testPipeHarness",
      process.env.JUANCODE_DESKTOP_HARNESS!,
    ],
    {
      env: { ...process.env, JUANCODE_TEST_CONTROL_FD: "3", JUANCODE_TEST_RESULT_FD: "4" },
      stdio: ["ignore", "ignore", "pipe", "pipe", "pipe"],
    },
  );
  const exited = new Promise<number | null>((resolve, reject) => {
    harness.once("exit", resolve);
    harness.once("error", reject);
  });
  const control = harness.stdio[3]! as Writable;
  const lines = createInterface({ input: harness.stdio[4]! as Readable });
  const results = lines[Symbol.asyncIterator]();
  const reply = async () => {
    const line = await results.next();
    if (line.done) throw new Error("Harness ended before reply");
    return JSON.parse(line.value);
  };
  const command = async (text: string) => {
    control.write(text + "\n");
    return reply();
  };
  const client = new Client({ name: "native-integration", version: "1" });
  const path = (await reply()).socket as string;
  cleanup.push(async () => {
    await client.close();
    control.end();
    expect(await exited).toBe(0);
    lines.close();
    await expect(access(join(path, "../../.."))).rejects.toBeDefined();
  });
  await validateDesktopSocket(path);
  const connect = async (peer: InstanceType<typeof Client>) =>
    peer.connect(
      new StdioClientTransport({
        command: process.execPath,
        args: [
          createRequire(import.meta.url).resolve("tsx/cli"),
          fileURLToPath(new URL("./desktop-control-main.ts", import.meta.url)),
          "--socket",
          path,
        ],
        env: Object.fromEntries(
          Object.entries(process.env).filter(
            (entry): entry is [string, string] => entry[1] !== undefined,
          ),
        ),
        stderr: "pipe",
      }),
    );
  await connect(client);
  expect((await client.listTools()).tools.map((tool) => tool.name)).toEqual([
    "desktop_observe",
    "desktop_press",
  ]);
  const observe = (includeScreenshot = false, signal?: AbortSignal) =>
    client.callTool({ name: "desktop_observe", arguments: { includeScreenshot } }, undefined, {
      signal,
    });
  const press = (target: string) =>
    client.callTool({ name: "desktop_press", arguments: { target } });
  const target = async () => {
    const response = await observe();
    expect(response.isError).not.toBe(true);
    return (response.structuredContent as { observation: { targets: { target: string }[] } })
      .observation.targets[0]!.target;
  };
  const approve = async () => {
    expect(await observe()).toMatchObject({
      isError: true,
      structuredContent: { error: { code: "ungranted" } },
    });
    expect(await command("approve")).toMatchObject({ count: 0 });
  };
  const otherSession = async () => {
    const other = new Client({ name: "other-session", version: "1" });
    cleanup.push(() => other.close());
    await connect(other);
    expect((await other.listTools()).tools).toHaveLength(2);
    return other.callTool({ name: "desktop_observe", arguments: {} });
  };
  return { client, command, observe, press, target, approve, otherSession };
}

const integration = it.skipIf(!process.env.JUANCODE_DESKTOP_HARNESS);
const rejected = (response: unknown, code?: string) =>
  expect(response).toMatchObject({
    isError: true,
    structuredContent: { error: { code: code ?? expect.any(String) } },
  });

integration(
  "native observation replacement, PNG, one press and replay",
  async () => {
    const f = await fixture();
    await f.approve();
    const old = await f.target();
    const image = await f.observe(true);
    expect(image.isError).not.toBe(true);
    expect(image.content).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          type: "image",
          mimeType: "image/png",
          data: expect.stringMatching(/^iVBOR/),
        }),
      ]),
    );
    rejected(await f.press(old), "stale_target");
    expect(await f.command("count")).toMatchObject({ count: 0, captures: 1 });
    const target = await f.target();
    expect(await f.press(target)).toMatchObject({ structuredContent: { pressed: true } });
    rejected(await f.press(target), "stale_target");
    expect(await f.command("count")).toMatchObject({ count: 1 });
  },
  15000,
);

integration.each([
  "revoke",
  "permission-loss",
  "window-exit",
  "pid-reuse",
  "focus-loss",
  "session-exit",
  "app-exit",
  "service-exit",
  "window-replacement",
  "lifetime-unknown",
])(
  "native %s rejects retained press with zero inputs",
  async (command) => {
    const f = await fixture();
    await f.approve();
    const target = await f.target();
    await f.command(command);
    rejected(await f.press(target));
    expect(await f.command("count")).toMatchObject({ count: 0 });
  },
  15000,
);

integration.each(["capture-permission-loss", "window-replacement"])(
  "native %s rejects screenshot with zero inputs",
  async (command) => {
    const f = await fixture();
    await f.approve();
    await f.command(command);
    rejected(await f.observe(true), command === "capture-permission-loss" ? "denied" : "revoked");
    expect(await f.command("count")).toMatchObject({ count: 0, captures: 0 });
  },
  15000,
);

integration.each([
  "revoke",
  "permission-loss",
  "focus-loss",
  "window-exit",
  "window-replacement",
  "pid-reuse",
  "lifetime-unknown",
  "capture-permission-loss",
  "session-exit",
  "service-exit",
  "app-exit",
  "cancel",
])(
  "native %s while capture awaits cannot publish or press",
  async (command) => {
    const f = await fixture();
    await f.approve();
    const target = await f.target();
    await f.command("capture-hold");
    const controller = new AbortController();
    const pending = f.observe(true, controller.signal);
    // Attach immediately: MCP abort rejects the client promise rather than returning tool content.
    const outcome = pending.then(
      (value) => ({ value }),
      (error) => ({ error }),
    );
    await expect.poll(async () => (await f.command("count")).captures).toBe(1);
    if (command === "cancel") controller.abort();
    else {
      await f.command(command);
      // Window/capture facts are checked at commit, without eager grant revocation.
      if (
        [
          "focus-loss",
          "window-exit",
          "window-replacement",
          "capture-permission-loss",
          "permission-loss",
        ].includes(command)
      )
        await f.command("capture-release");
    }
    const result = await outcome;
    if ("value" in result) {
      rejected(result.value);
      expect(result.value.content).not.toEqual(
        expect.arrayContaining([expect.objectContaining({ type: "image" })]),
      );
    } else expect(command).toBe("cancel");
    await f.command("capture-release");
    rejected(await f.press(target));
    expect(await f.command("count")).toMatchObject({ count: 0, captures: 1 });
  },
  15000,
);

integration(
  "native target expires when the injected clock advances thirty seconds",
  async () => {
    const f = await fixture();
    await f.approve();
    const target = await f.target();
    await f.command("expire-targets");
    rejected(await f.press(target), "stale_target");
    expect(await f.command("count")).toMatchObject({ count: 0 });
  },
  45000,
);

it("HTTP MCP entrypoint does not import or register desktop tools", async () => {
  const source = await readFile(new URL("./index.ts", import.meta.url), "utf8");
  expect(source).not.toMatch(/desktop-control|desktop_observe|desktop_press/);
});

integration(
  "authenticated second session cannot use the granted socket",
  async () => {
    const f = await fixture();
    await f.approve();
    rejected(await f.otherSession(), "wrong_session");
    expect(await f.command("count")).toMatchObject({ count: 0 });
  },
  15000,
);
