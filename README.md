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

## Background use on Monterey

To keep working in another app, leave the agent’s target window open on the current Space. In Hermes ask: “Use background computer use only. Click the editor in the Safari window, enter my text, click Send, and read the reply. If background delivery is unavailable, stop before raising Safari.” In Codex or agy use the same instruction with the `monterey_desktop` tools. Start a new agent session after installing an updated binary.

A left click by element or screenshot coordinates resolves to an Accessibility control in the exact target window. Pressing a button invokes its action. Selecting an editor records where the next `type_text` should go. In Safari the driver can focus that editor within the inactive app. For an empty editor it reads the value back to verify insertion. In an existing editor it inserts at the control's selection. A coordinate click on an editor does not position the caret at a particular character.

For `press_key` and `hotkey`, the driver checks the inactive app’s own focused window and control before posting to its process. If that check fails, a visible Send or Submit button may still accept a background press. A page can also open a new window or launch an app as a consequence of the requested action.

Drawing surfaces without accessible controls, double-clicks, modified clicks, and scrolling require explicit foreground delivery. Background requests return `background_unavailable` for unsupported actions. Minimized windows and windows on other Spaces are outside the current capture path.

If a Hermes approval prompt moves focus back to the terminal, retry the foreground action with `bring_to_front=True`. The driver waits until macOS confirms the target is frontmost. Safari menus may dismiss when another app takes focus. Reopen the menu and verify it is visible before selecting an item.

## Connect Codex CLI and Antigravity CLI

Register the same local binary as an MCP server for each CLI:

```sh
driver="$HOME/.hermes/bin/monterey-computer-use/monterey-driver"
codex mcp add monterey_desktop -- "$driver" mcp --direct
agy mcp add monterey_desktop "$driver" mcp --direct
```

Start fresh CLI sessions from the logged-in desktop. Ask the agent to use the `monterey_desktop` MCP server's `health_report` tool. The first desktop actions may require the client to approve the tool or macOS to grant permissions to the app launching that CLI. For desktop tasks, start with `list_windows`, then use `get_window_state` with the exact window and process IDs. When clicking an accessibility element, supply the index and token from the most recent capture.

## Optional Codex and agy skills

Copy the two folders under [skills/autonomous-ai-agents](skills/autonomous-ai-agents) into `~/.hermes/skills/autonomous-ai-agents/`. Both CLIs use their own login and configuration.

- `hermes -s codex-agy-orchestration` loads the skill for Codex live web search and on-demand CLI delegation.
- `hermes -s goal-supervisor` loads the skill for goals that need coordinated implementation, independent review, and verification.

## Verification

Built and tested on macOS 12.7.6 (Intel). Hermes captured Safari and verified typed text on a local test page. In Grapher it created a new 2D graph, entered the heart equation `(x^2 + y^2 - 1)^3 - x^2*y^3 = 0`, and zoomed in. See the [Grapher screenshot](docs/grapher-heart.jpg).

Run `python3 smoke_test.py "$HOME/.hermes/bin/monterey-computer-use/monterey-driver"` to check the driver's MCP handshake, health response, and handling of stale window targets. The check does not need desktop permissions.

Run `python3 background_test.py ./monterey-driver` from a GUI terminal for the live Safari check. Add `--direct` to exercise the Codex/agy MCP interface. The check opens a disposable loopback page, puts another app in front, verifies the entered text and Return and button events through page title changes, and samples the foreground PID, top window and pointer position during input. Keep the mouse still during this measurement.
