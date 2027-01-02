# macOS release process

## Current status

StreamDock is an MIT-licensed derivative of [upstream StreamDock](https://github.com/stevemurr/streamdock). Preserve the upstream license and history. CI and candidate packaging are defined in this checkout; no distribution release is configured. Do not distribute the candidate as an end-user installer.

## Build and test

CI uses GitHub’s Apple Silicon `xcode-27` runner with Xcode 27.2 selected for the Swift checks and packaging. The workflow has read-only repository access and no signing credentials. Pull requests and pushes to `main` run the Python and Swift checks and build an ad-hoc signed Release package. CI does not connect to a deck or exercise a logged-in user's Shortcuts. For local validation, use Xcode and uv (the locked `hidapi` wheel supplies the Python HID bindings on Apple Silicon):

```sh
uv sync --locked --group dev --python 3.12
uv run --locked ruff check .
uv run --locked pytest -q
swift test --package-path macos --disable-automatic-resolution
swift run --package-path macos --disable-automatic-resolution StreamDockCoreChecks
bash scripts/package-macos-candidate.sh .build/my-macos-candidate
```

Use a new output directory for each package. The script does not install or launch the app. It verifies the signature before and after extraction and emits the ZIP, `SHA256SUMS`, and `build-info.txt` (commit, app version, architecture, signing mode). CI exercises packaging but does not upload or publish binaries, including on manual runs. Review the candidate architecture; do not advertise Intel support based on an Apple Silicon build.

## First public release gates

1. **Validate ordinary startup.** Release starts offline by default with a separate configuration. Verify **Connect** attaches from the same local console login but strict presses pause with locked or unknown lock evidence. Verify both Deck permissions default off, are separately confirmed and can each be revoked without disconnecting. Test fast user switching, missing evidence, device removal, disconnect, model change and Mac sleep; require no replay. No automatic legacy import, direct commands or remote control. With separate approval, exercise macOS 15+ **Launch at Login**: initial off state, enable/approval, real sign-in, menu-bar recovery and removal/rollback. Confirm Startup requires separate consent to reconnect and restores only independently approved physical permissions.

   Use only a disposable benign Shortcut. Verify the warning about mutable Shortcuts and check that authorized connection warm-up and manual refresh only list entries. Confirm copied YAML cannot bind or grant permission. Check Save, Discard, relaunch, missing or ambiguous entries, busy presses and physical-only execution, including Shortcut-only permission. Verify LCD and perimeter changes save independently of button drafts, and test LCD 99% and 100% during preview, reconnect and wake. Developer modes are Debug-only. Advertise only validated paths.
2. **Verify install and hardware support.** Test a clean user account, reinstall/upgrade and rollback, the minimum supported macOS, the advertised architectures, and a real M18. Keep the live trial as a separate installation; use synthetic layouts and no private screenshots or logs.
3. **Sign and notarize.** Set up Developer ID Application signing, hardened runtime and Apple notarization with separately authorized credentials. Keep signing isolated from PR builds. On a trusted versioned commit, verify `codesign --verify --deep --strict`, notarize with `notarytool`, staple and validate the ticket, and assess the extracted app with Gatekeeper on a clean Mac. Regenerate checksums after final packaging.
4. **Review and publish.** Reviewed `main` commit and green CI → approved `vMAJOR.MINOR.PATCH` tag matching the app version → draft GitHub Release with exact tested ZIP, checksum, compatible hardware/macOS, changes and rollback notes → manual publish after approval. Never move a published tag or silently replace a release binary. Roll forward with a new version if a release is defective.

Before making a repository public, review all proposed refs (including history), screenshots, logs, and fixture files for credentials, personal data and internal addresses. Check dependency advisories, confirm third-party notices and asset provenance, and replace upstream-specific support links or clearly label them. Review remote visibility separately from publishing binaries. The upstream screenshots removed from the current tree remain in upstream history; do not treat removal as history redaction.
