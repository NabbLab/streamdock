# StreamDock for macOS

The native macOS 14+ application is the primary StreamDock editor and runtime.
It is a SwiftUI application with a reusable `StreamDockCore` package containing
configuration migration, action execution, key rendering, and the IOHID driver.

The [workspace-local trial](../docs/m18-phase-2.md#launch-at-login-and-rollback) offers **Launch at Login** in the menu bar, off by default. Closing the editor keeps physical keys active even while locked. Use **Open Editor** to return or **Quit** to stop. When enabled on macOS 15+, Finder may also launch in the background. Turn login off before removing the trial.

## Open and run

1. Install the full Xcode application.
2. Open `StreamDock.xcodeproj`.
3. Select the `StreamDock` scheme and run it on **My Mac**.

The target intentionally enables the hardened runtime and disables App Sandbox.
Arbitrary user-authored Python and shell execution, user-selected scripts, and
direct HID access are core product features and are not compatible with a normal
Mac App Store sandbox.

By default, ordinary launch opens an offline editor. Save writes the layout to
`~/Library/Application Support/NabbLab StreamDock/editor.yaml`. It does not discover or import legacy layouts on launch. Release builds use a separate bundle identifier (`com.nabblab.StreamDock`) and reject developer mode overrides. Use a separate bundle location from any upstream install.

### Import a layout

With the editor disconnected and no unsaved changes, choose **Import Layout…** in the window toolbar. Select a `.yaml` or `.yml` file saved by the native editor or the older M18 trial, then review the device, pages and buttons before confirming. The import saves pages, button faces, built-in actions and lighting to the editor’s normal settings file; it leaves the selected file untouched. If an editor layout already exists, the app backs up the old YAML to a new `Layout Backup …` folder alongside `editor.yaml` before replacing it. The backup covers layout data, not local Shortcut bindings.

The editor remains offline. External images, direct app launches, scripts and commands are not carried over. Shortcut buttons retain their faces but must be reassigned using the local picker and saved again. Import does not enable locked controls, Shortcuts, remote control or launch at login.

### Connect the deck

Select a supported model, save any changes and choose **Connect**. The device uses
the last saved layout. **Connect** requires confirmed local console and login
to attach. Strict physical presses require affirmative unlock at receipt and
dispatch. If macOS does not report the undocumented lock field, the deck can
display the saved layout but strict presses remain paused. Missing information
never establishes unlock.

**Settings → Deck → Physical Deck Access** has two separate permissions,
both off by default. **Allow built-in controls while locked** lets anyone at
the deck navigate pages, sleep or wake the deck, and adjust volume or mute
when the Mac is locked or unlock cannot be confirmed. **Allow Shortcuts while
locked** separately lets anyone at the deck run locally assigned Shortcuts
under those conditions. Shortcuts are mutable and may run scripts, launch apps,
or access the network. Review them before confirming. Both permissions are
remembered for the app location and macOS account, outside the layout. Neither
can be enabled by import, an older trial layout, or enabling Startup.

Use the same **Connect / Disconnect** button regardless of permissions. Turn
off either permission in Settings to revoke it without disconnecting. Queued
presses from before the change are dropped; work already started cannot be
undone. Attachment and physical actions require evidence of a local console
login for the same account. Reconnect after removal, Mac sleep or loss of the
local session. With Shortcuts allowed but built-ins paused, a sleeping deck still
needs an authorized wake press before Shortcut buttons can run.

To assign a Shortcut, choose **Run Shortcut** in the inspector, click
**Refresh Shortcuts** in a confirmed local console login, select a unique entry
and save. An authorized connection can also load the list for saved local
assignments; presses are never replayed after loading. Save keeps an opaque
token in YAML and the selected UUID in local preferences, scoped to the layout
and key. Copied YAML cannot bind a Shortcut; select it locally on another Mac.

Refresh only lists entries. The physical handler checks the saved selection
against the current catalog and rechecks connection and console access
immediately before launching `/usr/bin/shortcuts run <UUID>`. Busy presses
are dropped. There is no inspector run, direct command execution,
secrets, shell setup, control socket or phone server.
This is experimental and has not been validated on hardware for this workflow.

### Deck settings

**Lighting Settings…** in the editor opens **Settings → Deck**. LCD and
perimeter lighting save automatically to the applied layout and preview on a
connected, awake deck. Rapid changes are coalesced. A sleeping deck picks up
the latest saved lighting on wake. Lighting updates do not save or discard
button drafts. **Save** and **Discard Changes** in the editor still control
button assignments and layout settings such as Screen Off.

The LCD value is a configured target (80% if unset), not hardware readback.
If the file changed externally or an atomic write fails, StreamDock reports
the error and keeps the previous setting and file. If the deck rejects an
optional lighting report, the saved setting remains and StreamDock shows a
warning. A genuine disconnect or a failure of a required transport write
still ends the editor connection.

### Launch at login

On macOS 15+, after saving a supported layout in a standard copy installed in Applications (system-wide or personal), open **Settings → Startup → Launch at Login**. This is off by default. If macOS asks for approval, use **Open Login Items**. With both app consent and macOS approval, launch in the confirmed local console starts in the menu bar and requests a connection using the saved layout. The separate Deck permissions determine what physical presses can do; Startup itself grants no locked actions. The app does not run a Shortcut just by launching or connecting, and never enables direct commands or LAN control in this mode.

Opening the app from Finder can also start in the menu bar while opted in. Use **Open Editor** in the menu bar to show the window. Turn off Launch at Login in StreamDock before moving or uninstalling the app; this revokes its consent before asking macOS to remove the login item. If a separate trial still owns the deck or has its own login item, keep only one controller active. Actual sign-in and USB behavior require a separate live validation.

### Legacy live configuration

Only explicitly enabled legacy live mode in a confirmed unlocked session
uses the following import path; it is not a supported first-run workflow.
In that mode, the app imports the first existing configuration it finds under
`~/.config/streamdock/`, then writes its versioned native configuration to:

```text
~/Library/Application Support/StreamDock/config.yaml
```

## Hardware paging buttons

The three screenless buttons under the screen (key ids `0x25`/`0x30`/`0x31`,
positions 15/16/17) are bound to paging by default: **left = previous page,
middle = first page, right = next page**. A key configured at one of those
positions overrides the built-in binding. In the M18 profile, the editor shows
the LCD grid and a separate row for the screenless controls.

## Phone controls (legacy live mode)

Open **Settings → Phone Controls**, enable the local web server, choose a port,
and save the configuration. Open the displayed URL from a phone on
the same Wi-Fi network. The responsive page mirrors the 15 deck buttons and
page tabs; it does not expose the editor, configuration, or secrets.

The server is disabled by default. It listens on the Mac's local network
interfaces when enabled, and a web press has the same power as a physical key,
including launching configured commands. Only enable it on a network you trust.

## Environment secrets (legacy live mode)

Keys, commands, and scripts frequently need tokens (`HA_TOKEN`, `OPENAI_API_KEY`,
…). Open **Secrets** from the editor toolbar (the key icon) or the menu-bar
item to manage them. Each secret is a `NAME`/`VALUE` pair that is injected into
the environment of every action the deck runs, so commands reference `$NAME`
instead of hardcoding the value.

Secrets are encrypted at rest with **AES-GCM**; the 256-bit key lives in the
login Keychain, and the ciphertext is written to
`~/Library/Application Support/StreamDock/secrets.dat` (never in the config
YAML). You can **import** an existing `.env` file into the store or **export**
the store back to a `.env`. At runtime, precedence is
login-shell environment → secrets → `env_file` → per-action environment, so a
per-key override always wins.

## Command-line verification

The core and SwiftUI executable can be compiled without launching the app:

```bash
swift build --target StreamDockApp
swift run StreamDockCoreChecks
```

The XCTest suite under `Tests/` is available when the project is built with a
full Xcode installation.

The editor keeps the device picker beside the page title and uses a compact lighting section so the M18 brightness slider fits at the default window size. Smaller windows can still scroll.

### M18 development candidate

See the [M18 developer notes](../docs/m18-phase-2.md) for the profile contract,
isolated test modes, and hardware validation limits.

System Volume Control supports `mute`, `volumeUp` and `volumeDown`. Mute uses default-output readback. In legacy live mode only, these native actions support per-key locked opt-in, off by default. Legacy native `light` and `fan` decode to No Action.

In legacy live mode, Run Shortcut requires a confirmed unlocked session and a physical press. Use Refresh Shortcuts in the inspector, select a unique name and save. Save keeps the UUID in local UserDefaults and only an opaque token in YAML. Refresh after restarting to enable saved selections. Other Macs require local selection. Duplicate names are unavailable until renamed and refreshed.
