# Changelog

## 1.1.10

- Uninstall leaves no empty settings file behind on macOS 27.

## 1.1.9

- Dual Control now needs macOS 26 or newer. 1.1.7 keeps working on macOS 14 and 15, and Macs on those versions are
  not offered this update.
- Uninstall: the Terminal command that deletes `claude-agent` now also removes the emptied `~/Developer/.dual-control`
  reliably. macOS lets that folder go a moment after the user, so `rmdir` is tried once a second for up to 10 seconds.
- Uninstall leaves no app settings behind on macOS 27: they are deleted once more after the app quits.

## 1.1.7

- Security: the assistant's programs can no longer get macOS services to connect for them. Before, checking a
  certificate the assistant made could send data to any host, past the proxy and unlogged; opening a link could
  hand it to your browser. HTTPS is now checked against macOS's own certificate list, so certificates you added to
  your keychain yourself don't count for the assistant.

## 1.1.6

The first signed and notarised release. Everything since 1.0.x:

**Install and update**

- A signed, notarised DMG whose window shows where to drag Dual Control: onto Applications. Building from source is
  `tools/install.sh` (into `~/Applications`, no sudo).
- Updates: the app checks once a day, and from **Check for Updates…**, and installs only when you click. Updates
  are signed. 1.0.x has no updater, so you move to this version once by hand.
- When the app is updated while Claude Desktop is open, the old connector is told to restart Claude Desktop
  instead of calling a newer app it does not match.

**Setup**

- One setup window: one password prompt makes the hidden `claude-agent` user and its sudo rule. Then come
  **Connect Claude Desktop**, choosing the work folder and, on macOS 15 and newer, allowing Local Network. `doctor`
  checks it all.
- Works on a fresh macOS 26 Mac. If an earlier Set up stopped half-way, the next one finishes the user it left
  behind, and a user a person made is never changed.
- Set up checks that sudo's configuration is valid before it changes anything, and names the file at fault if
  not.
- If macOS runs the app from a temporary copy because it was not moved in Finder, the window says how to fix
  that.

**Uninstall**

- **Setup… ▸ Uninstall…** (or `tools/uninstall.sh`) lists everything Set up and the app made, then removes it
  after one confirmation and one password prompt. Audit logs are kept in `~/Documents/Dual Control logs` unless
  you choose otherwise. The repo and your project folders are never touched.
- On macOS 26 the password prompt may not delete a user. Uninstall then removes the sudo rule and everything
  else, keeps `claude-agent` hidden, and ends with one step for you, with a Copy button: run

  ```sh
  sudo dscl . -delete /Users/claude-agent && rmdir ~/Developer/.dual-control
  ```

  in Terminal. It deletes only that user, then the empty folder `~/Developer/.dual-control`, and asks for your
  password. macOS keeps that folder while the user exists, because the user's home was in it, so Uninstall empties
  it and leaves the folder itself to this command; `rmdir` removes only an empty folder. Until you run it,
  `claude-agent` has no password and no sudo rule, so it cannot log in or act, and Set up can use it again as it
  is. Where the password prompt does delete the user, the folder goes at once.
- Uninstall leaves nothing else behind: no `claude-agent` ACL entry is left anywhere in `~/Developer`, also on
  files inside your project folders, and the app's settings stay gone after it quits. Once Uninstall has started,
  the app makes nothing in `~/Developer/.dual-control` again. Files the agent made in your projects stay, and
  become yours. The app never asks for Full Disk Access.
- If something cannot be removed, Uninstall names each item, its owner and why, and never asks you to remove
  anything with `sudo rm`. Its lines are then saved to `~/Documents/Dual Control logs/Uninstall <time>.txt`, so
  they can still be read once the app is gone.
- Files the agent made that become yours never keep a set-user-ID or set-group-ID bit, and the agent can no
  longer set those bits at all.
- **Quit Dual Control** at the end of Uninstall quits the app.

**For the agent**

- A `guide` tool and [docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md): short recipes for flashing, serial, devices
  on the network, printing, git and pull requests, long jobs, takeover and Claude Code.
- tmux is part of the app, and the Python that ESP-IDF needs is installed when it is first needed.

**Inside**

- The connector (`dualcontrol-shim`) lives inside the app, and Debug and Release builds keep separate data.
- The Activity feed and takeovers are tidied up between sessions.
