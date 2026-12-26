# HA Media Keys for macOS

Native macOS background app that connects Home Assistant `media_player` entities directly to macOS `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` using only built-in Home Assistant WebSocket APIs (no custom Home Assistant integration required).

Unlike the browser Media Session API in Chromium, closing the laptop lid does not trigger a synthetic `pause` command on your TV.

## Architecture

Only one app appears in `/Applications` (`HA Media Keys.app`), containing an embedded helper app (`Contents/Helpers/HA Media Keys Helper.app`) registered as an `SMAppService.agent` LaunchAgent (`Contents/Library/LaunchAgents/io.github.benrafshoon.ha-media-keys.helper.plist`):

- **Opening `/Applications/HA Media Keys.app`** (from Finder, Spotlight, or Option-clicking the Now Playing entry) opens the **Settings** window and connects to the background helper over Mach XPC (`NSXPCConnection`). Closing the Settings window exits the Settings UI while leaving the helper running invisibly in the background.
- **Clicking the Now Playing entry** in macOS Control Center / Menu Bar activates the embedded helper, which opens your configured **Now Playing Click URL** (any fully qualified URI such as `web+homeassistant://dashboard-tv`, `homeassistant://navigate/dashboard-tv`, or `https://…`, or a relative path resolved against your Home Assistant URL). To open `web+homeassistant://` links directly in an installed Home Assistant Chrome/Edge PWA, see [ha-pwa-links](https://github.com/benrafshoon/ha-pwa-links).
- Only `HAMediaKeysHelper` reads and writes the macOS Keychain token; Settings communicates with the helper over same-user Mach XPC.

## Prerequisites

- macOS 13 or later
- Xcode Command Line Tools (`xcode-select --install`, Swift 6.0+)

## Build, sign, and install

```bash
./build-app.sh --install
```

`build-app.sh` signs both the embedded helper and main bundle with a Code Signing certificate named `HA Media Keys Local` if present in your login Keychain (or specify `SIGN_IDENTITY="..."`). If no certificate is present, it falls back to ad-hoc signing (`-`). Creating a local self-signed Code Signing certificate in Keychain Access named `HA Media Keys Local` avoids repeated Keychain prompts across rebuilds.

When `--install` is passed, the script refreshes the embedded `SMAppService.agent` registration (`--refresh-agent`) so `launchd` updates its Launch Constraint for the rebuilt binary.

## Configuration

1. Open `/Applications/HA Media Keys.app`.
2. Enter your Home Assistant URL, Long-Lived Access Token (from Home Assistant → **Profile → Security**), and optional **Now Playing Click URL**.
3. Click **Save & Connect** to authenticate and load your `media_player` entities from Home Assistant.
4. Use **Add Player** to select the players to control, choose what the Rewind / Fast-Forward media keys (F7 / F9) do (`Seek`, `Track Skip`, or `FF / Rewind`), configure whether Bluetooth headphone controls and AirPods automatic ear detection are ignored, and click **Save & Connect**.
5. Background execution at login is managed by macOS under **System Settings → General → Login Items & Extensions → Allow in the Background**.
