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

1. **Validate ordinary startup.** Release starts offline by default with a separate configuration. Verify **Connect** rejects locked and unknown lock state. Separately confirm **Connect with locked controls…** warns and visibly enables only physical built-ins while locked or missing lock state. Require positive console and login evidence throughout. Test fast user switching, missing evidence, removal, disconnect, model change and Mac sleep. Verify no replay or retained manual connection consent. Verify neither option runs Shortcuts. No automatic legacy import, direct commands or remote control. With separate approval, exercise macOS 15+ **Launch at Login**: initial off state, enable/approval, real sign-in, menu-bar recovery, built-ins only, and removal/rollback. Verify the opt-in never restores Shortcut consent.

   With separate approval for live testing, verify **Connect with locked controls and Shortcuts…** warns about anyone at the dock running mutable Shortcuts with script, app and network access. Use only a disposable benign assignment. Confirm startup never lists, manual refresh only lists and copied YAML alone cannot bind. Check Save, Discard, restart before and after refresh, missing or ambiguous entries, busy presses and physical-only execution. Repeat the revocation checks above and quit. Require fresh consent after every connection. Developer modes are Debug-only. Validate this path on a clean Mac and an M18, including lock denial and reconnect. Keep strict access as the default and document unavailable unlock evidence. Advertise only validated paths.
2. **Verify install and hardware support.** Test a clean user account, reinstall/upgrade and rollback, the minimum supported macOS, the advertised architectures, and a real M18. Keep the live trial as a separate installation; use synthetic layouts and no private screenshots or logs.
3. **Sign and notarize.** Set up Developer ID Application signing, hardened runtime and Apple notarization with separately authorized credentials. Keep signing isolated from PR builds. On a trusted versioned commit, verify `codesign --verify --deep --strict`, notarize with `notarytool`, staple and validate the ticket, and assess the extracted app with Gatekeeper on a clean Mac. Regenerate checksums after final packaging.
4. **Review and publish.** Reviewed `main` commit and green CI → approved `vMAJOR.MINOR.PATCH` tag matching the app version → draft GitHub Release with exact tested ZIP, checksum, compatible hardware/macOS, changes and rollback notes → manual publish after approval. Never move a published tag or silently replace a release binary. Roll forward with a new version if a release is defective.

Before making a repository public, review all proposed refs (including history), screenshots, logs, and fixture files for credentials, personal data and internal addresses. Check dependency advisories, confirm third-party notices and asset provenance, and replace upstream-specific support links or clearly label them. Review remote visibility separately from publishing binaries. The upstream screenshots removed from the current tree remain in upstream history; do not treat removal as history redaction.
