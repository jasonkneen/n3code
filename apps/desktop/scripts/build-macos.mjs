#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const outDir = NodePath.resolve(desktopDir, "dist");
NodeFS.mkdirSync(outDir, { recursive: true });

const mainM = NodePath.resolve(desktopDir, "macos/main.m");
const coreLib = NodePath.resolve(desktopDir, "core/.scriptc/core.host.lib.a");
const genDir = NodePath.resolve(desktopDir, "generated");
const outBin = NodePath.resolve(outDir, "t3-desktop");

if (!NodeFS.existsSync(coreLib)) {
  throw new Error(`Missing ${coreLib} — run build-core.mjs first`);
}

console.log(`[desktop:build-macos] linking ${mainM} + ${coreLib} -> ${outBin}`);
NodeChildProcess.execFileSync(
  "clang",
  [
    "-fobjc-arc",
    "-O2",
    "-Wall",
    "-Wextra",
    `-I${genDir}`,
    mainM,
    coreLib,
    "-framework",
    "Cocoa",
    "-framework",
    "WebKit",
    "-framework",
    "QuartzCore",
    "-framework",
    "ImageIO",
    "-framework",
    "Security",
    "-lc++",
    "-lm",
    "-o",
    outBin,
  ],
  { cwd: desktopDir, stdio: "inherit" },
);

NodeChildProcess.execFileSync("strip", ["-x", outBin], { stdio: "inherit" });
console.log(`[desktop:build-macos] built stripped binary ${outBin}`);
