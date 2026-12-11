export type {
  ServerCoreMsg,
  ServerLaunchAction,
  ServerLaunchPlan,
  ServerLaunchRequest,
  ServerVersionInfo,
} from "./types.ts";
import type {
  ServerCoreMsg,
  ServerLaunchAction,
  ServerLaunchPlan,
  ServerLaunchRequest,
  ServerVersionInfo,
} from "./types.ts";

const APP_NAME = "N3 Code";
const SERVER_VERSION = "0.1.16-nightly.20261211.6097";
const RUNTIME_TAG = "scriptc-native";

function cleanTrailingSlash(p: string): string {
  let end = p.length;
  while (end > 1 && p.charCodeAt(end - 1) === 47) {
    end -= 1;
  }
  return p.slice(0, end);
}

function joinPath(a: string, b: string): string {
  if (a.length === 0) return b;
  if (b.length === 0) return a;
  const left = cleanTrailingSlash(a);
  if (left === "/") return "/" + b;
  return left + "/" + b;
}

function parentDir(p: string): string {
  const clean = cleanTrailingSlash(p);
  const idx = clean.lastIndexOf("/");
  if (idx <= 0) return "/";
  return clean.slice(0, idx);
}

export function augmentPath(currentPath: string, homeDir: string): string {
  const existing = currentPath.length > 0 ? currentPath.split(":") : [];
  const extras: string[] = [];
  if (homeDir.length > 0) {
    extras.push(joinPath(homeDir, ".local/bin"));
    extras.push(joinPath(homeDir, ".local/share/vite-plus/bin"));
    extras.push(joinPath(homeDir, ".volta/bin"));
    extras.push(joinPath(homeDir, ".npm-global/bin"));
    extras.push(joinPath(homeDir, ".bun/bin"));
    extras.push(joinPath(homeDir, ".cargo/bin"));
  }
  extras.push("/opt/homebrew/bin");
  extras.push("/usr/local/bin");
  extras.push("/usr/bin");
  extras.push("/bin");
  extras.push("/usr/sbin");
  extras.push("/sbin");

  const merged: string[] = [];
  for (let i = 0; i < existing.length; i++) {
    const seg = existing[i]!;
    if (seg.length === 0) continue;
    if (merged.indexOf(seg) === -1) merged.push(seg);
  }
  for (let i = 0; i < extras.length; i++) {
    const seg = extras[i]!;
    if (seg.length === 0) continue;
    if (merged.indexOf(seg) === -1) merged.push(seg);
  }
  return merged.join(":");
}

function makePlan(
  ok: boolean,
  action: ServerLaunchAction,
  error: string,
  augmentedPath: string,
  libnodeCandidates: string[],
  serverEntryCandidates: string[],
  webDistCandidates: string[],
  dptyCandidates: string[],
  fallbackCwd: string,
  needsChdir: boolean,
): ServerLaunchPlan {
  return {
    ok,
    action,
    version: SERVER_VERSION,
    error,
    augmentedPath,
    libnodeCandidates,
    serverEntryCandidates,
    webDistCandidates,
    dptyCandidates,
    fallbackCwd,
    needsChdir,
  };
}

export function init(): ServerLaunchPlan {
  return makePlan(true, "launch", "", "", [], [], [], [], "/tmp", false);
}

export function update(state: ServerLaunchPlan, msg: ServerCoreMsg): ServerLaunchPlan {
  if (msg.kind === "self_test") return state;
  return state;
}

export function getVersionJson(): string {
  const info: ServerVersionInfo = {
    appName: APP_NAME,
    version: SERVER_VERSION,
    runtime: RUNTIME_TAG,
  };
  return JSON.stringify(info);
}

function endsWithScriptExt(arg: string): boolean {
  return (
    arg.endsWith(".js") ||
    arg.endsWith(".mjs") ||
    arg.endsWith(".cjs") ||
    arg.endsWith(".ts") ||
    arg.endsWith(".mts") ||
    arg.endsWith(".cts")
  );
}

function isNodePassthroughArg(arg: string): boolean {
  if (arg.length === 0) return false;
  if (
    arg === "-e" ||
    arg === "--eval" ||
    arg === "-p" ||
    arg === "--print" ||
    arg === "-c" ||
    arg === "--check" ||
    arg === "-r" ||
    arg === "--require" ||
    arg === "--import" ||
    arg === "--loader" ||
    arg === "--input-type" ||
    arg === "--no-warnings" ||
    arg === "--no-deprecation" ||
    arg === "--experimental-strip-types" ||
    arg === "--expose-gc" ||
    arg === "--use-env-proxy" ||
    arg === "--enable-source-maps" ||
    arg === "-"
  ) {
    return true;
  }
  if (
    arg.startsWith("--eval=") ||
    arg.startsWith("--print=") ||
    arg.startsWith("--input-type=") ||
    arg.startsWith("--import=") ||
    arg.startsWith("--require=") ||
    arg.startsWith("--loader=") ||
    arg.startsWith("--env-file") ||
    arg.startsWith("--max-old-space-size=") ||
    arg.startsWith("--dns-result-order=") ||
    arg.startsWith("--conditions=") ||
    arg.startsWith("--title=")
  ) {
    return true;
  }
  return endsWithScriptExt(arg);
}

export function prepareLaunchJson(rawJson: string): string {
  try {
    const parsed = JSON.parse(rawJson) as Partial<ServerLaunchRequest>;
    const argv = Array.isArray(parsed.argv) ? parsed.argv : [];
    const exeDir = typeof parsed.exeDir === "string" ? cleanTrailingSlash(parsed.exeDir) : "";
    const cwd = typeof parsed.cwd === "string" ? parsed.cwd : "/";
    const homeDir = typeof parsed.homeDir === "string" ? cleanTrailingSlash(parsed.homeDir) : "";
    const currentPath = typeof parsed.currentPath === "string" ? parsed.currentPath : "";
    const envLibnode = typeof parsed.envLibnode === "string" ? parsed.envLibnode : "";
    const envServerEntry = typeof parsed.envServerEntry === "string" ? parsed.envServerEntry : "";
    const envWebDist = typeof parsed.envWebDist === "string" ? parsed.envWebDist : "";
    const envDptyBin = typeof parsed.envDptyBin === "string" ? parsed.envDptyBin : "";

    const augmentedPath = augmentPath(currentPath, homeDir);
    const fallbackCwd =
      homeDir.length > 0 ? joinPath(homeDir, "Library/Application Support/T3Code-Native") : "/tmp";
    const needsChdir = cwd.length === 0 || cwd === "/";

    if (argv.length === 1 && (argv[0] === "--version" || argv[0] === "-v")) {
      return JSON.stringify(
        makePlan(true, "print_version", "", augmentedPath, [], [], [], [], fallbackCwd, false),
      );
    }
    if (argv.length === 1 && argv[0] === "--self-test") {
      return JSON.stringify(
        makePlan(true, "self_test", "", augmentedPath, [], [], [], [], fallbackCwd, false),
      );
    }

    const contentsDir = parentDir(exeDir);
    const libnodeCandidates: string[] = [];
    if (envLibnode.length > 0) libnodeCandidates.push(envLibnode);
    if (exeDir.length > 0) {
      libnodeCandidates.push(joinPath(contentsDir, "Frameworks/libnode.137.dylib"));
      libnodeCandidates.push(joinPath(exeDir, "libnode.137.dylib"));
      libnodeCandidates.push(joinPath(parentDir(exeDir), "libnode/libnode.137.dylib"));
    }
    if (homeDir.length > 0) {
      libnodeCandidates.push(
        joinPath(homeDir, ".cache/n3code/libnode-darwin-arm64/libnode.137.dylib"),
      );
    }

    const serverEntryCandidates: string[] = [];
    if (envServerEntry.length > 0) serverEntryCandidates.push(envServerEntry);
    if (exeDir.length > 0) {
      serverEntryCandidates.push(joinPath(contentsDir, "Resources/server/bin.mjs"));
      serverEntryCandidates.push(joinPath(exeDir, "bin.mjs"));
      serverEntryCandidates.push(joinPath(exeDir, "server/bin.mjs"));
    }

    const webDistCandidates: string[] = [];
    if (envWebDist.length > 0) webDistCandidates.push(envWebDist);
    if (exeDir.length > 0) {
      webDistCandidates.push(joinPath(contentsDir, "Resources/client"));
      webDistCandidates.push(joinPath(exeDir, "client"));
    }

    const dptyCandidates: string[] = [];
    if (envDptyBin.length > 0) dptyCandidates.push(envDptyBin);
    if (exeDir.length > 0) {
      dptyCandidates.push(joinPath(exeDir, "dpty"));
    }
    if (homeDir.length > 0) {
      dptyCandidates.push(joinPath(homeDir, ".cargo/bin/dpty"));
    }
    dptyCandidates.push("/opt/homebrew/bin/dpty");
    dptyCandidates.push("/usr/local/bin/dpty");

    const action: ServerLaunchAction =
      argv.length > 0 && isNodePassthroughArg(argv[0]!) ? "node_passthrough" : "launch";

    return JSON.stringify(
      makePlan(
        true,
        action,
        "",
        augmentedPath,
        libnodeCandidates,
        serverEntryCandidates,
        webDistCandidates,
        dptyCandidates,
        fallbackCwd,
        action === "launch" && needsChdir,
      ),
    );
  } catch {
    return JSON.stringify(
      makePlan(false, "error", "invalid_launch_request_json", "", [], [], [], [], "/tmp", false),
    );
  }
}

export function runSelfTestJson(): string {
  try {
    const poisonRaw = prepareLaunchJson("{bad json");
    const poison = JSON.parse(poisonRaw) as ServerLaunchPlan;
    const verRaw = prepareLaunchJson(
      JSON.stringify({
        argv: ["--version"],
        exeDir: "/Applications/N3Code.app/Contents/MacOS",
        cwd: "/",
        homeDir: "/Users/test",
        currentPath: "/usr/bin:/bin",
        envLibnode: "",
        envServerEntry: "",
        envWebDist: "",
        envDptyBin: "",
      }),
    );
    const ver = JSON.parse(verRaw) as ServerLaunchPlan;
    const launchRaw = prepareLaunchJson(
      JSON.stringify({
        argv: ["--bootstrap-fd", "0"],
        exeDir: "/Applications/N3Code.app/Contents/MacOS",
        cwd: "/",
        homeDir: "/Users/test",
        currentPath: "/usr/bin:/bin",
        envLibnode: "",
        envServerEntry: "",
        envWebDist: "",
        envDptyBin: "",
      }),
    );
    const launch = JSON.parse(launchRaw) as ServerLaunchPlan;

    const evalRaw = prepareLaunchJson(
      JSON.stringify({
        argv: ["-e", "console.log(1)"],
        exeDir: "/Applications/N3Code.app/Contents/MacOS",
        cwd: "/",
        homeDir: "/Users/test",
        currentPath: "/usr/bin:/bin",
        envLibnode: "",
        envServerEntry: "",
        envWebDist: "",
        envDptyBin: "",
      }),
    );
    const evalPlan = JSON.parse(evalRaw) as ServerLaunchPlan;

    const ok =
      poison.ok === false &&
      poison.action === "error" &&
      ver.ok === true &&
      ver.action === "print_version" &&
      evalPlan.ok === true &&
      evalPlan.action === "node_passthrough" &&
      evalPlan.needsChdir === false &&
      launch.ok === true &&
      launch.action === "launch" &&
      launch.needsChdir === true &&
      launch.augmentedPath.indexOf("/opt/homebrew/bin") !== -1 &&
      launch.libnodeCandidates[0] ===
        "/Applications/N3Code.app/Contents/Frameworks/libnode.137.dylib" &&
      launch.serverEntryCandidates[0] ===
        "/Applications/N3Code.app/Contents/Resources/server/bin.mjs";

    return JSON.stringify({
      ok,
      version: SERVER_VERSION,
      runtime: RUNTIME_TAG,
      poisonHandled: poison.ok === false,
      versionFastPath: ver.action === "print_version",
      bundleResolution: launch.libnodeCandidates[0] ?? "",
    });
  } catch {
    return JSON.stringify({ ok: false, error: "self_test_exception" });
  }
}
