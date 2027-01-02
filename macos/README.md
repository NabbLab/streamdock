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

**Connect with locked controls…** asks for consent for one connection and
shows a warning while enabled. Anyone at the deck can navigate pages, sleep or
wake the deck and adjust volume or mute, including while locked or when lock
information is unavailable. All connection policies require affirmative Boolean console
and login fields. The runtime polls access and checks at receipt and dispatch.
Disconnect, removal, model changes, Mac sleep, quit or loss of required session
evidence end access. Reconnect explicitly and confirm again for locked use.
Consent is never saved.

Neither option runs Shortcuts. To assign one, choose **Run Shortcut** in
the inspector, click **Refresh Shortcuts** in a confirmed local console login,
select a unique entry and save. Refresh manually after each launch. Missing
or ambiguous entries are unavailable. Save keeps an opaque token in YAML
and the selected UUID in local UserDefaults, scoped to the layout and key.
Copied YAML alone cannot bind a Shortcut. On another Mac select it locally.

**Connect with locked controls and Shortcuts…** adds physical Shortcut
execution to locked controls for this connection only. Anyone at the dock
can run assigned Shortcuts even while locked or when lock status is unknown.
Shortcuts can run scripts, launch apps, access the network and change after
selection. Review them before consenting. Disconnect prevents new launches
but cannot undo work already started.

Refresh only lists entries. The physical handler checks the saved selection
against the current catalog and rechecks connection and console access
immediately before launching `/usr/bin/shortcuts run <UUID>`. Busy presses
are dropped. There is no inspector run, direct command execution,
secrets, shell setup, control socket or phone server.
This is experimental and has not been validated on hardware for this workflow.

### Deck settings

**Lighting Settings…** in the editor opens **Settings → Deck**. **LCD brightness** controls the button displays. **Perimeter Lighting** controls the M18’s effect, color and LED brightness independently. Both use the same layout draft; **Save Configuration** applies the changes to the saved layout.

The LCD value is a configured target (80% if unset), not hardware readback.
If the LCD report is rejected during an editor save, StreamDock shows a warning
and still attempts the layout redraw. A genuine disconnect or a failure of a
required transport write still ends the editor connection.

### Launch at login

On macOS 15+, after saving a supported layout in a standard copy installed in Applications (system-wide or personal), open **Settings → Startup → Launch at Login**. This is off by default. If macOS asks for approval, use **Open Login Items**. With both app consent and macOS approval, launch in the confirmed local console starts in the menu bar and requests a built-ins-only connection. Anyone at the deck can use those controls even while the Mac is locked. Shortcuts, commands and LAN control never start this way. To use Shortcuts, disconnect and explicitly choose the separate Shortcut connection option.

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
