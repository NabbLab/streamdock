# macOS release process

## Current status

StreamDock is an MIT-licensed derivative of [upstream StreamDock](https://github.com/stevemurr/streamdock). Preserve the upstream license and history. CI and candidate packaging are defined in this checkout; no distribution release is configured. Do not distribute the candidate as an end-user installer.

## Build and test

CI uses a GitHub-hosted macOS runner with read-only repository access and no signing credentials. Pull requests and pushes to `main` run the Python and Swift checks and build an ad-hoc signed Release package. CI does not connect to a deck or exercise a logged-in user's Shortcuts. For local validation, use Xcode and uv (the locked `hidapi` wheel supplies the Python HID bindings on Apple Silicon):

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

1. **Validate the ordinary app startup.** The M18 trial uses a Debug-only workspace fixture and is not the distributable workflow. Ordinary launch currently fails closed unless explicitly opted into live mode. Design and verify a safe first-run device/configuration flow, explicit action authorization and upgrades from existing layouts. Audit local control, shell/script execution, imported configurations, network controls, and locked-session behavior. Keep network control off by default. Do not change these security boundaries just to make a candidate launch.
2. **Verify install and hardware support.** Test a clean user account, reinstall/upgrade and rollback, the minimum supported macOS, the advertised architectures, and a real M18. Keep the live trial as a separate installation; use synthetic layouts and no private screenshots or logs.
3. **Sign and notarize.** Set up Developer ID Application signing, hardened runtime and Apple notarization with separately authorized credentials. Keep signing isolated from PR builds. On a trusted versioned commit, verify `codesign --verify --deep --strict`, notarize with `notarytool`, staple and validate the ticket, and assess the extracted app with Gatekeeper on a clean Mac. Regenerate checksums after final packaging.
4. **Review and publish.** Reviewed `main` commit and green CI → approved `vMAJOR.MINOR.PATCH` tag matching the app version → draft GitHub Release with exact tested ZIP, checksum, compatible hardware/macOS, changes and rollback notes → manual publish after approval. Never move a published tag or silently replace a release binary. Roll forward with a new version if a release is defective.

Before making a repository public, review all proposed refs (including history), screenshots, logs, and fixture files for credentials, personal data and internal addresses. Check dependency advisories, confirm third-party notices and asset provenance, and replace upstream-specific support links or clearly label them. Review remote visibility separately from publishing binaries. The upstream screenshots removed from the current tree remain in upstream history; do not treat removal as history redaction.
