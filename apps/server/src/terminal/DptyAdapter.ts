// @effect-diagnostics nodeBuiltinImport:off
// @effect-diagnostics globalTimers:off
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeNet from "node:net";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as PtyAdapter from "@t3tools/shared/PtyAdapter";

const S_DATA = 0;
const S_EXIT = 1;
const C_INPUT = 0;
const C_RESIZE = 1;
const C_DETACH = 2;

interface DptySessionRecord {
  readonly id: string;
  readonly pid?: number | null;
  readonly shim_pid?: number | null;
  readonly cols: number;
  readonly rows: number;
  readonly running: boolean;
  readonly exit_code: number | null;
}

function clampInt(value: number, min: number, max: number, fallback: number): number {
  if (!Number.isFinite(value)) return fallback;
  const rounded = Math.round(value);
  if (rounded < min) return min;
  if (rounded > max) return max;
  return rounded;
}

function encodeFrame(type: number, payload: Buffer): Buffer {
  const header = Buffer.alloc(5);
  header[0] = type;
  header.writeUInt32BE(payload.length, 1);
  return Buffer.concat([header, payload]);
}

function dptyHome(): string {
  return process.env["DPTY_HOME"]?.trim() || NodePath.join(NodeOS.homedir(), ".durable-pty");
}

function dptySocketPath(): string {
  return NodePath.join(dptyHome(), "dpty.sock");
}

function resolveDptyBin(): string {
  const fromEnv = process.env["DPTY_BIN"]?.trim();
  if (fromEnv && fromEnv.length > 0) return fromEnv;
  const exeDir = NodePath.dirname(process.execPath);
  const candidates = [
    NodePath.join(exeDir, "dpty"),
    NodePath.join(NodeOS.homedir(), ".cargo", "bin", "dpty"),
    "/opt/homebrew/bin/dpty",
    "/usr/local/bin/dpty",
  ];
  for (const candidate of candidates) {
    if (NodeFS.existsSync(candidate)) return candidate;
  }
  return "dpty";
}

function connectSocket(): Promise<NodeNet.Socket> {
  return new Promise((resolve, reject) => {
    const socket = NodeNet.connect(dptySocketPath());
    socket.once("connect", () => resolve(socket));
    socket.once("error", (err) => reject(err));
  });
}

let startingDaemon: Promise<void> | null = null;

function ensureDaemon(): Promise<void> {
  if (startingDaemon !== null) return startingDaemon;
  const run = async (): Promise<void> => {
    try {
      const sock = await connectSocket();
      sock.destroy();
      return;
    } catch {}
    const home = dptyHome();
    NodeFS.mkdirSync(home, { recursive: true, mode: 0o700 });
    const logFd = NodeFS.openSync(NodePath.join(home, "dpty.log"), "a");
    const bin = resolveDptyBin();
    const child = NodeChildProcess.spawn(bin, ["serve", "--no-http"], {
      detached: true,
      stdio: ["ignore", logFd, logFd],
      env: process.env,
    });
    const state: { err: Error | null } = { err: null };
    child.once("error", (err) => {
      state.err = err;
    });
    child.unref();

    for (let i = 0; i < 100; i++) {
      if (state.err !== null) {
        throw new Error(`Could not start dpty (${bin}): ${state.err.message}`);
      }
      await new Promise((resolve) => setTimeout(resolve, 50));
      try {
        const sock = await connectSocket();
        sock.destroy();
        return;
      } catch {}
    }
    throw new Error(`dpty daemon did not start (see ${NodePath.join(home, "dpty.log")})`);
  };
  startingDaemon = run().finally(() => {
    startingDaemon = null;
  });
  return startingDaemon;
}

async function connectOrStart(): Promise<NodeNet.Socket> {
  try {
    return await connectSocket();
  } catch {
    await ensureDaemon();
    return connectSocket();
  }
}

function readRpcLine(
  socket: NodeNet.Socket,
  timeoutMs: number,
): Promise<{ response: Record<string, unknown>; rest: Buffer }> {
  return new Promise((resolve, reject) => {
    let buf = Buffer.alloc(0);
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      reject(new Error("dpty request timed out"));
    }, timeoutMs);
    socket.on("data", (chunk: Buffer) => {
      if (settled) return;
      buf = Buffer.concat([buf, chunk]);
      const nl = buf.indexOf(0x0a);
      if (nl < 0) return;
      settled = true;
      clearTimeout(timer);
      try {
        const line = buf.subarray(0, nl).toString("utf8");
        const parsed = JSON.parse(line) as Record<string, unknown>;
        resolve({ response: parsed, rest: Buffer.from(buf.subarray(nl + 1)) });
      } catch (err) {
        reject(err instanceof Error ? err : new Error("Invalid dpty JSON response"));
      }
    });
    socket.once("close", () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(new Error("dpty closed the connection"));
    });
    socket.once("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
  });
}

let nextRpcId = 1;

async function rpcCall(
  method: string,
  params: Record<string, unknown> = {},
  timeoutMs = 15_000,
): Promise<unknown> {
  const socket = await connectOrStart();
  try {
    const pending = readRpcLine(socket, timeoutMs);
    const id = nextRpcId++;
    socket.write(`${JSON.stringify({ id, method, params })}\n`);
    const { response } = await pending;
    if (response["ok"] !== true) {
      const msg = typeof response["error"] === "string" ? response["error"] : "dpty RPC failed";
      throw new Error(msg);
    }
    return response["result"];
  } finally {
    socket.destroy();
  }
}

class DptyProcess implements PtyAdapter.PtyProcess {
  readonly pid: number;
  readonly device: string | undefined = undefined;
  private readonly sessionId: string;
  private readonly socket: NodeNet.Socket;
  private readonly dataListeners = new Set<(data: string) => void>();
  private readonly exitListeners = new Set<(event: PtyAdapter.PtyExitEvent) => void>();
  private static readonly MAX_PENDING_OUTPUT_BYTES = 1024 * 1024;
  private pendingOutput: string[] = [];
  private pendingOutputBytes = 0;
  private exitEvent: PtyAdapter.PtyExitEvent | undefined;
  private closed = false;
  private buf: Buffer;

  constructor(session: DptySessionRecord, socket: NodeNet.Socket, initialRest: Buffer) {
    this.sessionId = session.id;
    this.pid = session.pid ?? session.shim_pid ?? 0;
    this.socket = socket;
    this.buf = initialRest;

    socket.on("data", (chunk: Buffer) => {
      this.buf = Buffer.concat([this.buf, chunk]);
      this.drain();
    });
    socket.once("close", () => {
      this.emitExit({ exitCode: 0, signal: null });
    });
    socket.on("error", () => {
      this.emitExit({ exitCode: 1, signal: null });
    });
    this.drain();
  }

  private emitData(text: string): void {
    if (text.length === 0) return;
    if (this.dataListeners.size === 0) {
      let bytes = Buffer.byteLength(text);
      if (bytes > DptyProcess.MAX_PENDING_OUTPUT_BYTES) {
        const encoded = Buffer.from(text);
        let start = bytes - DptyProcess.MAX_PENDING_OUTPUT_BYTES;
        while ((encoded[start]! & 0xc0) === 0x80) start++;
        text = encoded.toString("utf8", start);
        bytes -= start;
      }
      this.pendingOutput.push(text);
      this.pendingOutputBytes += bytes;
      while (
        this.pendingOutputBytes > DptyProcess.MAX_PENDING_OUTPUT_BYTES &&
        this.pendingOutput.length > 1
      ) {
        const dropped = this.pendingOutput.shift()!;
        this.pendingOutputBytes -= Buffer.byteLength(dropped);
      }
      return;
    }
    for (const listener of this.dataListeners) listener(text);
  }

  private emitExit(event: PtyAdapter.PtyExitEvent): void {
    if (this.exitEvent !== undefined) return;
    this.exitEvent = event;
    this.closed = true;
    // A short-lived command can exit before onData receives its initial output.
    this.buf = Buffer.alloc(0);
    for (const listener of this.exitListeners) listener(event);
    this.exitListeners.clear();
    this.dataListeners.clear();
  }

  private drain(): void {
    let offset = 0;
    while (this.buf.length - offset >= 5) {
      const len = this.buf.readUInt32BE(offset + 1);
      if (this.buf.length - offset < 5 + len) break;
      const frameType = this.buf[offset];
      const payload = this.buf.subarray(offset + 5, offset + 5 + len);
      offset += 5 + len;
      if (frameType === S_DATA) {
        this.emitData(payload.toString("utf8"));
        if (this.closed) return;
      } else if (frameType === S_EXIT) {
        const exitCode = payload.length >= 4 ? payload.readInt32BE(0) : 0;
        this.emitExit({ exitCode, signal: null });
        this.socket.destroy();
        void rpcCall("rm", { id: this.sessionId }).catch(() => undefined);
        return;
      }
    }
    if (offset > 0) {
      this.buf =
        offset === this.buf.length ? Buffer.alloc(0) : Buffer.from(this.buf.subarray(offset));
    }
  }

  write(data: string | Buffer): void {
    if (this.closed) return;
    const payload = typeof data === "string" ? Buffer.from(data, "utf8") : data;
    this.socket.write(encodeFrame(C_INPUT, payload));
  }

  resize(cols: number, rows: number): void {
    if (this.closed) return;
    const payload = Buffer.alloc(4);
    payload.writeUInt16BE(clampInt(cols, 10, 400, 80), 0);
    payload.writeUInt16BE(clampInt(rows, 4, 200, 24), 2);
    this.socket.write(encodeFrame(C_RESIZE, payload));
  }

  kill(_signal?: string): void {
    if (!this.closed) {
      this.closed = true;
      try {
        this.socket.write(encodeFrame(C_DETACH, Buffer.alloc(0)));
      } catch {}
      this.socket.destroy();
    }
    void rpcCall("kill", { id: this.sessionId })
      .catch(() => undefined)
      .finally(() => {
        void rpcCall("rm", { id: this.sessionId }).catch(() => undefined);
      });
    this.emitExit({ exitCode: 0, signal: null });
  }

  onData(callback: (data: string) => void): () => void {
    this.dataListeners.add(callback);
    if (this.pendingOutput.length > 0) {
      const queued = this.pendingOutput;
      this.pendingOutput = [];
      this.pendingOutputBytes = 0;
      for (const chunk of queued) callback(chunk);
    }
    return () => {
      this.dataListeners.delete(callback);
    };
  }

  onExit(callback: (event: PtyAdapter.PtyExitEvent) => void): () => void {
    if (this.exitEvent !== undefined) {
      callback(this.exitEvent);
      return () => {};
    }
    this.exitListeners.add(callback);
    return () => {
      this.exitListeners.delete(callback);
    };
  }
}

async function spawnDptyProcess(input: PtyAdapter.PtySpawnInput): Promise<PtyAdapter.PtyProcess> {
  const cols = clampInt(input.cols, 10, 400, 80);
  const rows = clampInt(input.rows, 4, 200, 24);
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(input.env)) {
    if (typeof v === "string") env[k] = v;
  }
  if (!env["TERM"]) env["TERM"] = "xterm-256color";

  const created = (await rpcCall("new", {
    cmd: input.shell,
    args: input.args ?? [],
    cwd: input.cwd,
    cols,
    rows,
    env,
    labels: { app: "n3code", surface: "terminal" },
    kind: "shell",
    restart: "never",
  })) as DptySessionRecord;

  const socket = await connectOrStart();
  const pending = readRpcLine(socket, 15_000);
  const id = nextRpcId++;
  socket.write(
    `${JSON.stringify({ id, method: "attach", params: { id: created.id, cols, rows } })}\n`,
  );
  const first = await pending;
  if (first.response["ok"] !== true) {
    socket.destroy();
    throw new Error(
      typeof first.response["error"] === "string" ? first.response["error"] : "dpty attach failed",
    );
  }
  const result = first.response["result"] as { session?: DptySessionRecord } | undefined;
  return new DptyProcess(result?.session ?? created, socket, first.rest);
}

export const layer = Layer.succeed(
  PtyAdapter.PtyAdapter,
  PtyAdapter.PtyAdapter.of({
    spawn: Effect.fn("DptyAdapter.spawn")(function* (input) {
      return yield* Effect.tryPromise({
        try: () => spawnDptyProcess(input),
        catch: (cause) =>
          new PtyAdapter.PtySpawnError({
            adapter: "dpty",
            shell: input.shell,
            cause,
          }),
      });
    }),
  }),
);
