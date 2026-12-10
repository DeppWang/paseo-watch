# Paseo Watch

Paseo Watch connects directly to Paseo Relay. Use it to read recent agent messages, send follow-ups, stop running agents, and respond to permissions. The iPhone companion saves and syncs pairing links. Both apps store the link in their own device Keychain.

Open `PaseoWatch.xcodeproj` in Xcode. The project needs no generator or external Swift dependencies. The minimum versions are watchOS 10 and iOS 17.

## Pair from iPhone

Paste a `relay://` link or an HTTPS link with `#connect=` into the companion. Check the server ID and endpoint, then tap **Save and sync to Apple Watch**. Open Paseo on your paired watch to connect. If sync was unavailable, open the companion and tap **Sync saved host**.

## Connect a watch simulator to the Mac mini Relay

1. With the Paseo daemon and Relay active for your Mac mini host, copy that host's protected Relay pairing link. Keep the link private because it may contain a password.
2. Open PaseoWatch.xcodeproj in Xcode. In **Product → Scheme → Manage Schemes**, duplicate **PaseoWatch** and leave **Shared** unchecked for the copy. Select the copy and pick an Apple Watch simulator.
3. Choose **Product → Scheme → Edit Scheme → Run → Arguments**. Under **Environment Variables**, add and enable `PASEO_WATCH_RELAY_URI`. Paste the full `relay://` or HTTPS pairing link as the value.
4. Run the app. The watch uses the environment value for this run and connects directly. Look for **Online** and the Mac mini's agent list. Remove the variable to return to the link saved in Keychain.

## Build and test

```sh
swift test --package-path Packages/PaseoWatchCore
xcodebuild -project PaseoWatch.xcodeproj -scheme PaseoWatch -destination 'generic/platform=watchOS Simulator' -derivedDataPath DerivedData/watch CODE_SIGNING_ALLOWED=NO build
xcodebuild -project PaseoWatch.xcodeproj -target PaseoWatchCompanion -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
```
