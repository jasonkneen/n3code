#!/usr/bin/env node
import * as NodeRuntime from "@effect/platform-node/NodeRuntime";
import * as NodeServices from "@effect/platform-node/NodeServices";
import * as HostProcess from "@t3tools/shared/HostProcess";
import * as DateTime from "effect/DateTime";
import * as Console from "effect/Console";
import * as Effect from "effect/Effect";
import * as FileSystem from "effect/FileSystem";
import * as Schema from "effect/Schema";
import * as Stream from "effect/Stream";
import { Command, Flag } from "effect/cli";
import { ChildProcess, ChildProcessSpawner } from "effect/process";

const repo = "jasonkneen/n3code";
const dist = "apps/desktop/dist";
const files = [
  "apps/desktop/package.json",
  "apps/server/package.json",
  "apps/web/package.json",
  "packages/contracts/package.json",
  "apps/desktop/macos/main.m",
  "apps/desktop/scripts/bundle-macos.mjs",
  "apps/server/native/core/src/index.ts",
];

class ReleaseError extends Schema.TaggedError<ReleaseError>()("ReleaseError", {
  message: Schema.String,
}) {}

const run = Effect.fn("releaseN3.run")(function* (cmd: string, args: string[], cwd = ".") {
  const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
  const child = yield* spawner.spawn(
    ChildProcess.make(cmd, args, { cwd, stdout: "inherit", stderr: "inherit" }),
  );
  if ((yield* child.exitCode) !== 0) {
    return yield* new ReleaseError({ message: [cmd, ...args].join(" ") + " failed" });
  }
}, Effect.scoped);

const output = Effect.fn("releaseN3.output")(function* (cmd: string, ...args: string[]) {
  const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
  const child = yield* spawner.spawn(ChildProcess.make(cmd, args, { stderr: "inherit" }));
  const [text, code] = yield* Effect.all(
    [child.stdout.pipe(Stream.decodeText(), Stream.mkString), child.exitCode],
    { concurrency: 2 },
  );
  if (code !== 0) return yield* new ReleaseError({ message: cmd + " failed" });
  return text.trim();
}, Effect.scoped);

export const verifyN3 = Effect.fn("releaseN3.verify")(function* (version: string) {
  const app = dist + "/N3Code.app";
  const bin = app + "/Contents/MacOS";
  const base = "N3Code-" + version + "-darwin-arm64";
  yield* run("codesign", ["--verify", "--deep", "--strict", app]);
  yield* run("test", ["-x", bin + "/dpty"]);
  yield* run("test", ["-s", app + "/Contents/Resources/server/client/index.html"]);
  yield* run("test", ["-s", app + "/Contents/Resources/server/bin.mjs"]);
  yield* run(bin + "/N3Code", ["--self-test"]);
  yield* run(bin + "/n3-server", ["--self-test"]);
  if (
    (yield* output(bin + "/n3-server", "--version")) !== version ||
    (yield* output(
      "plutil",
      "-extract",
      "CFBundleShortVersionString",
      "raw",
      app + "/Contents/Info.plist",
    )) !== version
  ) {
    return yield* new ReleaseError({ message: "Bundle version mismatch" });
  }
  yield* run("shasum", ["-a", "256", "-c", base + ".sha256"], dist);
  yield* run("hdiutil", ["verify", base + ".dmg"], dist);
  return ["dmg", "zip", "sha256"].map((ext) => dist + "/" + base + "." + ext);
});

export const releaseN3 = Effect.fn("releaseN3")(function* (
  publish: boolean,
  allowCheckFailures: boolean,
) {
  const fs = yield* FileSystem.FileSystem;
  if ((yield* HostProcess.Platform) !== "darwin" || (yield* HostProcess.Architecture) !== "arm64") {
    return yield* new ReleaseError({ message: "Run on Apple Silicon macOS" });
  }
  if (publish) {
    if (
      (yield* output("git", "branch", "--show-current")) !== "n3-code" ||
      (yield* output("git", "status", "--porcelain")) ||
      !/^https:\/\/github.com\/jasonkneen\/n3code(?:\.git)?$/.test(
        yield* output("git", "remote", "get-url", "--push", "origin"),
      )
    ) {
      return yield* new ReleaseError({
        message: "Expected clean n3-code checkout with the N3 HTTPS origin",
      });
    }
    yield* run("gh", ["auth", "status", "--hostname", "github.com"]);
    yield* run("git", ["fetch", "origin", "n3-code"]);
    yield* run("git", ["merge", "--ff-only", "origin/n3-code"]);
    yield* run("git", ["fetch", "https://github.com/pingdotgg/t3code.git", "main", "--no-tags"]);
    yield* run("git", ["merge", "--no-edit", "FETCH_HEAD"]);
  }
  const manifest = yield* fs.readFileString("apps/desktop/package.json");
  const match = /"version": "(\d+\.\d+\.\d+)-nightly\.(\d{8})\.(\d+)"/.exec(manifest);
  if (!match) return yield* new ReleaseError({ message: "Expected N3 nightly version" });
  const current = match[1] + "-nightly." + match[2] + "." + match[3];
  if (!publish) {
    yield* verifyN3(current);
    return;
  }
  if (yield* output("git", "tag", "--points-at", "HEAD", "--list", "v" + current + "-n3.*")) {
    return yield* Console.log("Already released this commit");
  }
  const date = DateTime.formatIsoDate(yield* DateTime.now).replaceAll("-", "");
  if (date < String(match[2])) return yield* new ReleaseError({ message: "Check system date" });
  const version = match[1] + "-nightly." + date + "." + (Number(match[3]) + 1);
  const tag = "v" + version + "-n3.1";
  if (
    (yield* output("git", "tag", "--list", tag)) ||
    (yield* output("git", "ls-remote", "origin", "refs/tags/" + tag))
  ) {
    return yield* new ReleaseError({ message: tag + " already exists" });
  }
  yield* run("vp", ["i", "--frozen-lockfile"]);
  const checks = run("vp", ["run", "check:changed", "origin/n3-code", "--compact"]);
  yield* allowCheckFailures
    ? checks.pipe(Effect.catchTags({ ReleaseError: (e) => Console.warn(e.message) }))
    : checks;
  const updates = yield* Effect.forEach(files, (file) =>
    Effect.gen(function* () {
      const body = yield* fs.readFileString(file);
      if (body.split(current).length !== 2)
        return yield* new ReleaseError({ message: "Check version in " + file });
      return { file, body: body.replace(current, version) };
    }),
  );
  for (const { file, body } of updates) yield* fs.writeFileString(file, body);
  yield* run("vp", ["run", "build"], "apps/server");
  yield* run("node", ["apps/server/scripts/build-native.mjs"]);
  yield* run("vp", ["run", "build"], "apps/desktop");
  yield* run("node", ["apps/desktop/scripts/package-release.mjs"]);
  const assets = yield* verifyN3(version);
  for (const { file, body } of updates) {
    if ((yield* fs.readFileString(file)) !== body)
      return yield* new ReleaseError({ message: "Concurrent change in " + file });
  }
  yield* run("git", [
    "diff",
    "--exit-code",
    "--",
    ".",
    ...files.map((file) => ":(exclude)" + file),
  ]);
  yield* run("git", ["diff", "--cached", "--exit-code"]);
  yield* run("git", ["commit", "-m", "chore: version " + version, "--", ...files]);
  yield* run("git", ["tag", "-a", tag, "-m", "N3 Code " + version]);
  yield* run("git", ["push", "--atomic", "origin", "HEAD:refs/heads/n3-code", "refs/tags/" + tag]);
  yield* run("gh", [
    "release",
    "create",
    tag,
    ...assets,
    "--repo",
    repo,
    "--verify-tag",
    "--prerelease",
    "--title",
    "N3 Code " + version + " (macOS arm64)",
    "--notes",
    "Native Apple Silicon nightly. Drag N3Code.app into Applications. Ad-hoc signed, not notarized. SHA-256 checksums attached.",
  ]);
});

if (import.meta.main) {
  Command.run(
    Command.make(
      "release-n3",
      {
        publish: Flag.Boolean("publish").pipe(
          Flag.withDefault(false),
          Flag.withDescription(
            "Sync, build and publish a new nightly. Without this flag, verify existing artifacts.",
          ),
        ),
        allowCheckFailures: Flag.Boolean("allow-check-failures").pipe(
          Flag.withDefault(false),
          Flag.withDescription(
            "Continue after check:changed errors. Build and artifact checks remain mandatory.",
          ),
        ),
      },
      ({ publish, allowCheckFailures }) => releaseN3(publish, allowCheckFailures),
    ),
    { version: "0.0.0" },
  ).pipe(Effect.provide(NodeServices.layer), NodeRuntime.runMain);
}
