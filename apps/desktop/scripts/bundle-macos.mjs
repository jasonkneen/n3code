#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const desktopPkg = JSON.parse(
  NodeFS.readFileSync(NodePath.resolve(desktopDir, "package.json"), "utf8"),
);
const appVersion =
  typeof desktopPkg.version === "string" && desktopPkg.version.trim().length > 0
    ? desktopPkg.version.trim()
    : "0.1.16-nightly.20261211.6097";
const repoRoot = NodePath.resolve(desktopDir, "../..");
const distDir = NodePath.resolve(desktopDir, "dist");
const binPath = NodePath.resolve(distDir, "t3-desktop");
const appDir = NodePath.resolve(distDir, "N3Code.app");
const macosDir = NodePath.resolve(appDir, "Contents/MacOS");
const frameworksDir = NodePath.resolve(appDir, "Contents/Frameworks");
const resDir = NodePath.resolve(appDir, "Contents/Resources");
const resServerDir = NodePath.resolve(resDir, "server");
const resClientDir = NodePath.resolve(resServerDir, "client");

if (!NodeFS.existsSync(binPath)) {
  throw new Error(`Missing ${binPath} — run build-macos.mjs first`);
}

NodeFS.rmSync(appDir, { recursive: true, force: true });
NodeFS.mkdirSync(macosDir, { recursive: true });
NodeFS.mkdirSync(frameworksDir, { recursive: true });
NodeFS.mkdirSync(resServerDir, { recursive: true });

NodeFS.copyFileSync(binPath, NodePath.resolve(macosDir, "N3Code"));

const previewGuestJs = NodePath.resolve(distDir, "preview-guest.js");
if (NodeFS.existsSync(previewGuestJs)) {
  NodeFS.copyFileSync(previewGuestJs, NodePath.resolve(resDir, "preview-guest.js"));
}

// Bundle native scriptc n3-server + libnode.137.dylib + clean server chunks + web client + dpty
const serverDistDir = NodePath.resolve(repoRoot, "apps/server/dist");
const nativeServerBin = NodePath.resolve(repoRoot, "apps/server/native/dist/n3-server");
const libnodeCandidates = [
  process.env.SCRIPTC_LIBNODE
    ? NodePath.join(process.env.SCRIPTC_LIBNODE, "libnode.137.dylib")
    : "",
  NodePath.join(NodeOS.homedir(), ".cache", "n3code", "libnode-darwin-arm64", "libnode.137.dylib"),
  NodePath.resolve(repoRoot, "node_modules/@scriptc/libnode-darwin-arm64/libnode.137.dylib"),
].filter((p) => p.length > 0 && NodeFS.existsSync(p));
const libnodeDylib = libnodeCandidates[0];

let bundledNativeServer = false;
if (NodeFS.existsSync(nativeServerBin) && libnodeDylib) {
  NodeFS.copyFileSync(nativeServerBin, NodePath.resolve(macosDir, "n3-server"));
  NodeFS.chmodSync(NodePath.resolve(macosDir, "n3-server"), 0o755);
  NodeFS.copyFileSync(libnodeDylib, NodePath.resolve(frameworksDir, "libnode.137.dylib"));

  for (const entry of NodeFS.readdirSync(serverDistDir)) {
    if (!entry.endsWith(".mjs")) continue;
    NodeFS.copyFileSync(NodePath.join(serverDistDir, entry), NodePath.join(resServerDir, entry));
  }
  NodeFS.writeFileSync(
    NodePath.join(resServerDir, "package.json"),
    JSON.stringify({ name: "n3-server-bundle", type: "module", private: true }),
    "utf8",
  );

  // Bundle minimal darwin-arm64 local speech runtime (transcribe-cpp + Metal ggml + koffi + lamejs)
  const resNodeModules = NodePath.join(resServerDir, "node_modules");
  const serverNodeModules = NodePath.resolve(repoRoot, "apps/server/node_modules");
  const pnpmStoreDir = NodePath.resolve(repoRoot, "node_modules/.pnpm");
  const findPnpmPkg = (prefix, relPkg) => {
    if (!NodeFS.existsSync(pnpmStoreDir)) return null;
    for (const entry of NodeFS.readdirSync(pnpmStoreDir)) {
      if (!entry.startsWith(prefix)) continue;
      const candidate = NodePath.join(pnpmStoreDir, entry, "node_modules", relPkg);
      if (NodeFS.existsSync(candidate)) return candidate;
    }
    return null;
  };
  const speechDependency = (parent, dependency) =>
    NodePath.resolve(
      NodeFS.realpathSync(NodePath.join(serverNodeModules, parent)),
      "..",
      dependency,
    );
  const speechPkgs = [
    {
      name: "onnxruntime-node",
      src: NodePath.join(serverNodeModules, "onnxruntime-node"),
      skip: new Set(["script", "lib"]),
    },
    {
      name: "onnxruntime-common",
      src: speechDependency("onnxruntime-node", "onnxruntime-common"),
      skip: new Set(["lib"]),
    },
    {
      name: "transcribe-cpp",
      src: NodePath.join(serverNodeModules, "transcribe-cpp"),
      skip: new Set(["scripts", "test"]),
    },
    {
      name: "@transcribe-cpp/darwin-arm64-metal",
      src: speechDependency("transcribe-cpp", "@transcribe-cpp/darwin-arm64-metal"),
      skip: new Set(),
    },
    {
      name: "koffi",
      src: NodePath.join(serverNodeModules, "koffi"),
      skip: new Set(["doc", "vendor"]),
    },
    {
      name: "@koromix/koffi-darwin-arm64",
      src: findPnpmPkg("@koromix+koffi-darwin-arm64@", "@koromix/koffi-darwin-arm64"),
      skip: new Set(),
    },
    {
      name: "@breezystack/lamejs",
      src: NodePath.join(serverNodeModules, "@breezystack/lamejs"),
      skip: new Set(),
    },
  ];
  for (const pkg of speechPkgs) {
    if (!pkg.src || !NodeFS.existsSync(pkg.src)) continue;
    const realSrc = NodeFS.realpathSync(pkg.src);
    const dest = NodePath.join(resNodeModules, pkg.name);
    NodeFS.mkdirSync(NodePath.dirname(dest), { recursive: true });
    NodeFS.cpSync(realSrc, dest, {
      recursive: true,
      filter: (srcPath) => {
        if (srcPath === realSrc) return true;
        const rel = NodePath.relative(realSrc, srcPath);
        if (pkg.name === "onnxruntime-node" && rel.startsWith("bin/napi-v6/")) {
          return (
            rel === "bin/napi-v6/darwin" ||
            rel === "bin/napi-v6/darwin/arm64" ||
            rel === "bin/napi-v6/darwin/arm64/onnxruntime_binding.node" ||
            rel === "bin/napi-v6/darwin/arm64/libonnxruntime.1.dylib"
          );
        }
        const top = rel.split(NodePath.sep)[0];
        return !pkg.skip.has(top) && !srcPath.endsWith(".map");
      },
    });
  }

  const webDistDir = NodePath.resolve(repoRoot, "apps/web/dist");
  if (NodeFS.existsSync(webDistDir)) {
    NodeFS.cpSync(webDistDir, resClientDir, {
      recursive: true,
      filter: (src) => !src.endsWith(".map"),
    });
  }

  const dptyCandidates = [
    process.env.DPTY_BIN ?? "",
    NodePath.join(NodeOS.homedir(), ".cargo", "bin", "dpty"),
    "/opt/homebrew/bin/dpty",
    "/usr/local/bin/dpty",
  ].filter((p) => p.length > 0 && NodeFS.existsSync(p));
  if (dptyCandidates[0]) {
    const destDpty = NodePath.resolve(macosDir, "dpty");
    NodeFS.copyFileSync(dptyCandidates[0], destDpty);
    NodeFS.chmodSync(destDpty, 0o755);
  }
  bundledNativeServer = true;
}

// Record repo root + node path hints for dev fallback when native server isn't bundled
NodeFS.writeFileSync(
  NodePath.resolve(resDir, "runtime-paths.json"),
  JSON.stringify(
    bundledNativeServer
      ? { bundledNativeServer }
      : {
          repoRoot,
          nodePath: process.execPath,
          serverEntry: NodePath.resolve(repoRoot, "apps/server/dist/bin.mjs"),
          bundledNativeServer,
        },
    null,
    2,
  ),
  "utf8",
);

// Build real T3 Code .icns from assets/prod/t3-black-web-icon-512x512.png
const srcIcon = NodePath.resolve(repoRoot, "assets/prod/t3-black-web-icon-512x512.png");
let hasIcon = false;
if (NodeFS.existsSync(srcIcon)) {
  const iconset = NodePath.join(NodeOS.tmpdir(), `t3code-icon-${process.pid}.iconset`);
  NodeFS.rmSync(iconset, { recursive: true, force: true });
  NodeFS.mkdirSync(iconset, { recursive: true });
  const sizes = [
    [16, "icon_16x16.png"],
    [32, "icon_16x16@2x.png"],
    [32, "icon_32x32.png"],
    [64, "icon_32x32@2x.png"],
    [128, "icon_128x128.png"],
    [256, "icon_128x128@2x.png"],
    [256, "icon_256x256.png"],
    [512, "icon_256x256@2x.png"],
    [512, "icon_512x512.png"],
  ];
  try {
    for (const [px, name] of sizes) {
      NodeChildProcess.execFileSync(
        "sips",
        ["-z", String(px), String(px), srcIcon, "--out", NodePath.join(iconset, name)],
        { stdio: "ignore" },
      );
    }
    NodeChildProcess.execFileSync(
      "iconutil",
      ["-c", "icns", iconset, "-o", NodePath.resolve(resDir, "AppIcon.icns")],
      { stdio: "ignore" },
    );
    hasIcon = true;
  } catch {
    // non-fatal if iconutil unavailable
  } finally {
    NodeFS.rmSync(iconset, { recursive: true, force: true });
  }
}

const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>N3 Code</string>
  <key>CFBundleExecutable</key><string>N3Code</string>
  <key>CFBundleIdentifier</key><string>com.t3tools.t3code.native</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>N3 Code</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${appVersion}</string>
  <key>CFBundleVersion</key><string>${appVersion}</string>
  ${hasIcon ? "<key>CFBundleIconFile</key><string>AppIcon</string>" : ""}
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>N3 Code uses your microphone for local voice dictation.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict>
</plist>
`;

NodeFS.writeFileSync(NodePath.resolve(appDir, "Contents/Info.plist"), plist, "utf8");
const signables = [
  NodePath.resolve(frameworksDir, "libnode.137.dylib"),
  NodePath.resolve(macosDir, "n3-server"),
  NodePath.resolve(macosDir, "dpty"),
];
const collectNativeBins = (dir) => {
  if (!NodeFS.existsSync(dir)) return;
  for (const entry of NodeFS.readdirSync(dir, { withFileTypes: true })) {
    const full = NodePath.join(dir, entry.name);
    if (entry.isDirectory()) collectNativeBins(full);
    else if (entry.name.endsWith(".dylib") || entry.name.endsWith(".node")) signables.push(full);
  }
};
collectNativeBins(NodePath.join(resServerDir, "node_modules"));
for (const nested of signables) {
  if (NodeFS.existsSync(nested)) {
    NodeChildProcess.execFileSync("codesign", ["--force", "--sign", "-", nested], {
      stdio: "inherit",
    });
  }
}
NodeChildProcess.execFileSync("codesign", ["--force", "--deep", "--sign", "-", appDir], {
  stdio: "inherit",
});
console.log(
  `[desktop:bundle-macos] created and signed ${appDir} (bundledNativeServer=${bundledNativeServer})`,
);
