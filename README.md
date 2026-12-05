<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo/mark-dark.svg">
    <img src="assets/logo/mark-light.svg" width="96" alt="Dual Control logo">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/shahrukhahmedkhan/dual-control/actions/workflows/ci.yml"><img src="https://github.com/shahrukhahmedkhan/dual-control/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <a href="https://github.com/shahrukhahmedkhan/dual-control/actions/workflows/app.yml"><img src="https://github.com/shahrukhahmedkhan/dual-control/actions/workflows/app.yml/badge.svg?branch=main" alt="macOS"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue" alt="License: Apache-2.0"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2026%2B-lightgrey" alt="Platform: macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-orange" alt="Swift 6.2">
</p>

<p align="center"><img src="assets/demo/dual-control-demo.gif" width="900" alt="Dual Control asking for approval before an edit, a build and a flash, the ESP32 printing its greeting, and sudo being refused"></p>

The demo: the assistant edits a hello-world, builds and flashes it to an ESP32-S3, reads the board's output, then tries `sudo`, which is always refused. Sped up in places; the full video is [here](assets/demo/dual-control-demo.mp4).

# Dual Control

Dual Control is a macOS app that lets an AI assistant (Claude Desktop, or any other MCP client) run commands, work with files and talk to hardware on your Mac, inside limits that macOS enforces.

Dual Control was built for embedded work: letting Claude build firmware, flash an ESP32, read the serial console, fix the code and try again. Giving an AI a normal shell on your Mac for that is a bad idea, so Dual Control gives it a separate account instead.

## How it works

The assistant talks to Dual Control over MCP. Dual Control runs everything the assistant asks for as a separate, unprivileged macOS user called `claude-agent`, inside a kernel sandbox that limits it to one folder you pick. That user can't read your home folder, your SSH keys or your keychain.

```mermaid
flowchart LR
    AI["AI app<br/>(e.g. Claude Desktop)"] -- "MCP (stdio)" --> Shim["dualcontrol-shim"]
    Shim -- "local socket<br/>(owner only)" --> App["Dual Control app<br/>runs as you: approvals,<br/>audit log, Stop"]
    App -- "runs as claude-agent,<br/>in a kernel sandbox" --> Agent["agent processes"]
    Agent --> Folder["one session folder"]
    App -- "ports the app opened" --> Serial["serial devices"]
    App -- "proxy + one approved<br/>device at a time" --> Net["allowed hosts /<br/>LAN device"]
```

You decide how much it can do on its own. You can approve every command, allow everything for an hour or two, or allow everything while the app is open. Some things are always blocked: `sudo`, eFuse writes, and anything touching credentials or the keychain.

A few other details:

- Network access goes through a proxy with a list of allowed hosts. To reach a device on your LAN, the assistant has to ask, and you approve that one device. It can't scan the network.
- Serial ports are opened by the app, not by the assistant directly.
- ESP-IDF is installed into a folder the assistant can read but not change, and flashing only works with that copy.
- The assistant can commit to git, but it never sees your keys. The app pushes its `claude/*` branches as you, signs the commits, and can open a pull request. It never pushes to the default branch.
- If the assistant needs something only you should do, like logging in somewhere, it asks you to take over the shared terminal.
- Every command, decision and connection is logged in the app and in a hash-chained audit log.

The [threat model](docs/THREAT-MODEL.md) explains what this protects against and what it doesn't. Please read it before you trust Dual Control with anything important.

## Tools

| Tool | What it does |
| --- | --- |
| `status` | Shows the approval mode, who holds the terminal and what is always blocked. |
| `guide` | Returns a short recipe with exact tool calls for one topic, such as flashing or printing. |
| `activity` | Returns the recent activity feed. |
| `run_command` | Runs one program (no shell) as the agent user, in the sandbox. |
| `job_status` | Shows a background job's state and the last lines of its output. |
| `job_cancel` | Stops one of the agent's background jobs. |
| `terminal_send` | Types into the shared terminal. |
| `terminal_read` | Reads what's in a shared terminal tab. |
| `request_takeover` | Asks you to take over the shared terminal, or withdraws that request. |
| `claude_code_start` | Starts Claude Code in the shared terminal, as the agent user. |
| `write_file` | Creates or replaces a file in the session folder. |
| `apply_patch` | Applies a unified diff to a file in the session folder. |
| `git_clone` | Clones an https repository into the session folder. |
| `git_init` | Creates a new git repository in the session folder. |
| `git_commit` | Commits as the agent, with hooks off. You push. |
| `git_sync` | Fetches the remote as you, then starts, rebases or fast-forwards a branch. |
| `net_allow_request` | Asks you to let the agent reach one device on your LAN. |
| `serial_list` | Lists serial ports with their USB ids. |
| `serial_open` | Opens a serial port. |
| `serial_read` | Returns what the device sent since the last read. |
| `serial_write` | Sends text or bytes to the device. |
| `serial_reset` | Resets the device into its firmware or bootloader. |
| `serial_close` | Closes a serial port. |
| `esp_idf_install` | Installs an ESP-IDF release into the protected toolchain folder. |

An AI reading this repository can start with [llms.txt](llms.txt) and the [agent guide](docs/AGENT-GUIDE.md).

## Tests

`swift test` runs 737 tests in 8 test targets. Most of them are in `DualControlCoreTests` (471), which covers the pure core: the policy engine, approvals, the audit log, the sandbox profiles and the tool definitions. The other seven targets test the macOS parts: the sandbox (168), the socket between the shim and the app (40), the network proxy and model relay (18), the audit files and settings (18), serial ports (12), the terminal view (7) and the shim end to end (3).

Some tests need things that only a Mac has:

- The sandbox tests start real processes under `sandbox-exec` as your own user, so the kernel enforces the profiles they check.
- Three shared-terminal tests drive a real tmux. Without tmux they're skipped, except in CI, where a missing tmux makes them fail.
- Two tests run commands as the real `claude-agent` user. They only run when `DC_REAL_AGENT_ROOT` points at a session folder, and are skipped otherwise.
- Two tests build Swift packages inside the sandbox. On a CI runner they slow down the timing tests next to them, so CI skips them unless `DC_BUILD_TESTS=1` is set.

The macOS-only targets compile to nothing on Linux, so a Linux `swift test` runs only the 465 core tests.

There are two workflows:

- [CI](.github/workflows/ci.yml), on every push to main and every pull request: swift-format lint and `swift test` in a Linux `swift:6.2` container, and a gitleaks scan of the full history.
- [macOS](.github/workflows/app.yml), on every push to main and on pull requests that touch the app, the sources or the tests: an unsigned Debug build of the app, and the full `swift test` on macOS 26 with tmux installed.

## Install

Dual Control runs on Apple silicon Macs with macOS 26 or newer.

1. Download Dual Control from [Releases](https://github.com/shahrukhahmedkhan/dual-control/releases) (a signed and notarised DMG, from 1.1.6 on). Drag it to Applications and open it. Or install the same DMG with Homebrew, from the project's own tap:

   ```sh
   brew tap shahrukhahmedkhan/tap
   brew install --cask dual-control
   ```

   Tapping adds the [tap repository](https://github.com/shahrukhahmedkhan/homebrew-tap) to Homebrew's list of sources; Homebrew asks you to do that yourself for any tap that isn't its own. Either way the app then updates itself. Before `brew uninstall`, run the app's [Setup… ▸ Uninstall…](#uninstall): Homebrew removes only the app, not the agent user.
2. Click **Set up**. The window lists every change first; macOS asks for your password once.
3. Click **Connect Claude Desktop**, check the change, then restart Claude Desktop.
4. Choose a folder under `~/Developer`. Ask Claude: "check Dual Control's status".

If something is wrong, the setup window says what and how to fix it. The same checks run in Terminal: `/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim doctor` for the app from the DMG, or `~/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim doctor` for one built with `tools/install.sh`.

A release updates itself: it checks once a day (or **Check for Updates…**) and installs only when you click. Claude Desktop needs a restart after an update only if the window asks for one. Details are in [docs/USING.md](docs/USING.md#updates).

The core needs nothing from Homebrew: the app carries its own tmux for the shared terminal. Python is needed only for ESP-IDF; click **Install Python** in the window to get a pinned, checked copy (or use Homebrew's). `gh` is needed only for pull requests.

### Building from source

With Xcode 26 or newer (Swift 6.2):

```sh
git clone https://github.com/shahrukhahmedkhan/dual-control.git
cd dual-control
tools/install.sh               # builds Release, installs ~/Applications/DualControl.app, opens Setup; no sudo
```

`tools/install.sh` checks the Mac, builds from the checkout, asks before it quits a running Dual Control, installs, verifies the signature and opens the app on Setup. It signs with your own Apple Development certificate if `DC_DEVELOPMENT_TEAM` is set to your Team ID, otherwise ad-hoc. An ad-hoc app has no Team ID, so it can trust its shim by your user ID only, and it does not load Sparkle. A build from source never updates itself: run the script again.

To work on it: `swift test` (some tests need tmux, `brew install tmux`, and use the real kernel sandbox), and `open App/DualControl.xcodeproj` to build the DualControlApp scheme; the shim and tmux are built into the app. The first app build downloads the tmux, libevent and jemalloc sources (pinned by SHA-256 in `App/embed-tmux.sh`) and builds tmux; later builds reuse it. `tools/check-bundled-versions.sh` shows the pinned versions next to upstream's.

### Uninstall

**Setup… ▸ Uninstall…** lists everything Set up and the app made, then removes it after one confirmation and one password prompt; your audit logs are kept in `~/Documents/Dual Control logs` unless you choose otherwise. If the app won't open, run `tools/uninstall.sh` (it uses the installed app's own helper, so it needs no Xcode). On macOS 26 the password prompt is not allowed to delete a user, so Uninstall keeps `claude-agent` hidden and ends with one step for you: run `sudo dscl . -delete /Users/claude-agent && for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; rmdir ~/Developer/.dual-control && break; done` in Terminal (the window has a Copy button for it; it asks for your password). It deletes only that user, then the folder `~/Developer/.dual-control`, which Uninstall emptied but macOS keeps until the user is gone; `rmdir` removes only an empty folder, and is tried once a second for up to 10 seconds because macOS lets the folder go a moment after the user. Until then that user has no password and no sudo rule, so it cannot log in or act. Details are in [docs/USING.md](docs/USING.md#uninstall).

Signed releases are built, notarised and checked on clean VMs with the scripts in [tools/release](tools/release/README.md). The maintainer runs them with their own Developer ID; CI never signs.

Day-to-day use is in [docs/USING.md](docs/USING.md). There are also guides for [Claude Desktop](docs/claude-desktop.md) and [ESP-IDF](docs/esp-idf.md), and more detail on the security setup in [docs/security.md](docs/security.md).

## Limitations

- macOS only, and one owner per Mac.
- The sandbox uses Seatbelt profiles through `sandbox-exec`, which Apple has deprecated. It works today, but it's the main reason for the planned move to VMs (see below). [docs/DESIGN.md](docs/DESIGN.md) explains why it was chosen, what happens if it stops working, and how a move to VMs could look.
- One session folder at a time, under `~/Developer`.
- Files the assistant writes are normal files. Read them before you run them yourself.
- The assistant can't discover devices on your network. You have to tell it the address.
- The assistant's programs check HTTPS certificates against macOS's own list (`/private/etc/ssl/cert.pem`). Certificates you added to your keychain yourself, such as a company proxy's, don't count for them.
- Early software: used daily on real hardware, with one user so far.

## Plans

- Let the assistant see what you did during a takeover, if you choose to share it.
- Device discovery done by the app, so you can pick a device from a list instead of looking up its IP.
- Support for other agents, not just Claude.
- A VM per project folder (Virtualization.framework), so the assistant can install and run whole toolchains without touching the host at all. The tradeoffs are in [docs/DESIGN.md](docs/DESIGN.md).

## Security

Please report security problems privately, as described in [SECURITY.md](SECURITY.md). Contributor notes are in [AGENTS.md](AGENTS.md). Install the hooks once with `pre-commit install` (gitleaks and swift-format lint).

## License

Apache-2.0 © 2026 Shahrukh Ahmed Khan. See [LICENSE](LICENSE), and [NOTICE](NOTICE) for third-party licenses.
