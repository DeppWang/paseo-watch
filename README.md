# Paseo Watch

Paseo Watch shows recent agent messages and lets you send follow-ups, stop running agents, archive agents with a swipe, and respond to permissions. The standalone watch app connects through a Mac mini HTTPS gateway.

Open `PaseoWatch.xcodeproj` in Xcode. The project needs no generator or external Swift dependencies. The project has one app target and requires watchOS 10 or later.

## Connect a physical Apple Watch over HTTPS

The watch uses standard HTTPS to a small gateway on your Mac mini. The gateway connects to the local Paseo daemon over WebSocket.

1. On the Mac mini, keep the Paseo daemon running on port 6767. With Node.js 22 installed, open a terminal in this repo and run:

   ```sh
   export PASEO_GATEWAY_TOKEN="$(openssl rand -hex 32)"
   printf %s "$PASEO_GATEWAY_TOKEN" | pbcopy
   node Gateway/server.mjs
   ```

   Paste the token from your clipboard into the local Xcode scheme in step 3. The gateway listens on `127.0.0.1:6789`. It uses `PASEO_DAEMON_PASSWORD` when set, or reads `~/.paseo/local-credential`. You can override the daemon URL with `PASEO_DAEMON_URL` and the listener with `PASEO_GATEWAY_HOST` or `PASEO_GATEWAY_PORT`.

2. In another terminal on the Mac mini, run `tailscale funnel 6789` and copy the HTTPS URL it prints. Funnel exposes this URL to the internet. The gateway Bearer token grants access to agent data and actions, so share it only with your own watch. See the [Tailscale Funnel command](https://tailscale.com/docs/reference/tailscale-cli/funnel) for setup and how to stop it.

3. In Xcode, duplicate the **PaseoWatch** scheme and leave **Shared** unchecked. Go to **Edit Scheme → Run → Arguments → Environment Variables**. Set `PASEO_WATCH_GATEWAY_URL` to the Funnel URL and `PASEO_WATCH_GATEWAY_TOKEN` to the generated token. Keep both values out of tracked files.

4. Select your physical Apple Watch and run the app once. Look for **HTTPS · Online**. The app saves valid settings in the watch Keychain so it can reconnect when launched from the watch without Xcode. Leave the Mac mini daemon, gateway, and Funnel running while you use the watch.

Run the local gateway tests with `node --test Gateway/server.test.mjs`.

## Build and test

```sh
swift test --package-path Packages/PaseoWatchCore
xcodebuild -project PaseoWatch.xcodeproj -scheme PaseoWatch -destination 'generic/platform=watchOS Simulator' -derivedDataPath DerivedData/watch CODE_SIGNING_ALLOWED=NO build
```
