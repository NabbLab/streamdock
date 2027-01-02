# Security policy

Report suspected security issues privately to the repository maintainers. If GitHub private vulnerability reporting is enabled, use **Security → Report a vulnerability**. Please do not post credentials, personal layouts, Shortcut identifiers, or sensitive logs to public issues. There are no supported distribution releases yet.

Some StreamDock modes can run local commands or Apple Shortcuts. Only load configurations you trust. The optional LAN control server is off by default; when enabled, peers that can reach it can invoke configured actions. Do not expose it to the internet or an untrusted network. The local hardware trial is an opt-in developer workflow, not a production security boundary for untrusted configurations.

The optional Python CLI requires Python 3.11 or later. Its pinned Pillow release is still listed in [GHSA-rr9w-vmjp-9cg9](https://github.com/advisories/GHSA-rr9w-vmjp-9cg9), for which no fixed version is listed. The CLI decodes and draws images but does not import or evaluate Pillow ImageMath expressions; the native Swift app does not bundle Pillow. Recheck the advisory at release time and upgrade when a fix is available.
