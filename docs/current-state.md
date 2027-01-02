# StreamDock contributor status

Start with [README](../README.md) and the [native architecture and build guide](../macos/README.md). Inspect the branch, working tree and recent Git history before continuing existing work; use a separate worktree for concurrent changes.

## Device support

- **VSD Inside M18** is the only listed and hardware-tested model. The editor saves **Device Model** with the layout. Legacy layouts default to M18; unknown saved model IDs are preserved but do not enable hardware access. **Connected** confirms initialization through the selected profile, not automatic model identification.
- A built-in Swift profile controls LCD geometry, input mapping, screenless controls and optional lighting. Shared actions and page editing stay independent of the hardware model. The [M18 developer notes](m18-phase-2.md#adding-a-verified-profile) describe how to add a verified profile. Python tooling has a separate, smaller feature set.
- A synthetic LCD-only profile tests different geometry and unsupported features. That is architecture coverage, not evidence of compatibility with another physical model. The device-profile refactor has been connection-smoke-tested on the M18; full physical regression, including sleep/wake, is separate.
- Standard manual Connect separates local console/login eligibility for attachment from strict physical press authorization. If the undocumented lock field is missing, the display can attach but strict presses remain paused. A mock driver verifies this distinction and reproduces a disconnect caused by a rejected LCD report on Save in the previous implementation. The editor now reports the rejected LCD write separately from required transport failures. No firmware acceptance of LCD 100% is implied.

## Planned work

- Validate standard **Settings → Startup → Launch at Login** on an authorized installed copy: registration/removal, actual sign-in, one controller on the M18, and independent Deck permission restoration and revocation. Confirm default-off and Shortcut-only states, missing unlock evidence, and no replay on revoke. Imported layouts and trial modes do not write the ordinary editor permissions.
- Validate physical LCD 99% and 100% during live preview, reconnect and wake, and verify perimeter changes on actual hardware. Synthetic checks cover the reports, coalescing, independent atomic lighting writes, and held/queued press boundaries; they do not establish firmware acceptance. The Debug trial retains its own layout workflow.
- Extend verification on the M18 before broadening compatibility claims. New profiles require documented wire behavior, automated coverage and physical validation.
- Explore [read-only model suggestions](m18-phase-2.md#read-only-discovery-plan). Keep manual selection and require confirmation for ambiguous matches. Automatic model detection is not implemented.
- On one M18, built-in page navigation and a locally assigned notification-only Shortcut worked both unlocked and with the Mac awake at the lock screen. The Shortcut used manual catalog refresh and the separate per-connection opt-in. Display-off, system sleep, and a clean-account install are not covered by that check. Ordinary mode never discovers or imports legacy layouts on launch and does not run direct commands. The manual YAML importer backs up a previous editor layout and opens the imported layout offline with no imported Shortcut bindings. See the [release process](releases.md) for the remaining gates.

Keep this note about contributor-relevant behavior, verification and roadmap. Do not include live trial paths or recovery state, private coordination, personal layouts, credentials, or raw operational evidence.
