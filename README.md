# Connect Android

> **Connect Android is now part of [TailOps](https://github.com/StoneHub/tailops-monitor).** Pairing, connecting, starred phones, the coding-agent MCP mode, and the phone app's widget, tile and Stay connected all moved there. This repository gets no more updates; its releases stay available. TailOps for Mac has no download that opens on other people's Macs yet, so build it from source or keep the last Connect Android release. On the phone, install TailOps, allow phone controls, then uninstall Connect Android: they are separate apps, so nothing carries over by itself.

An on-demand macOS utility for Android wireless debugging. Open the app from your Desktop, scan a QR code if pairing is needed, and close the window after connection. No menu-bar item, login item, or persistent app helper.

## Why I built it

I wanted to debug my app. I ended up debugging the connection.

I got tired of fighting wireless debugging setup in Android Studio, so I built a small Mac app for the connection step. **Less pairing. More building.**

### Watch the video

[![Connect Android video — click to watch the 35-second promo](docs/media/connect-android-teaser.gif)](https://youtu.be/jyxFQRuv46U)

**[Watch on YouTube](https://youtu.be/jyxFQRuv46U)** · [Download the video (MP4)](https://raw.githubusercontent.com/StoneHub/connect-android/main/docs/media/connect-android-teaser.mp4) · [Download the app](https://github.com/StoneHub/connect-android/releases/latest)

Once connected, use ADB from your terminal, or let a coding agent drive the phone through the app's own [MCP mode](#use-from-a-coding-agent-mcp). See the [video and walkthrough materials](docs/promotion.md) for the planned real-device demonstration.

Requires macOS 14 or newer, Android 11 or newer with Wireless debugging enabled, and Android SDK platform-tools (`adb`) installed on the Mac. Both devices must be on the same local network. This app does not bundle platform-tools or upload pairing credentials.

## Use

1. Open **Connect Android** to see connected and discovered Android devices (Wi-Fi mDNS and your own online Tailscale Android peers).
2. Click **Connect** or **Disconnect** on any wireless device, and star (`★`) a device if you want it to auto-connect on launch.
3. Click **Pair with QR** anytime to pair a new phone via **Developer options → Wireless debugging → Pair device with QR code**.
4. Close the window when done; ADB retains all active connections.

If macOS requests Local Network access, allow it. Network isolation or blocked multicast can prevent discovery. Details contains a bounded local diagnostic log (pairing passwords are excluded, and unusable transports include plain reasons) and **Choose ADB…** to pick an SDK installed elsewhere.

### Wait for a connection from automation

Give each invocation a fresh result path in an existing private directory. Quit an already-open Connect Android window before launching with arguments.

```sh
result_dir=$(mktemp -d)
open -a 'Connect Android' --args --result-file "$result_dir/result.json"
```

Read the JSON file until its `state` is `ready`, `failed`, or `cancelled`, with a caller-side timeout. The app atomically replaces the owner-only file, starting with `pending`. A `ready` result includes the `device` model and the `serial` to pass to `adb -s` after a successful device shell check. A `failed` result can include a `message`. Treat a missing file, a still-pending result when the app exits, or a timeout as an incomplete attempt. Delete the result directory when finished.

If automation already uses a separate local ADB server, pass its socket to the app with `open --env ADB_SERVER_SOCKET=tcp:localhost:5038` alongside the launch arguments. Use that same server for subsequent `adb` commands.

### Check the connection from a script

```sh
'/Applications/Connect Android.app/Contents/MacOS/Connect Android' --status
```

Prints one JSON object and exits without opening a window. `ready` is true when at least one device answered a shell command. Each entry in `devices` has its `serial`, ADB `state`, `transport` (`wifi`, `usb`, or `emulator`), `usable`, and either the `model` or the `reason` it cannot be used. Exit status is `0` when ready, `1` when no device is usable, `2` when ADB could not be run. It never pairs and never restarts the ADB server.

### Use from a coding agent (MCP)

`--mcp` speaks the Model Context Protocol over stdin and stdout. The agent starts the process, and the process exits when the agent closes the pipe: nothing is installed, nothing listens on a port, and nothing keeps running afterwards.

```sh
claude mcp add --scope user connect-android -- '/Applications/Connect Android.app/Contents/MacOS/Connect Android' --mcp
```

| Tool | What it does |
| --- | --- |
| `status` | The same report as `--status`. |
| `connect` | Reuses a device that already answers; otherwise tries advertised paired phones (starred and known devices first); otherwise opens the Connect Android window for selection, Tailscale reconnect, or QR pairing and waits for its result. Accepts an `endpoint` (`host:port` from the Wireless debugging screen). |
| `adb` | Runs one adb command against the device and returns its output. Refuses `kill-server`, `pair`, `disconnect`, `tcpip`, `usb`, `reconnect`, and interactive `shell`. |
| `install` | Installs or updates an APK from a path on the Mac. |
| `screenshot` | Returns the screen as an image. On a phone with two displays it captures the one that is on. |

With one usable device (including one phone listed under two serials), the tools need no `serial`. Every command has a time limit. If the phone is on the network but ADB reports “No route to host”, `connect` says so: macOS returns that when the app that started the ADB server lacks Local Network permission.

## Phone app

The `android/` folder holds the Connect Android phone app (Android 11+). It adds:

- A home-screen widget that **reconnects in one tap**: off, a short wait, on, then it shows the address once the phone really accepts connections. Its power button turns wireless debugging off.
- A **Wireless ADB** Quick Settings tile that turns wireless debugging on or off and shows the current port.
- **Stay connected**: brings wireless debugging back after Wi-Fi changes and after a restart. See below.
- **Keep computer approvals from expiring**: stops Android from forgetting this Mac after 7 days of disuse, which otherwise forces a new QR scan.

### Why a phone that says "on" can refuse to connect

Android starts its debugging service (`adbd`) only when the wireless debugging switch changes from off to on. On Android 17 the switch stays on when Wi-Fi drops, so if the service stops, the phone still says "on" while every computer gets "connection refused". Turning the switch off and on is what starts it again. The widget does that in one tap. Its label comes from the last check, so it can still say **Ready to connect** just after the service stops; once a check finds nothing listening, it says **Not answering**.

With **Stay connected** on, Android runs a short check about every 15 minutes while the phone is on Wi-Fi, and reconnects only if nothing answers on the phone's own port. A check that came due while Wi-Fi was away runs after Wi-Fi returns. Android can delay these checks while the phone sits idle. On versions that turn the switch off when Wi-Fi drops, a one-shot network callback turns it back on instead. Turning debugging off by hand is respected.

Toggling wireless debugging needs `WRITE_SECURE_SETTINGS`, which only adb can grant. When the phone app is installed and not yet allowed, the Mac app shows **Allow Phone Controls** after connecting; one click runs the grant over the existing connection. The grant survives app updates and is removed on uninstall. You can also run it yourself:

```sh
adb shell pm grant com.monroestone.connectandroid android.permission.WRITE_SECURE_SETTINGS
```

Build and install the phone app:

```sh
cd android && ./gradlew installDebug
adb shell pm grant com.monroestone.connectandroid.dev android.permission.WRITE_SECURE_SETTINGS
```

A debug build installs as **Connect Android (test)**, beside the release. The Mac app's **Allow Phone Controls** button only covers the release, so grant the test build yourself. Use one app's Stay connected at a time.

| App | Widget | Quick Settings |
|---|---|---|
| <img src="docs/media/android-app-on.png" width="220"> | <img src="docs/media/android-widget-on.png" width="260"><br><img src="docs/media/android-widget-off.png" width="260"> | <img src="docs/media/android-tile-on.png" width="220"> |

## Connection policy

- List existing ADB devices alongside discovered LAN mDNS records and your own online Android tailnet peers (never shared devices).
- Never blindly auto-connect to unstarred LAN phones. Only devices you explicitly star (`★`) auto-connect on launch.
- Connect and disconnect devices independently; connecting over Tailscale uses a bounded TCP scan of your phone's tailnet IP to locate the current wireless debugging port.
- Preserve existing ADB transports. Refresh the server automatically only when none are listed.
- Generate fresh local pairing credentials; discover the exact service requested by the QR code without disturbing existing connections.
- Pair and connect through separate endpoints, then run a device command before reporting success.
- Bound discovery and subprocess work; closing the app cancels its work without stopping the ADB server.

Android documents the protocol in [Architecture of ADB Wifi](https://android.googlesource.com/platform/packages/modules/adb/+/HEAD/docs/dev/adb_wifi.md).

## Development

Use Xcode and XcodeGen. See `scripts/` for build/install commands.

Public releases are signed with a Developer ID certificate. Notarization status is stated in each release's notes.

Build and install locally (leaving the app closed):

```sh
python3 scripts/build-install.py --no-launch
```

Run isolated connection tests without touching a phone or the real ADB server:

```sh
mkdir -p .build
swiftc Sources/PairingEngine.swift Sources/AgentBridge.swift Tests/EngineTests.swift -parse-as-library -o .build/engine-tests
.build/engine-tests
```
