<p align="center">
  <a href="https://github.com/jasonkneen/n3code">
    <img src="./assets/prod/t3-black-web-icon-192x192.png" width="80" height="80" alt="N3 Code logo" />
  </a>
</p>

<h1 align="center">N3 Code</h1>

<p align="center">A native macOS &amp; open-source control plane for coding agents — rebuilt on Cocoa, WKWebView, and <code>scriptc</code> by Vercel.</p>

<p align="center">
  <a href="https://github.com/jasonkneen/n3code/releases"><strong>Releases</strong></a> ·
  <a href="#how-n3-code-differs-from-t3-code">What's Different</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="./docs/README.md">Docs</a> ·
  <a href="https://x.com/jasonkneen">@jasonkneen</a>
</p>

<p align="center">
  <a href="https://github.com/jasonkneen/n3code">
    <img src="./.github/readme/hero.webp" width="100%" alt="N3 Code on desktop with a finished Claude thread, next to the phone app asking to approve a command from Codex" />
  </a>
</p>

> An unofficial fork based on the MIT-licensed [T3 Code](https://github.com/pingdotgg/t3code) source code, updated to use `scriptc` by Vercel by [Jason Kneen](https://x.com/jasonkneen). Not affiliated with or endorsed by T3 Tools, Inc.

N3 Code runs the coding agents on your machine and gives them one fast interface. Start a thread at your desk, then approve the next step from your phone.

It works with Claude Code, Codex, OpenCode, Grok Build, Antigravity, Kiro, Pi, Muse Code, fx, and any [ACP](./docs/user/providers-acp.md) agent. If an agent is set up on your computer, N3 Code can control it.

## How N3 Code differs from T3 Code

T3 Code ships an Electron desktop shell. **N3 Code** replaces Electron on macOS with a lightweight native macOS shell compiled with **`scriptc`** (by Vercel) and Cocoa/WebKit while keeping full compatibility with the upstream server, web UI, contracts, and mobile clients:

| Area                         | T3 Code (upstream)                            | N3 Code (`n3-code`)                                                                                                                                                                     |
| ---------------------------- | --------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **macOS Desktop Shell**      | Electron (Chromium + Node main process)       | Native Objective-C Cocoa + `WKWebView` linked against a 100% static `scriptc` core (`--node-islands=off`), zero Electron and zero `node_modules` in `apps/desktop`                      |
| **Bundled Server**           | Electron Node runtime launching `apps/server` | Standalone native `n3-server` launcher built with `scriptc` + embedded `libnode`, native `dpty` PTYs, and bundled Apple Silicon Metal speech runtime (`transcribe-cpp` + Metal `ggml`)  |
| **Browser Previews**         | Electron `<webview>` / `WebContentsView`      | Native child `WKWebView` instances with element picker annotations, screenshots, find-in-page, and native Web Inspector                                                                 |
| **Menus, Fonts & Frontends** | Electron `Menu` / Chromium font API           | Native macOS `NSMenu` bar & context menus, `NSFontManager` system font enumeration, and `View → Use Custom Frontend…` serving local builds over `t3code://app` with live vnode watching |
| **Remote & Tailscale**       | Electron desktop backend exposure             | Native `ifaddrs` LAN detection and Tailscale Serve HTTPS integration directly in the Cocoa shell                                                                                        |
| **ACP Providers**            | Raw discovered model display names            | Optional regex + replacement rules to rewrite verbose discovered ACP model names in the UI while preserving model IDs                                                                   |

## Architecture

N3 Code keeps all execution — agent processes, terminals, Git worktrees, checkpoints, and credentials — on the environment that owns the workspace. Every client (native macOS desktop, web, and mobile) talks to it over authenticated WebSocket RPC and HTTP.

```mermaid
flowchart TB
  subgraph Clients["Client Surfaces"]
    Desktop["Native macOS Desktop<br/>Cocoa · WKWebView · scriptc core<br/>t3code://app · child WKWebView previews"]
    Web["Web App<br/>React + Vite · React Compiler · i18n"]
    Mobile["Mobile Clients<br/>apps/mobile (RN) · apps/mobile-nitro"]
  end

  subgraph Shared["Shared Boundary"]
    Runtime["packages/client-runtime<br/>Connections, reconnects & synced domain state"]
    Contracts["packages/contracts<br/>Effect Schema RPC contracts & auth scopes"]
  end

  subgraph Server["Environment Server (apps/server · n3-server / Effect)"]
    Orch["Orchestrator<br/>Pure command → event decisions"]
    Sink["EventSink<br/>Atomic SQLite transaction"]
    DB["SQLite (statev2)<br/>Projections, replay log & outbox"]
    Worker["EffectWorker<br/>Async I/O on per-thread lanes"]
    Orch --> Sink --> DB --> Worker
    Worker -. "results as Commands" .-> Orch
  end

  subgraph Adapters["Adapters & Local Environment"]
    Providers["Agent Providers<br/>Claude, Codex, Cursor, Grok,<br/>OpenCode, Kiro, Pi, Muse, fx, ACP"]
    Git["Git & PTY<br/>Worktrees, hidden-ref checkpoints,<br/>diffs & native dpty terminals"]
    Tools["MCP & Workflows<br/>MCP gateway, skills,<br/>TS workflows & schedules"]
    Forges["Forges & Secrets<br/>GitHub, GitLab, Bitbucket,<br/>Linear, Jira, 1Password, SSH"]
  end

  Desktop --> Runtime
  Web --> Runtime
  Mobile --> Runtime
  Runtime <-->|"Authenticated WS RPC + HTTP<br/>(Local · LAN · Tailscale · Relay)"| Orch
  Sink -. "projection deltas" .-> Runtime
  Contracts -. "typed wire boundary" .- Runtime
  Contracts -. "typed wire boundary" .- Server
  Worker --> Providers
  Worker --> Git
  Worker --> Tools
  Worker --> Forges
```

### Key ownership boundaries

- **`apps/desktop`** — Native macOS shell (`macos/main.m` + static `scriptc` core in `core/`). Supervises the bundled `n3-server` over `--bootstrap-fd 0`, renders `apps/web` (or a custom frontend via `t3code://app`), hosts native child `WKWebView` previews, and bridges native menus, dialogs, fonts, and network exposure.
- **`apps/server`** — Effect-based environment server (`Orchestrator → EventSink → SQLite → EffectWorker`) plus the standalone native macOS launcher (`apps/server/native/`). Owns provider processes, `dpty` terminals, Git worktrees, hidden-ref checkpoints, durable workflows, and project files.
- **`packages/client-runtime` & `packages/contracts`** — Shared connection management, multi-environment routing, synced domain state, and Effect Schema wire contracts shared across desktop, web, and mobile.
- **`packages/provider-*`, `packages/source-control-*`, `packages/issue-tracker-*`, `packages/secret-provider-*`** — Modular adapter packages isolating provider protocols, forge APIs, trackers, and secret stores behind capability-driven interfaces.

See [docs/internals/01_architecture.md](./docs/internals/01_architecture.md) for deeper invariants and subsystem docs.

## What you get

- **Your subscriptions.** N3 Code does not resell tokens. It drives the agents you are already signed in to.
- **Every agent in one place.** Change models in the middle of a thread. Let Claude hand a task to Codex.
- **Native macOS speed.** Instant startup, native Cocoa menus and WebKit rendering, and a bundled standalone server with zero Electron overhead.
- **Desktop, web, and phone.** One server, and every client shows the same threads.
- **Remote ready.** Run agents on any machine. Connect over your local network, Tailscale, or [T3 Connect](./docs/user/remote-access.md).
- **Git built in.** Each thread can work in its own worktree. Review the diff, then commit, push, and open a pull request with one button.
- **Open.** Source code is MIT licensed.

## Install

### macOS Desktop App (Apple Silicon)

Download the latest `N3Code-*.dmg` or `.zip` from [GitHub Releases](https://github.com/jasonkneen/n3code/releases), drag **N3 Code** into `/Applications`, and launch.

> Because builds are ad-hoc signed rather than notarized with an Apple Developer certificate, on first launch macOS may prompt you to allow the app in **System Settings → Privacy & Security** (or run `xattr -cr /Applications/N3Code.app`).

### Build from source

Requires macOS (Apple Silicon), Xcode Command Line Tools (`clang`, `codesign`), [Vite+](https://viteplus.dev) (`vp`), and `scriptc`.

```bash
vp i
(cd apps/web && vp run build)
(cd apps/server && vp run build)
node apps/server/scripts/build-native.mjs
(cd apps/desktop && vp run build)
```

This produces a signed standalone `apps/desktop/dist/N3Code.app`.

### Publish a native macOS nightly

From a clean `n3-code` checkout, run **`vp run nightly`** to sync upstream, build, tag, push and publish a GitHub prerelease. Use `vp run release:n3` to verify existing artifacts locally. See the [nightly runbook](docs/operations/03_release.md#n3-code-native-macos-nightly) for prerequisites and recovery.

### Sign in to an agent

N3 Code needs at least one agent installed and signed in — for example [Claude Code](https://claude.com/product/claude-code) (`claude auth login`) or [Codex CLI](https://developers.openai.com/codex/cli) (`codex login`), or any agent from the [ACP Registry](./docs/user/providers-acp.md).

## Documentation

- [Install and first run](./docs/user/install.md)
- [Remote access from a phone or another machine](./docs/user/remote-access.md)
- [Permission modes](./docs/user/permission-modes.md)
- [Source control](./docs/user/source-control.md)
- [Custom frontends on desktop](./docs/user/custom-frontends.md)
- [Connect outside agents over MCP](./docs/user/outside-agents.md)
- [FAQ](./docs/user/faq.md)

[All docs](./docs/README.md) has the full list.

## Credits

- **N3 Code** native macOS + `scriptc` (by Vercel) port by [Jason Kneen](https://x.com/jasonkneen).
- Based on the MIT-licensed [T3 Code](https://github.com/pingdotgg/t3code) open-source codebase by T3 Tools, Inc.

## License

The source code in this repository is licensed under the [MIT License](./LICENSE).

## Trademarks and forks

The MIT license applies **only to the source code**. It does not grant any rights to T3 Tools, Inc.'s trademarks, branding, or trade dress, including the **T3 Code** name, wordmark, logos, and application icons. N3 Code is an independent, unofficial fork and is not affiliated with or endorsed by T3 Tools, Inc.

See [TRADEMARK.md](./TRADEMARK.md) for the upstream trademark and branding policy.
