import { randomUUID } from "node:crypto";
import { lstat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, parse } from "node:path";
import { connect } from "node:net";
import type { Socket } from "node:net";
import {
  DesktopError,
  REQUEST_LIMIT,
  RESPONSE_LIMIT,
  requestSchema,
  responseSchema,
} from "./desktop-control-protocol.ts";
import type { DesktopInput, DesktopResponse } from "./desktop-control-protocol.ts";

export const desktopSocketPath = () => join(homedir(), ".juancode/desktop-control/native.sock");

export async function validateDesktopSocket(path: string): Promise<void> {
  if (!path.startsWith("/") || Buffer.byteLength(path) > 103) throw new DesktopError("unavailable");
  const uid = process.getuid?.();
  if (uid === undefined) throw new DesktopError("unavailable");
  const socket = await lstat(path);
  const directory = await lstat(dirname(path));
  if (
    !socket.isSocket() ||
    socket.uid !== uid ||
    (socket.mode & 0o777) !== 0o600 ||
    !directory.isDirectory() ||
    directory.uid !== uid ||
    (directory.mode & 0o777) !== 0o700
  ) {
    throw new DesktopError("unavailable");
  }
  for (let parent = dirname(path); ; parent = dirname(parent)) {
    const stat = await lstat(parent);
    if (!stat.isDirectory() || (stat.uid !== uid && stat.uid !== 0) || (stat.mode & 0o022) !== 0) {
      throw new DesktopError("unavailable");
    }
    if (parent === parse(parent).root) break;
  }
}

// A failed/cancelled connection is terminal: reconnect would silently lose native handles.
export class DesktopClient {
  private socket?: Socket;
  private closed = false;
  private busy = false;
  private buffered = Buffer.alloc(0);
  private pending?: {
    id: string;
    op: DesktopInput["op"];
    screenshot: boolean;
    resolve: (response: DesktopResponse) => void;
    reject: (error: DesktopError) => void;
  };

  constructor(
    private readonly path = desktopSocketPath(),
    private readonly timeoutMs = 25_000,
  ) {}

  close(): void {
    this.closed = true;
    this.socket?.destroy();
    this.pending?.reject(new DesktopError("unavailable"));
    this.pending = undefined;
    this.buffered = Buffer.alloc(0);
  }

  private receive(chunk: Buffer): void {
    const newline = chunk.indexOf(10);
    if (
      this.buffered.length + (newline < 0 ? chunk.length : newline) > RESPONSE_LIMIT ||
      (newline >= 0 && newline !== chunk.length - 1)
    ) {
      this.close();
      return;
    }
    this.buffered = Buffer.concat([this.buffered, chunk]);
    if (newline < 0) return;
    try {
      const json = new TextDecoder("utf-8", { fatal: true }).decode(this.buffered.subarray(0, -1));
      const response = responseSchema.parse(JSON.parse(json));
      const pending = this.pending;
      if (
        !pending ||
        response.id !== pending.id ||
        (response.ok &&
          ((pending.op === "observe" && !response.observation) ||
            (pending.op === "press" && (response.observation || response.image)) ||
            (response.image && !pending.screenshot)))
      )
        throw new DesktopError("unavailable");
      this.buffered = Buffer.alloc(0);
      this.pending = undefined;
      pending.resolve(response);
    } catch {
      this.close();
    }
  }

  async call(input: DesktopInput, signal?: AbortSignal): Promise<DesktopResponse> {
    if (this.closed) throw new DesktopError("unavailable");
    if (this.busy) throw new DesktopError("invalid_request");
    this.busy = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let abort: (() => void) | undefined;
    try {
      const request = requestSchema.parse({ v: 1, id: randomUUID(), ...input });
      const frame = JSON.stringify(request) + "\n";
      if (Buffer.byteLength(frame) - 1 > REQUEST_LIMIT) throw new DesktopError("invalid_request");
      if (!this.socket) {
        await validateDesktopSocket(this.path);
        if (this.closed) throw new DesktopError("unavailable");
        if (signal?.aborted) throw new DesktopError("cancelled");
        this.socket = connect(this.path);
        this.socket.on("data", (chunk: Buffer) => this.receive(chunk));
        this.socket.on("error", () => this.close());
        this.socket.on("close", () => this.close());
        this.socket.on("end", () => this.close());
      }
      return await new Promise<DesktopResponse>((resolve, reject) => {
        this.pending = {
          id: request.id,
          op: input.op,
          screenshot: input.op === "observe" && input.includeScreenshot === true,
          resolve,
          reject,
        };
        const cancel = (code: "cancelled" | "unavailable") => {
          this.pending?.reject(new DesktopError(code));
          this.pending = undefined;
          this.closed = true;
          // End with the transport-only cancel; bound draining even if the peer stops reading.
          const socket = this.socket!;
          socket.end(
            JSON.stringify({ v: 1, id: randomUUID(), op: "cancel", cancelId: request.id }) + "\n",
            () => socket.destroy(),
          );
          socket.setTimeout(100, () => socket.destroy());
          this.buffered = Buffer.alloc(0);
        };
        abort = () => cancel("cancelled");
        timer = setTimeout(() => cancel("unavailable"), this.timeoutMs);
        signal?.addEventListener("abort", abort, { once: true });
        if (signal?.aborted) {
          abort();
          return;
        }
        this.socket!.write(frame);
      });
    } catch (error) {
      if (error instanceof DesktopError) throw error;
      throw new DesktopError("unavailable");
    } finally {
      if (timer) clearTimeout(timer);
      if (abort) signal?.removeEventListener("abort", abort);
      this.busy = false;
    }
  }
}
