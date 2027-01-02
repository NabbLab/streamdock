# M18 Phase 2 development candidate

## Bottom buttons and RGB feasibility

The native editor shows three round controls below the LCD grid, with **Left / Center / Right** above and the assigned action below (IDs `0x25`, `0x30`, `0x31`, positions 15–17). Selecting an unassigned button preserves **Previous / First / Next**. Choose an action in the inspector to override it on this page. **No Action** explicitly disables paging. **Restore Default** removes the binding. These buttons have no face controls, drag and drop or press flash. Physical access checks still apply.

**Device lighting** covers all 24 elements across pages. Both lighting and button edits use Save and Discard Changes. Omit `settings.lighting` or use `unchanged` to send no LED reports, including during sleep. This leaves the current color in place. Choose **Off** (`lighting: 'off'`) for black or **Solid** for a picker color (`lighting: '#102030'`, exactly six ASCII hex digits after the hash). An unsupported lighting value leaves the LEDs unchanged without discarding the rest of the layout.

**LED brightness** controls all RGB LEDs separately from LCD brightness. For Solid or Device Default, the slider shows the saved value or 100% when no valid setting exists; StreamDock does not read the device’s current brightness. Adjusting the slider and saving stores `settings.led_brightness` from 0 to 100. Awake save, connect, and wake apply the saved value or the 100% fallback. Off and unconfigured lighting don’t send brightness commands or erase the saved percentage. Zero keeps the LEDs dark even after a color change; raise the slider to restore visibility.

The native runtime sends brightness after applying the lighting mode. The vendor macOS transport uses `CRT\0\0LBLIG` immediately followed by one percentage byte, padded to 1024 bytes excluding the report ID. LED brightness was confirmed on the trial M18.

Save while awake, connection and wake apply the saved color. Sleep and reconnect while asleep blank managed lighting. Saves during sleep wait for wake. Page switches, diagnostics and preview send no lighting reports. Optional write failures are logged separately from display recovery. The runtime tests verify that a nondefault saved percentage is sent after setting the color on connection in both editor and trial modes, before any edit. Successful HID writes do not confirm the brightness the firmware actually applied. When connecting from the built-in effect, the M18 was observed to apply the saved color but stay bright. The runtime now sends one additional brightness-only report after 250 ms on a managed M18 connection; it does not resend the color, change the saved setting, or continue retrying. Save, sleep, or disconnect cancels a pending report. Physical verification of the follow-up write is separate from the runtime tests.

[OpenDeck M18 at `ccf9bb8`](https://github.com/ibanks42/opendeck-m18/tree/ccf9bb8eb5bd330b49b4ccef71291235a661cac1) lists the same `5548:1000` target and supports 24 RGB elements, 22 on the perimeter and two between the bottom buttons. Its pinned [mirajazz 0.16.2](https://docs.rs/crate/mirajazz/0.16.2/source/src/device.rs) uses a regular protocol-3 output report: `CRT\0\0` + `SETLB` + 24 RGB triplets in device order, padded to 1024 bytes excluding report ID. The existing macOS HID writer already handles this report convention. These are wire-format observations, not a dependency adoption or firmware test.
Off, Solid, and Device Default were confirmed on the trial M18. **Device Default** (`lighting: 'default'`) sends the vendor’s RGB-only reset, `CRT\0\0DELED`, to restore the firmware effect. This was traced statically to `Transport::resetLedColor` in the [pinned vendor ARM64 SDK transport](https://github.com/MiraboxSpace/StreamDock-Device-SDK/blob/c0555b7783d010997b762a1c6f1489943476c8ed/CPP-SDK/src/Transport/TransportDLL/libtransport_arm64.dylib); the library is not executed or linked. Layouts without a lighting mode (including older `unchanged` layouts) show **Not Set** and send no reports until a mode is saved. Sleep/wake remains to be verified on hardware. LED zones are not exposed yet. Verify LED positions with dim single-element colors before naming zones.

## Initial local-only trial

Local trial mode is a development-only Debug workflow, not a supported install path. It requires an explicitly opted-in launch and a validated workspace fixture. Use the synthetic example below for development; an operator's live launch and recovery paths do not belong in the source repo.

```yaml
m18LocalTrialV1:
  pages:
    - name: Home
      keys: []
```

Place optional `settings` alongside `pages` inside `m18LocalTrialV1`. Save rechecks the path and existing document, preserves the wrapper and requires at least one page. The app rejects relative paths, TOML, standard app and legacy layout locations, unsupported actions, and conflicts with hardware diagnostic or UI testing mode. The Debug sample preview always wins. Trial mode needs no live flag and never falls back to legacy startup, even on failure.

**Anyone with physical access can press keys while the screen is locked.** CoreGraphics must explicitly report Boolean true for both on-console and login-done at startup, Save, press receipt and dispatch, and immediately before listing or running Shortcuts. The trial ignores the lock field and `allowWhenLocked`. It makes no determination that the screen is unlocked. Per-key restrictions are deferred.

The trial supports volume up/down, mute, local page navigation (including built-in buttons), deck sleep/wake, No Action and locally selected Apple Shortcuts. Direct app launches, commands, inline scripts, script files and caffeinate are excluded. **Shortcuts themselves can run scripts, launch apps, use the network and change after selection.** Review what each one does before binding it.

The trial loads the Shortcut list in the background at startup if the saved layout has a restored Shortcut binding. Opening a **Run Shortcut** editor loads the list if it isn't cached. Use **Refresh Shortcuts** after making changes in Apple Shortcuts. Select a unique entry and Save; loading, editing and saving never run an action. Physical presses use the last saved layout. Presses during loading or another Shortcut run are dropped, not queued. Run output is discarded. The trial skips legacy import and cleanup, shell setup, environment files, secrets, Python integration, control listeners, legacy Settings and inspector execution.

### Editing behavior

Right-click or Control-click a page in the sidebar and choose **Rename Page…** or **Delete Page…**. Return confirms a rename and Escape cancels. Names are trimmed, must be unique ignoring case and cannot be blank or use prev, next or first. Rename preserves the page ID and updates matching Switch Page actions across the draft, including bottom buttons. Delete asks for confirmation and is unavailable for the last page. Neither change applies to the dock until Save; Discard Changes restores the saved pages.

The header shows **Connected** for a healthy awake deck and reports sleep, disconnection and failures separately. **Unsaved changes** enables **Save** (⌘S) and **Discard Changes** in the trial. Save applies the layout. A failed save leaves the draft available for retry. Discard restores the startup or last successfully saved layout, including local Shortcut selections, entirely in memory. It clears invalid selections and leaves the file, preferences and deck untouched. **No unsaved changes** means the editor matches that checkpoint.

**Button press indicator** applies to every page. It defaults to off when `settings.press_flash` is absent. Save applies the toggle and Discard Changes restores the saved value. A green border for about 200 ms acknowledges an accepted physical press on a configured LCD key, regardless of action success. Repeated presses restart that key’s timer. Page navigation and sleep take effect immediately without flashing. Page changes, layout updates, disconnects and sleep cancel pending flashes.

Use **Fan** for a ceiling fan and **Bulb** for its light. Key labels wrap automatically to up to two lines in the editor and on the LCD. If the label still doesn't fit, the second line ends in an ellipsis. The label field remains single-line; no manual line breaks or layout migration are needed.

The picker, editor and generated LCD faces share icon names. A Shortcut with no icon uses stacked squares. On the LCD, native mute overrides custom artwork with `speaker.wave.2` for unmuted output or `speaker.slash` for muted output. With an empty label or the default **Mute** label, the LCD shows **Mute** when unmuted and **Unmute** when muted. Other labels and the editor stay unchanged. Failed readback shows an amber question mark and falls back to **Mute** for the default label. Readback refreshes on deck mute presses and page renders; external mute changes are not continuously monitored. Flash restoration reuses the latest readback. The persistent green border and dot identify other active actions.

## Launch at Login and rollback

Closing the editor leaves the menu bar and runtime running with the last saved layout. Use **Open Editor** to return or **Quit** to stop the runtime. Quit leaves the login choice intact.

**Launch at Login** defaults off. In the manually started trial, review the lock-screen warning in the menu before enabling it. Anyone with physical access can trigger saved actions while locked. This registers the main app via `SMAppService.mainApp` without a helper. A missing registration can be attempted from the toggle; macOS still decides whether to accept it. If approval is required, use **Open Login Items** and check the status again. The trial does not adopt or remove another app's registration.

Automatic startup requires the saved consent for this exact Debug bundle and layout path and current macOS status **Enabled**. Preview, UI test, diagnostic, live, manual trial and configuration environment variables take precedence even when empty. The same console and fixture validation applies. A missing or rejected layout leaves a stopped status in the menu. Repair it and relaunch. There is no legacy live fallback.

Trial Launch at Login requires macOS 15 or later, where automatic startup can suppress opening or restoring the editor. **Finder launches without mode variables also start in the background** while opted in. macOS 14 retains manual trial startup.

For rollback, turn off **Launch at Login** in the original bundle before moving or deleting it. This clears consent and unregisters the item, including pending approval. If removal fails, use **Retry Removal** and verify the entry in System Settings → General → Login Items. If the original bundle is unavailable, disable or remove its entry there. Turning it off only in macOS can leave saved consent. Reopen the original manual trial to clear it. Quit from the menu to stop the current runtime.

## Legacy live key configuration

- **System Volume Control** uses Core Audio on the default output. Supported values are `mute`, `volumeUp` and `volumeDown`. Mute indication uses readback on press and redraw. Only physical native audio actions can opt into locked operation via `allowWhenLocked`, off by default.
- Old native `light` and `fan` layouts decode to No Action. The HTTP relay is removed. Child processes still filter inherited legacy credential variables and the live opt-in flag. Direct Home Assistant integration remains a separately scoped future feature: select entities or scenes, show confirmed state on key faces, and keep credentials outside shared layouts.
- **Run Shortcut** has an explicit Refresh Shortcuts button. In a confirmed unlocked session it requests `/usr/bin/shortcuts list --show-identifiers`. The parser expects the public example format `Display name (UUID)`. Invalid rows or repeated identifiers invalidate the list. Duplicate display names are unavailable. The inspector shows empty, failed and missing selections. Refresh after changes in Shortcuts.
- Select by display name and save to apply to the live runtime. YAML stores `trigger: {type: shortcut}` and a random key-level `shortcutToken`. Live Save replaces the local UserDefaults mapping for this layout path after the file write succeeds. Live startup matches token, page ID, key ID and position. Injected names and identifiers are ignored. Unknown tokens, moved files and other Macs require local selection. Refresh explicitly after restart before pressing. File and preferences writes are separate, so interruption can leave a selection unbound. A renamed shortcut with the same UUID remains selected after refresh if its name is unique.

## Legacy live execution boundary

The physical handler checks session state at receipt and dispatch. Run Shortcut also requires an unlocked sample immediately before spawning. Neither locked opt-in nor inspector, IPC or web presses can invoke this trigger. The Phase 1 diagnostic remains isolated.

The adapter checks the last explicit refresh and invokes [Apple’s Shortcuts CLI](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac) directly with `run` and the canonical UUID. No shell, URL, name fallback, automatic listing or retry. The environment contains only a fixed system PATH. Standard input is null. Run output and errors are discarded. Listing output stays in memory with a 4 MiB cap. Busy presses are dropped. After launch the collector polls for up to 30 seconds. On timeout it sends SIGKILL to the launched CLI PID if still running and returns without waiting. This does not cancel work already handed to Shortcuts. Shortcuts can change after selection, prompt, run scripts or control other apps. Session checks and OS launch are not atomic.

## Development verification

For a synthetic picker walkthrough, quit any open StreamDock instance and open the local Debug app with `open -a /absolute/path/to/StreamDock.app --env STREAMDOCK_SHORTCUT_PREVIEW=1`. Choose **Load Sample Shortcuts**, select a sample, and use **Simulate Press**. Do not combine developer mode flags; ambiguous startup options are refused. Preview uses the real picker with an in-memory catalog and does not use USB, call Apple Shortcuts, execute actions, or save app configuration. Closing and reopening resets the sample selection.

Use synthetic listings and mock launches only. With full Xcode selected, the parent can build Debug without launching and run the suite excluding the two process-starting caffeinate tests.

```sh
swift test --package-path macos --skip 'ActionExecutorTests.testCaffeinateActionCanBeCancelled|ActionExecutorTests.testCleanupStopsOnlyRecordedCaffeinateProcess'
```

Legacy live startup requires explicit opt-in and confirmed unlocked state before acquiring HID or starting services. Console/login properties alone do not establish whether the screen is unlocked. A missing or malformed lock signal remains unknown and does not permit dispatch. Test session classification separately from device connectivity.

## Manual device profiles in Swift

Choose **Device Model** in the live or local trial editor. The sole built-in choice is **VSD Inside M18** (`settings.device_model: vsd-inside-m18`). Save applies the draft. Discard restores the previous selection. Missing legacy fields select M18. An unknown string stays in the file and disables HID until a supported model is saved. Keys and lighting settings remain in the layout even when hidden. Positions 0–14 are LCD keys and 15–17 retain the bottom-button behavior described above. Phone controls use the saved LCD positions only.

The Python runner remains an independent M18 subset. It does not implement Swift model selection, its fail-closed behavior, or the profile capability checks. Avoid running it alongside the native driver.

### Adding a verified profile

1. Record evidence for the exact collection and packet family. Swift currently requires exactly one match for VID, PID and primary usage page. Missing properties, mismatches and multiple matches prevent initialization. Resolve shared IDs with documented distinguishing fields before enabling another target.
2. Define immutable data in `DeviceProfile.swift` with a stable ID, LCD columns, square JPEG size, ordered input key IDs and output slots, screenless controls and optional navigation defaults. Specify the RGB element count (zero disables color), effect reset and LED brightness separately. Keep wire framing in the family codec.
3. Test exact packets, report mapping, saved layouts, unsupported features and transitions with a fake driver before adding a catalog entry. The session resolves the saved model before creating a driver. A second profile sharing this family can use the same driver only if its wire behavior is verified; a different protocol needs its own driver. Keep phone authorization and hardware-only actions unchanged.

### Read-only discovery plan

Inventory documented VID/PID, usage page and usage, interface, report IDs and sizes, and firmware version where available without writes. Never probe by sending commands or log serial numbers. A unique verified descriptor set could support a high-confidence suggestion. Treat shared IDs, missing fields and ambiguous matches as low confidence and require manual confirmation. Keep output disabled until the selected collection is unique and verified. No automatic detection runs today.
