# AGENTS.md

Guidelines for AI coding agents working in `paseo-watch`.

## Repository map

- `Apps/PaseoWatch/` — Standalone watchOS 10+ SwiftUI app (`WKWatchOnly`)
- `Apps/PaseoWatchWidget/` — watchOS WidgetKit complications extension
- `Packages/PaseoWatchCore/` — Shared Swift package (gateway HTTP client, models, state store, Markdown/timeline projection, XCTest suite)
- `Gateway/` — Zero-dependency Node 22 local HTTPS gateway (`server.mjs`, `unix-websocket.mjs`, `server.test.mjs`)

## Verification

Run the relevant checks after every change:

```sh
node --test Gateway/server.test.mjs
swift test --package-path Packages/PaseoWatchCore
```

When changing watchOS targets or `PaseoWatch.xcodeproj/project.pbxproj`, verify both `PaseoWatch` and `PaseoWatchWidget` build for watchOS Simulator (`arm64`) and device SDK (`arm64_32`) with `CODE_SIGNING_ALLOWED=NO`.

## Public repository hygiene (strict)

This repository is **public**. Never stage or commit:

- Local Xcode scheme overrides containing real gateway URLs, tokens, or passwords (especially `PaseoWatch.xcodeproj/xcshareddata/xcschemes/PaseoWatch.xcscheme`). Keep local environment variables in an unshared scheme (e.g., `PaseoWatch Local`).
- Personal Apple `DEVELOPMENT_TEAM` signing IDs in `PaseoWatch.xcodeproj/project.pbxproj`.
- Personal absolute paths, real Paseo `serverId` values, private Tailscale/tunnel hostnames, `xcuserdata`, or build outputs.

## Default commit and host sync workflow

When asked to commit changes in `paseo-watch`:

1. Verify `git status` and `git diff` against the public repository hygiene rules above.
2. Commit and push `origin main` normally (never force push).
3. **Default sync to the Mac mini gateway host**: after pushing, automatically run `git pull --ff-only` on the Mac mini checkout so both machines stay aligned.
4. If any file under `Gateway/` changed, run `node --test Gateway/server.test.mjs` on the Mac mini and restart the LaunchAgent (`launchctl kickstart -k gui/$(id -u)/sh.paseo.watch-gateway`).
