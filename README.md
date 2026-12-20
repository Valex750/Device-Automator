# Device Automator

A macOS MCP server that lets any coding agent drive an iOS app in Xcode's Device Hub (Device Interaction). The agent boots a simulator, builds and installs a configured app, then taps, types, and swipes it using the app's **accessibility tree** as the source of truth. Device Automator never writes into the driven app's source tree.

Works with any MCP client that can launch a stdio server: Claude Code, Cursor, Codex CLI, Gemini CLI, Zed, and others.

**If you are an AI agent:** read this file top to bottom.

1. [Set up](#setup) (once per Mac).
2. [Register the server](#register-the-mcp-server) with your client.
3. [Configure the target app](#configure-the-target-app).
4. Follow the [drive loop](#drive-loop) and the [text-first procedure](#text-first-procedure).

Do not invent a second session, kill processes, or verify UI from screenshots.

## Requirements

- Apple Silicon Mac
- Xcode 27 or later with an **iOS 27 or later** simulator runtime (`observe` / `tap` / `type` / `swipe` need it; older runtimes only support `list_devices`, `boot_simulator`, `screenshot`). Any iOS 27.x works, and so does a later major: Device Automator never names a version, it picks the Xcode that covers the device ([Which Xcode drives a device](#which-xcode-drives-a-device)).
- A codesigning identity (a free personal "Apple Development" certificate is enough)
- An MCP client that launches stdio servers
- Xcode **Settings → Intelligence → Model Context Protocol → Allow External Agents to Use Xcode Tools**

Build on the Mac that will run it. Do not copy the binary from another machine.

## Setup

Follow in order. Step 5 needs a human in a GUI and cannot be scripted.

1. **Check prerequisites.**
   ```bash
   uname -m                                 # expect arm64
   xcodebuild -version                      # expect Xcode 27.x or later
   xcrun simctl list runtimes | grep -i ios # expect an iOS 27.x (or later) runtime
   ```
   No iOS 27+ runtime: ask the user to install one via Xcode → Settings → Platforms. With several Xcodes installed, `xcodebuild -version` shows only the `xcode-select`ed one; that is fine, because the Xcode for a device is chosen per device.

2. **Clone and build.**
   ```bash
   git clone https://github.com/Valex750/Device-Automator.git
   cd Device-Automator/DeviceAutomator
   xcodebuild -project DeviceAutomator.xcodeproj -scheme DeviceAutomator \
     -configuration Release -destination 'platform=macOS,arch=arm64' build
   ```
   If signing fails, append `CODE_SIGN_IDENTITY=-`. That only affects this one-off build; the installed copy is re-signed in the next step.

3. **Pick a stable signing identity** for `scripts/run-mcp.sh`.
   ```bash
   security find-identity -v -p codesigning
   ```
   It does **not** need to match the identity that signs the app you will drive. By default the script uses the first valid `Apple Development` identity. To pin one, write its name to `~/Library/Application Support/DeviceAutomator/signing-identity` (or set `DEVICE_AUTOMATOR_SIGNING_IDENTITY`); nothing in the repo needs editing. It must be a real identity name, not ad-hoc (`--sign -`). If the list is empty, ask the user to add their Apple ID in Xcode → Settings → Accounts, then retry.

4. **Register the MCP server** ([below](#register-the-mcp-server)), then confirm `list_targets` works and that **21** tools are listed, including `reset_session`.

5. **Human-only approvals.** There is no CLI for these:
   - Xcode: **Settings → Intelligence → Model Context Protocol → Allow External Agents to Use Xcode Tools** → **Always**. `xcrun mcp-server status` should report permission enabled.
   - First `observe` / `tap`: **"Allow 'DeviceAutomator' to access Xcode?"** — ask the user to click **Allow**. It is scoped to the daemon process, not the code signature, so it should not reappear on every reconnect. It can reappear after a daemon restart (including a Device Automator rebuild).

6. **Verify.** These succeed without DeviceInteraction: `list_targets`, `get_target`, `list_devices`, `screenshot`. Then `observe` (the dialog from step 5 appears on first use). It must list the screen's labels.

If the app needs a paired watch:

```bash
xcrun simctl pair <watch-udid> <phone-udid>
xcrun simctl pair_activate <pair-udid>
xcrun simctl boot <watch-udid>
```

### Rebuilding Device Automator itself

`scripts/run-mcp.sh` installs a re-signed copy to `~/Library/Application Support/DeviceAutomator/bin/DeviceAutomator` when that file is missing, or when the newest Release build under `~/Library/Developer/Xcode/DerivedData/DeviceAutomator-*` is newer than it. Otherwise the installed copy is exec'd as-is. So after a Release rebuild, relaunching MCP picks it up; to force a reinstall, delete the installed binary and relaunch MCP.

`--self-test` on the binary runs identifier / observe-normalization / screen-summary checks (no Xcode).

## Register the MCP server

Every client needs the same three facts: a server name, `command: /bin/bash`, and `args: ["<absolute path to scripts/run-mcp.sh>"]`. Keep the script path in `args`, not in `command`: some clients split `command` on spaces, and the checkout path may contain one. Paths must be absolute and specific to this Mac.

Generic `mcpServers` JSON (`mcp.example.json`):

```json
{
  "mcpServers": {
    "device-automator": {
      "command": "/bin/bash",
      "args": ["/ABSOLUTE/PATH/TO/Device-Automator/scripts/run-mcp.sh"]
    }
  }
}
```

Client-specific shortcuts:

| Client | How |
| --- | --- |
| Claude Code | `claude mcp add device-automator -- /bin/bash "/ABSOLUTE/PATH/TO/Device-Automator/scripts/run-mcp.sh"` |
| Cursor | Put the JSON above in `~/.cursor/mcp.json` (or `.cursor/mcp.json` in a project). |
| Codex CLI | `~/.codex/config.toml`: `[mcp_servers.device-automator]`, `command = "/bin/bash"`, `args = ["/ABSOLUTE/PATH/…/run-mcp.sh"]` |
| Anything else | Use the JSON block, or the client's "add stdio MCP server" UI with the same command and args. |

Reload MCP after registering. Prefer **one** registration (user *or* project, not both). Two registrations still share one daemon; they must not each start a session.

Manual smoke test (proxy only; the daemon stays in the background):

```bash
/bin/bash "/ABSOLUTE/PATH/TO/Device-Automator/scripts/run-mcp.sh"
```

## Configure the target app

A missing `config.json` starts empty. Call `add_target` then `set_target` before `observe`. `add_target` parameters are `snake_case`; `config.json` fields are `camelCase`.

```
add_target(
  name: "<ShortName>",
  project_path: "/ABSOLUTE/PATH/TO/App.xcodeproj",
  scheme: "<SchemeName>",
  bundle_id: "com.example.app",
  device: "<UDID from list_devices>"
)
set_target(name: "<ShortName>")
```

Prefer an **iOS 27+** simulator UDID (`list_devices` shows each device's `osVersion`). Or edit `~/Library/Application Support/DeviceAutomator/config.json` directly (see `config.example.json`; override the path with `DEVICE_AUTOMATOR_CONFIG`):

| `config.json` (camelCase) | `add_target` (snake_case) | Meaning |
| --- | --- | --- |
| `name` | `name` | Short name, e.g. `MyApp` |
| `projectPath` | `project_path` | Absolute `.xcodeproj` or `.xcworkspace` |
| `scheme` | `scheme` | Xcode scheme |
| `bundleId` | `bundle_id` | App bundle identifier |
| `device` | `device` | Simulator UDID |

## Drive loop

Do this without asking, in one MCP connection:

1. `get_target` — confirm app, scheme, bundle id, device.
2. `boot_simulator` if the device is not booted (`list_devices` for a UDID).
3. `install_and_run` after a code change (or once at the start if the binary is stale). It waits for the app and returns its screen, so do not `observe` after it.
4. `observe` when you start without an install. Read the returned screen and tap the `@x,y` of the line you want. Ignore `screenshotPath`.
5. `tap` / `type` / `swipe` / `double_tap` / `press_button` / `shake` as needed. Each returns the new screen, so do not `observe` after it. Search the `.txt` at `hierarchyPath` only for what the screen text is missing.
6. After another code change, `install_and_run` again, then `tap` from the screen it returns, on the **same** DeviceInteraction session.
7. Leave the session open. Do not call `end_session` between rebuilds.

Stop and ask a human only for:

- Xcode **Allow External Agents to Use Xcode Tools** (once per Mac).
- The first **"Allow 'DeviceAutomator' to access Xcode?"** dialog (once per daemon process).
- Installing an **iOS 27+** simulator runtime, or a codesigning identity, when those are missing.

Never:

- Kill `DeviceAutomator` processes, including `--daemon`.
- Call `mcp_auth` (or your client's reconnect) to "fix" a session. Use `reset_session`, then `observe`.
- Start a second DeviceInteraction session (do not call Xcode `DeviceInteractionStart*` yourself).
- Treat `applicationState: NotRun` as "need `install_and_run`" when `hierarchyPath` exists.
- Open `screenshotPath`, or call `screenshot`, because `observe` returned that path, to see "if the screen loaded," or to pick a tap target.
- Modify Device Automator source while driving another app.

If MCP returns **Not connected**, reconnecting the stdio proxy (`mcp_auth` in clients that have it) is correct: it only re-attaches to the existing daemon. If a tool returns identifier-in-use, session-not-found, or no session key, call `reset_session` then `observe`. Do not wait 20 seconds and do not kill anything.

Cap UI fix/re-verify at **5** attempts. Same symptom twice with no new evidence: stop and report the hierarchy lines.

## Observe result

`observe` and the gesture tools return the screen as text, usually 1,000 to 2,500 characters and never more than about 4,000:

```
Screen: Edit Routine (was: Routines)
applicationState: Running
hierarchyPath: /var/folders/…/Device Automator FA002CBC-20_05_31_006-hierarchy-taps.txt
Nav #Edit Routine @201,115
Button 'Copy' #doc.on.doc @38,110
TextField placeholder 'Name' =Leg day @187,208
Switch 'Reminders' =1 @335,446
Button 'Save' [Disabled] @201,532
(3 hidden offscreen or under bars)
```

| Part | Meaning |
| --- | --- |
| `Screen:` | Navigation bar title, else the alert or sheet title, else `untitled`. Then what happened since the last result of this session: `(was: …)` another screen, `(changed)` same title with other content, `(no change)`. |
| `The app is not in front: …` | Another app or SpringBoard (Home Screen, app switcher, system alert) is showing. |
| `applicationState` | `Running` when a live tree was captured. Do not reinstall because of `NotRun` if `hierarchyPath` is set. |
| `hierarchyPath` | The full `.txt` accessibility dump. Search it for anything the lines below leave out. |
| `screenshotPath` | `observe` only; gestures do not return it, except while `unreadableOverlay` is shown. **Do not open**: PNG fallback only after the text procedure below has failed. |
| `unreadableOverlay` | Present only when a system overlay covers the screen and the tree cannot see inside it (e.g. a Passwords/AutoFill sheet). Follow the [overlay procedure](#system-overlay-the-one-screenshot-exception). |
| `overlayCleared` | Present once, on the first result after an `unreadableOverlay` result whose dump has a live `Application` and a `Window` again. Return to the text-first procedure. A result with neither field while an overlay was shown means the dump was missing, empty, or incomplete: `observe` again. |
| Element lines | Type, `'label'`, `#identifier`, `placeholder '…'`, `=value`, `[Selected]` / `[Disabled]` / `[Focused]` (has the keyboard), `@x,y`. Each part is left out when there is nothing to say. |
| `(N hidden …)` | Labelled elements under a bar or off the window. Scroll to reach them. |
| `(N more lines omitted …)` | The screen did not fit. `Other` elements go first, then images, then text, and controls last. |

`Text` is `StaticText`, `Nav` is `NavigationBar`, `Spinner` is `ActivityIndicator` and `Progress` is `ProgressIndicator`. `@x,y` is the dump's `hitPoint`, after Device Automator moved it off dead space and off smaller controls with their own action. Left out: unlabelled containers and images, the status bar, scroll bars, and text or images that repeat the label or value of the control around them. Labels over 300 characters are cut.

After a gesture that changed nothing, or that left a spinner, an empty screen or an app still opening, Device Automator samples the screen once more, about 2 seconds later, before it answers. `observe` never waits. Xcode's `logsPath` and `thumbnailScreenshotPath` are left out. If the dump cannot be read, the result is Xcode's JSON with the same field names.

## Text-first procedure

After **every** `install_and_run` / `observe` / `tap` / `type` / `swipe` / `double_tap` / `shake`:

1. Read the returned lines. They answer "did the screen load", "is it selected" and "where do I tap". To tap, use the line's `@x,y`.
2. If something is missing, grep the `.txt` at `hierarchyPath`, using the path exactly as printed. It ends in `-hierarchy.txt`, or `-hierarchy-taps.txt` when a `hitPoint` was corrected or marked. Search with `label:` / `identifier:` / `hiddenBy:` and tap that line's `hitPoint: {x, y}` (`364.0` → `364`).
3. Decide pass/fail from those lines only (label present, `Selected`, `Disabled`, title, alert text). Put the quoted lines in the report. Do **not** open any `.png` in the same step.

### Worked example

`observe` returns, among other lines:

```
Screen: Home
Button 'More' #ellipsis.circle @364,84
```

Then `tap` `x: 364` `y: 84`, and report those two lines. The same element in the `.txt`:

```
Button, {{346.0, 66.0}, {36.0, 36.0}}, identifier: 'ellipsis.circle', label: 'More', hitPoint: {364.0, 84.0}
```

Wrong: opening `screenshotPath` "to see the UI," then guessing a tap. `observe` always returns its path; that is not permission to open it.

### A tap that changed nothing: tap the child's hitPoint

Device Automator never dedups, debounces, or caches taps. Every `tap` is sent to Xcode as a fresh touch, including repeats at the same point. If the result says `(no change)`, the point you tapped is not hit-testable in the app. Tapping it again will not help.

This often happens with SwiftUI `List` rows built as `Button { HStack { Image; Text; Spacer() } }.buttonStyle(.plain)` with no `.contentShape(Rectangle())`. The row `Button`'s accessibility frame spans the whole row, so its `hitPoint` is the row center. A plain-style button only receives touches on its drawn content, and the row center usually falls in the empty `Spacer()` gap. A person tapping there gets nothing either.

```
Button, {{16.0, 436.0}, {370.0, 52.0}}, label: 'Wave Charge', hitPoint: {201.0, 462.0}      ← row center, dead space
 StaticText, {{68.0, 451.8}, {101.3, 20.3}}, label: 'Wave Charge', hitPoint: {118.7, 462.0}  ← tap this
```

When a row-sized `Button` / `Cell` tap produces no change, tap the `hitPoint` of its `StaticText` or `Image` child instead; find it in the `.txt`, because the screen text does not repeat a child's label. Mention the dead zone in your report, because real users hit it too.

Also check that the `hitPoint` is not covered by chrome. After scrolling, a row can sit behind the `NavigationBar` or status bar while its `hitPoint` stays in the tree. Compare its `y` with the `NavigationBar` frame, and scroll the row into the clear area before tapping.

### PNG fallback (only after text failed)

Text has **failed** only when you read the screen lines, searched the `.txt` and still cannot answer the check because:

- no node has a `label` / `identifier` for the control (missing accessibility), or
- the question is color, spacing, overlap, or clipping — nothing in the dump encodes it, or
- the user asked about a visual-only regression.

Then you may open `screenshotPath`. After a gesture, call `observe` first to get one. In the same message, state: the search pattern, that it missed, and why pixels are required. Taps still use `hitPoint`s from the tree if any node exists. If the PNG and the tree disagree, **the tree wins** — report the tree lines, not the image.

"Layout," "see if it loaded," and "confirm the screen" are **not** failures of the text. A `NavigationBar` identifier, `StaticText` label, or `Application, pid:` line already answers those.

### System overlay: the one screenshot exception

Some system overlays are drawn by another process that SpringBoard embeds (the Passwords "Sign In / Use Password" sheet, for example). Xcode dumps SpringBoard but not the embedded view, so the tree shows `Application bundle identifier: com.apple.springboard`, a `SBTransientOverlayWindow`, and only bare `Other` nodes. When that happens the result carries `unreadableOverlay`, and gestures return `screenshotPath` too:

1. Open `screenshotPath` and decide how to handle the overlay (dismiss it, accept it, or report it if it blocks the task).
2. Tap its button by estimating from the screenshot, in points: `x = fraction of image width × window width`, `y = fraction of image height × window height`. The warning gives the window size.
3. Check the gesture's result. Still `unreadableOverlay`: the overlay is still up, so estimate again or report. Neither field: the dump was missing, empty, or incomplete, so `observe` again.
4. Only `overlayCleared` means the overlay is gone and the tree is readable. From then on the normal text-first procedure applies again: read the screen lines, tap their `@x,y`, and do not open PNGs. The screenshot was permission for that overlay only, not for the rest of the task.

The `screenshot` **tool** is a CoreDevice connectivity check for runtimes that lack Device Interaction. Do not call it while `observe` works.

## Tools (21)

| Tool | What it actually does |
| --- | --- |
| `list_targets`, `get_target`, `add_target`, `remove_target` | Read/write `config.json`. Never edits the app. |
| `set_target` | Selects the current app and **ends** the live DeviceInteraction session. |
| `list_devices` | `devicectl list devices`, with each device's `osVersion` and `udid`. |
| `boot_simulator`, `shutdown_simulator` | `simctl boot` / `shutdown`. |
| `screenshot` | CoreDevice PNG into Application Support (or an explicit path outside target trees). On a multi-display device (iPhone Duo) it captures the lit display, found with `devicectl device info displays`. |
| `install_and_run` | Build + install + launch, wait up to about 10 s until the app is in front and its screen is steady, then return one line about the build and the [screen text](#observe-result). Live session → `DeviceInteractionInstallAndRun` or CLI fallback. No session → CLI, and it opens the one session; **must not** start a second one. Xcode's Allow dialog can therefore appear here. |
| `observe` | `DeviceInteractionSynthesize` with an empty command, returned as [screen text](#observe-result). Reuses the live session or starts a new identifier. |
| `tap`, `double_tap`, `swipe`, `type`, `press_button` | Synthesize input, then return the new screen. Coordinates from the latest `@x,y` or `hitPoint`. |
| `tap` with `duration` | Long press: holds the touch for `duration` seconds (e.g. `tap(x: 355, y: 140, duration: 1.0)`). Use it for context menus and hold-to-confirm controls. `swipe` also takes `duration`. `double_tap` does not. |
| `shake` | Simulator only. `simctl spawn <UDID> notifyutil -p com.apple.UIKit.SimulatorShake` (what the old Simulator Shake menu sent), then the new screen. The foreground app gets `motionBegan`/`motionEnded(.motionShake)`. |
| `set_orientation` | `devicectl` first; DeviceInteraction `orientation …` if that fails. |
| `set_fold` | **Always fails today, changes nothing.** Checks `position` (closed, book, open, 0.0–1.0; omit to swap displays) and that the device has two built-in displays, then reports the lit display (cover or inner) and why it cannot fold: the only hinge control is SpringBoard's private display-tool service, limited to Apple-internal callers, and the simulator refuses a self-signed tool that claims its entitlement. `simctl`, `devicectl`, DeviceInteraction commands and XCUITest have no fold option. The call site is ready for a real mechanism if Xcode adds one. |
| `end_session` | Optional close. Next `observe` starts a new identifier. Do not call this between rebuilds. |
| `reset_session` | Same close, intended for a wedged session. Does not kill Device Automator. |

## Recovery

| Symptom | Action |
| --- | --- |
| MCP **Not connected** | Reconnect the client's MCP server (`mcp_auth` where available). The new proxy attaches to the existing daemon. |
| Session expired (about 2 minutes idle), the pinned Xcode quit, or the call names another device | Nothing. The next call starts a new session by itself and, when the old one is known not to have received the gesture, sends it once more. No `reset_session` needed. |
| `Xcode did not confirm this gesture, so it may have landed` | Xcode timed out or hung up mid-gesture. It was not sent again. Check the returned screen, then repeat the gesture only if it had no effect. |
| identifier in use / recently used / `IDEStatefulActionError` / no session key, still failing after a second `observe` | `reset_session`, then `observe`. Do not kill. Do not wait for a human cooldown. |
| `applicationState: NotRun` but `hierarchyPath` is a live tree | Trust the tree. Do not `install_and_run` for that reason. |
| Tempted to open `screenshotPath` to "see the UI" | Read the returned screen lines, then search the `.txt` at `hierarchyPath`. PNG only after that search cannot answer. |
| `install_and_run` says it rebuilt with xcodebuild | The app is installed and launched, and the session is open again. Continue from the returned screen. |
| `install_and_run` says the app quit right after launch | The build is good, but the app crashed. Fix the app; do not repeat the install. |
| `install_and_run` says the screen had not settled | The install succeeded. The returned screen is current; `observe` if it was still loading. |
| `install_and_run` says the screen could not be read | The install succeeded, but the session could not be opened or was lost. Call `observe`. |
| `Xcode cannot drive device …` | Xcode refused the device. The message names the Xcode used and the ones installed. Open an Xcode whose iOS SDK covers the device's `osVersion`, or pin one with `DEVICE_AUTOMATOR_XCODE` ([below](#which-xcode-drives-a-device)). Do not retry: new identifiers cannot help. |
| Allow dialog / no iOS 27+ runtime / empty signing identities | Stop and ask the user. |
| Several `DeviceAutomator` PIDs, one `--daemon` | Expected. Do not kill. |
| Need a log | `~/Library/Application Support/DeviceAutomator/engine.log` |

Xcode `XcodeListWindows` returns unquoted `tabIdentifier: windowtab-…, workspacePath: …`. Device Automator parses that. Several Xcode tools return `isError` / "not enabled" without a JSON-RPC error; the daemon treats "not enabled" as a missing tool and "identifier in use" as a burned id (new identifier, not a second start on the same id).

The Allow dialog is Xcode's per-process MCP consent, separate from "Allow External Agents" and from macOS TCC. If Agent Activity fills with stale Inactive rows after daemon restarts, the user can click **Clear**.

## Instructions for the driven app's agent

Add this to the agent instruction file of the app being driven (`AGENTS.md`, `CLAUDE.md`, `.cursor/rules`, or your client's equivalent), **not** to this repo:

```markdown
## Verifying UI changes with Device Automator

Before considering a UI-visible change done, prove it in the iOS Simulator from the **text** accessibility dump:

1. `get_target`, then `install_and_run`. It returns the app's screen. If a DeviceInteraction session is already live this must not start a second one.
2. Read the returned screen lines (`observe` returns them too, when nothing was installed) and quote the ones that matter in your report. Grep the `.txt` at `hierarchyPath` only for something they leave out.
3. `tap` using that line's `@x,y` (or `hitPoint` in the `.txt`). Coordinates never come from pixels.
4. Every gesture returns the new screen and says `(was: …)`, `(changed)` or `(no change)`. Do not `observe` again unless it looks partial or is still loading.
5. Do not open `screenshotPath` or call `screenshot` unless the screen lines and the `.txt` cannot answer (no label/identifier, or color/overlap/clipping with no tree field). Say which pattern missed. The tree wins over the image. Exception: a result with `unreadableOverlay` — use the screenshot for that overlay only, and go back to the screen lines once a result carries `overlayCleared`.
6. On failure: fix the app, `install_and_run`, repeat from step 2. Cap at 5 attempts; same symptom twice with no new evidence: stop and report the lines.
7. Leave the session open across rebuilds. Wedged: `reset_session`, then `observe`. Never kill DeviceAutomator. Never modify Device Automator.
8. `applicationState: NotRun` with a live `hierarchyPath` is not a reason to reinstall. A first-use Xcode "Allow" dialog needs a human: stop and ask.
```

## Architecture

### Process data flow

One Xcode DeviceInteraction session is owned by **one daemon per machine**. Every MCP client is a stdio proxy onto that daemon.

```
MCP client (Claude Code, Cursor, Codex, …)
  → /bin/bash  scripts/run-mcp.sh
      if ~/Library/Application Support/DeviceAutomator/bin/DeviceAutomator exists:
        exec that binary (no rebuild)
      else:
        xcodebuild Release if needed, ditto + codesign, then exec
    → DeviceAutomator   (stdio proxy; one per MCP connection)
      → unix socket  ~/Library/Application Support/DeviceAutomator/engine.sock
        → DeviceAutomator --daemon   (one; setsid so it outlives MCP disconnect)
          → xcrun mcpbridge  →  Xcode DeviceInteraction   (the Xcode chosen for the device)
          → /usr/bin/xcodebuild, xcrun devicectl, xcrun simctl   (same Xcode, via DEVELOPER_DIR)
```

`ps` may show several `DeviceAutomator` binaries (one per MCP connection, across clients and registrations). That is expected. Exactly one should have `--daemon`. Proxies must attach; they must not start Xcode sessions.

On first proxy start, the process binds the socket if needed and spawns `--daemon`. Later proxies connect to the same socket. Reconnecting starts a new proxy; the daemon and its Xcode session stay. A newer binary (`0.2.0+`) SIGTERMs a stale daemon of a different version, then starts a new one.

### Which Xcode drives a device

DeviceInteraction runs inside Xcode, so the Xcode that answers decides which devices can be driven. `xcode-select` and `xcrun` may point at an older Xcode than the one that ships a device's iOS (for example Xcode 27.0 selected, an iOS 27.1 simulator installed with Xcode 27.1). Device Automator therefore chooses the Xcode per device, with no version hard-coded:

1. Read the device's iOS version from CoreDevice (`osVersion` in `list_devices`).
2. Collect the Xcodes on the Mac that have an iOS simulator SDK: the open ones, the `xcode-select`ed one, `DEVELOPER_DIR`, and every `/Applications/Xcode*.app`.
3. Keep those whose iOS SDK covers the device's major.minor (a 27.0.1 device is covered by the 27.0 SDK). Prefer an open Xcode, then the `xcode-select`ed one, then the newest SDK. If none covers it, try them all and let Xcode report the mismatch.
4. Attach `mcpbridge` to that Xcode's own process (`MCP_XCODE_PID` is set when it is open) and run `xcodebuild`, `simctl` and `devicectl` with its `DEVELOPER_DIR`.

The choice is logged in `engine.log` (`session: using Xcode_27.1.app …`). To override it for every device, set `DEVICE_AUTOMATOR_XCODE=/Applications/Xcode_27.1.app` (an `.app` or its `Contents/Developer`) in the MCP server's environment. A session drives one device inside one Xcode: a call that names another `device` ends it and starts a new one for that device.

The first session on a newly chosen Xcode can raise that Xcode's own **"Allow 'DeviceAutomator' to access Xcode?"** dialog. Ask the user to click **Allow**.

### Tool data flow

All tools run inside the daemon (serialized). They use `get_target`'s current app unless you pass `device`.

**No Xcode session: list / boot / screenshot / cold install**

```
list_targets / get_target / add_target / set_target / remove_target
  → ~/Library/Application Support/DeviceAutomator/config.json

list_devices
  → xcrun devicectl list devices

boot_simulator / shutdown_simulator
  → xcrun simctl boot | shutdown  <UDID>

screenshot
  → xcrun devicectl device capture screenshot
  → PNG under ~/Library/Application Support/DeviceAutomator/screenshots/
    (or an explicit destination outside any target project)

install_and_run   when the daemon has NO live DeviceInteraction session
  → xcodebuild -scheme … -destination id=<UDID> -derivedDataPath
       ~/Library/Application Support/DeviceAutomator/derived/<target>/
  → find .app under Build/Products/
  → xcrun devicectl device install app   (fallback: simctl install)
  → open the one session, as observe does below
       (before the launch: opening it can put SpringBoard in front of the app.
        If it cannot be opened, the install still succeeds and says to call observe)
  → xcrun devicectl device process launch (fallback: simctl launch)
  → wait for the app, as below
```

`set_target` writes config and **ends** any live DeviceInteraction session.

**Live UI: observe / tap / rebuild**

```
observe / tap / double_tap / swipe / type / press_button / shake / set_orientation
  → if daemon has a live session for this device: reuse it
       (live = key, mcpbridge and the pinned Xcode all still there)
  → if it is for another device: EndSession, then start one for this device
  → else:
       XcodeOpenWorkspace | XcodeListWindows  → workspace/tab id
       mint unique sessionIdentifier  "Device Automator <8 hex>"
       DeviceInteractionStartWorkspaceSession
         (if that tool is unavailable: DeviceInteractionStartSession,
          never a second start on an identifier that already burned)
       persist key in interaction-session.json
       on in-use / no key / stateful error: EndSession that id, mint another, backoff
  → DeviceInteractionSynthesize  (empty command = observe only)
       session expired / device mismatch / Xcode gone: new session, send once more
       timeout / connection closed mid-call: new session, observe only, say it may have landed
  → rewrite applicationState NotRun → Running when a hierarchy was captured
  → correct hitPoints, summarize the dump as screen text, compare with the session's last screen
       gesture with no change, a spinner, an empty screen or an app still opening: sample once more
  → artifacts under /var/folders/…/T/ActionArtifacts/default/
       filenames use the session id, e.g. Device Automator FA002CBC-…-hierarchy.txt
       the folder name `default` is Xcode's dump slot, not the session id

install_and_run   when the daemon HAS a live session
  → DeviceInteractionInstallAndRun(existing interactionSessionKey)
  → on failure: same xcodebuild + devicectl/simctl path as cold install
       (a session that expired or lost its Xcode is cleared and replaced; a live one is kept)
  → wait for the app

wait for the app (after every successful install)
  → DeviceInteractionSynthesize (empty command) about twice a second, for at most 10 s
       done: the dump belongs to the target bundle id and two samples in a row are equal
             (a screen without controls, such as a splash, must stay equal for 3 s)
       a system alert in front: done, return it
       another app in front after 3 s: launch once more
       Xcode reports Crashed, or the launched process is gone
         (devicectl device info processes): report a crash, do not launch again
       limit reached: return the current screen and say it had not settled
  → other agents wait meanwhile: the daemon runs one tool call at a time
```

`end_session` / `reset_session` call Xcode `DeviceInteractionEndSession`, clear the key, keep the daemon and mcpbridge. The next `observe` / `tap` mints a **new** identifier. Prefer leaving the session open. Use `reset_session` when the session is wedged.

### Files on this Mac

| Path | Role |
| --- | --- |
| `~/Library/Application Support/DeviceAutomator/bin/DeviceAutomator` | Installed binary `run-mcp.sh` execs. |
| `…/config.json` | Targets. Override with `DEVICE_AUTOMATOR_CONFIG`. |
| `…/engine.sock`, `engine.pid`, `engine.lock` | Single daemon. |
| `…/engine.log` | Daemon + session start log, including which Xcode each session used. |
| `…/interaction-session.json` | Last Xcode identifier/key (reclaimed if the daemon dies). |
| `…/identifier-cooldown.json` | Recently used identifiers (do not reuse for ~45s). |
| `…/derived/<target>/` | `xcodebuild` derived data for cold `install_and_run`. |
| `…/screenshots/` | `screenshot` tool PNGs. |
| `/var/folders/…/T/ActionArtifacts/default/DeviceInteractionSynthesize/` | Xcode hierarchy + PNG dumps. |

Writes into a configured target's project tree are refused.
