English | [简体中文](README.zh-CN.md)

# Paseo Watch

A standalone, self-hosted Apple Watch client for checking, following up with, and approving requests from your local Paseo coding agents.

## Screenshots

Agent list captured on the Apple Watch SE simulator. The chat preview uses sample data.

| Agent list | Agent chat |
| --- | --- |
| <img src="docs/screenshots/agents.png" width="208" alt="Agent list"> | <img src="docs/screenshots/chat.png" width="208" alt="Agent chat"> |

## Features

- Watch-only app (`WKWatchOnly`) for watchOS 10 or later.
- A live agent list with status indicators and a green unread dot when an agent finishes.
- Start agents, dictate prompts and follow-ups, or send **继续** (Continue) and **commit** with one tap.
- Read replies with native Markdown rendering. Swipe left to archive an agent.
- Review permission requests from the list or chat and tap **Allow** or **Deny**.
- Launch Paseo from circular, corner, inline, and rectangular WidgetKit complications. The rectangular widget also works in Smart Stack.
- Load chat history on demand and open recent chats from memory. ETag/304 responses skip unchanged data, and polling pauses when the always-on display dims.
- Local Node.js 22 gateway with zero npm dependencies.

## Architecture

```text
Apple Watch -- HTTPS + Bearer token --> Public HTTPS tunnel
                                              |
                                     HTTP 127.0.0.1:6789
                                              |
                                        Node.js Gateway
                                              |
                                  WebSocket 127.0.0.1:6767
                                              |
                                          Paseo daemon
```

### Why a local gateway is required

Paseo's daemon uses WebSocket. On a physical Apple Watch, watchOS blocks ordinary apps from using `URLSessionWebSocketTask` outside specific supported use cases, so Paseo Watch cannot connect directly to the daemon. The local gateway runs on the same host as Paseo. It accepts standard HTTPS requests from the watch through the tunnel and talks to the daemon over a local WebSocket. This setup needs no changes to the main Paseo repository. [Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)

## Quick Start

1. **Start the gateway on the host.** Keep the Paseo daemon running on port 6767. With Node.js 22 installed, run this from the Paseo Watch repository:

   ```sh
   install -d -m 700 "$HOME/.paseo"
   (umask 077; set -C; openssl rand -hex 32 > "$HOME/.paseo/watch-gateway-token")
   export PASEO_GATEWAY_TOKEN="$(cat "$HOME/.paseo/watch-gateway-token")"
   node Gateway/server.mjs
   ```

   Generate the token file once and reuse it on later starts. The gateway listens on `127.0.0.1:6789` and reads `~/.paseo/local-credential` for daemon authentication unless `PASEO_DAEMON_PASSWORD` is set. Override the daemon URL with `PASEO_DAEMON_URL`, or the listener with `PASEO_GATEWAY_HOST` and `PASEO_GATEWAY_PORT`.

2. **Publish the gateway over HTTPS.** Run `tailscale funnel 6789` and copy the HTTPS URL it prints. With Cloudflare Tunnel, create a published application route to `http://127.0.0.1:6789` and use its public HTTPS hostname. The watch needs a direct HTTPS URL that accepts the gateway Bearer token. [Tailscale Funnel](https://tailscale.com/docs/reference/tailscale-cli/funnel) · [Cloudflare Tunnel](https://developers.cloudflare.com/tunnel/get-started/)

3. **Run the app once on your watch.** Open `PaseoWatch.xcodeproj` and select your own signing team for both `PaseoWatch` and `PaseoWatchWidget`. If Xcode requires new bundle IDs, use a unique app ID and append `.widget` for the extension. Duplicate the `PaseoWatch` scheme as **PaseoWatch Local** and leave **Shared** unchecked. In **Edit Scheme → Run → Arguments → Environment Variables**, set `PASEO_WATCH_GATEWAY_URL` to the public HTTPS URL and `PASEO_WATCH_GATEWAY_TOKEN` to the contents of the token file. Select your physical watch and run. Once you see **HTTPS · Online**, you can launch Paseo directly from the watch. The app saves valid settings in the watch Keychain. On a compatible watch face, edit a complication slot and select **Paseo**.

## Optional: Auto-start Gateway on macOS (`launchd`)

Save the following as `~/Library/LaunchAgents/org.paseowatch.gateway.plist`. Replace `<your-user>`, the checkout path, and the Node binary path with your own values. Find the binary path with `command -v node`. The job reads the existing token file and starts at login.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.paseowatch.gateway</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>-c</string>
        <string>token=$(cat "$HOME/.paseo/watch-gateway-token") || exit 1
export PASEO_GATEWAY_TOKEN="$token"
exec "/path/to/node" "/Users/&lt;your-user&gt;/path/to/paseo-watch/Gateway/server.mjs"</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
```

```sh
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.paseowatch.gateway.plist"
```

The Paseo daemon and HTTPS tunnel must also be running. If the token file is missing, create it before loading the job.

## Security & Development

- The gateway requires a Bearer token of at least 16 characters and compares token digests in constant time. Use the randomly generated token from the quick start. Anyone with it can read agent data and submit actions.
- Responses use `Cache-Control: no-store`. The watch client rejects redirects, so use the final HTTPS URL. Keep port 6767 private and publish only the gateway.
- Keep the token file and local Xcode scheme out of Git. Run the gateway and Swift tests from the repository root:

  ```sh
  node --test Gateway/server.test.mjs
  swift test --package-path Packages/PaseoWatchCore
  ```

## License

Paseo Watch is an unofficial community client maintained separately from Paseo. The original code in this repository is released under the [MIT License](LICENSE). Third-party assets retain their own terms.
