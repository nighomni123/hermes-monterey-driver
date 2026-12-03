# Hermes desktop control on macOS Monterey

A local replacement for the Hermes Computer Use driver on Intel Macs running macOS 12. It uses macOS Accessibility and Quartz for window discovery, screenshots, and basic keyboard and mouse input. The repository also includes two optional Hermes skills for Codex search and Codex/agy delegation.

## Build and connect to Hermes

From a clone on an Intel Mac with the Xcode Command Line Tools installed, run:

```sh
mkdir -p "$HOME/.hermes/bin/monterey-computer-use"
swiftc -O -target x86_64-apple-macosx12.0 Driver.swift \
  -o "$HOME/.hermes/bin/monterey-computer-use/monterey-driver"
```

Set `HERMES_CUA_DRIVER_CMD` in `~/.hermes/.env` to the binary's absolute path. Quote the value if the path contains spaces. Then run these commands from the desktop app or terminal you use to launch Hermes:

```sh
"$HOME/.hermes/bin/monterey-computer-use/monterey-driver" permissions grant
hermes computer-use doctor
```

In System Preferences → Security & Privacy → Privacy, grant Accessibility and Screen Recording to the app macOS identifies. Relaunch it if macOS asks. Enable Computer Use in Hermes and start a new interactive session.

Ask Hermes to capture the target app with `computer_use`. An accessibility press can work in the background. Use `delivery_mode="foreground"` for keyboard input and coordinate clicks, with the target window in front. Capture the window again to verify the result. The driver needs a logged-in desktop and supports standard interactive Hermes approvals. Recording, the typed browser interface, and the upstream embedded daemon are outside its supported tool set.

## Optional Codex and agy skills

Copy the two folders under [skills/autonomous-ai-agents](skills/autonomous-ai-agents) into `~/.hermes/skills/autonomous-ai-agents/`. Both CLIs use their own login and configuration.

- `hermes -s codex-agy-orchestration` loads the skill for Codex live web search and on-demand CLI delegation.
- `hermes -s goal-supervisor` loads the skill for goals that need coordinated implementation, independent review, and verification.

## Verification

Built and tested on macOS 12.7.6 (Intel). Hermes captured Safari and verified typed text on a local test page. In Grapher it created a new 2D graph, entered the heart equation `(x^2 + y^2 - 1)^3 - x^2*y^3 = 0`, and zoomed in. See the [Grapher screenshot](docs/grapher-heart.jpg).

Run `python3 smoke_test.py "$HOME/.hermes/bin/monterey-computer-use/monterey-driver"` to check the driver's MCP handshake, health response, and handling of stale window targets. The check does not need desktop permissions.
