# PS5 Mount (`dorneles.ps5-mount`)

Omarchy bar plugin to mount and safely unmount PlayStation 5 FTP storage locally using `rclone` and `fuse3`, with saved profiles, LAN auto-discovery, and full keyboard navigation.

## Prerequisites

Install the required packages on Arch Linux / Omarchy:

```bash
sudo pacman -S rclone fuse3
```

Optional tools used for convenience features (installed by default in Omarchy):

- `libsecret` (`secret-tool`) — stores custom non-anonymous FTP passwords in the desktop keyring.
- `wl-clipboard` (`wl-copy`) — copies the local mount path to the clipboard.
- `xdg-utils` (`xdg-open`) — opens the mounted folder in the file manager.
- `iproute2` (`ip`) — discovers local private subnets when using **Find PS5 on LAN**.

## Installation

Install and enable the plugin on the Omarchy bar:

```bash
omarchy plugin add https://github.com/jvlianodorneles/ps5-omarchy --enable
```

By default it is placed in the `right` bar section (or pass `--section <left|center|tray|right>`). To update later:

```bash
omarchy plugin update dorneles.ps5-mount
```

## Features

- **Bar icon & status**: Shows idle, active mounted (green badge), remote-offline warning (amber badge), busy/VFS-syncing pulse, and recent error states. Optional compact bar label (`showLabel`).
- **One-click / keybind mount & unmount**:
  - Left-click opens the panel.
  - Middle-click mounts or safely unmounts (`fusermount3 -u`) the active profile.
  - Right-click opens the mounted folder (when mounted) or jumps to profile configuration.
- **Saved & duplicated profiles**: Save multiple configurations (e.g., `etaHEN` on port `1337`, `ftpsrv` on port `2121`, Wi-Fi vs. Ethernet IPs) with custom local folders inside `~/`, one-click profile duplication, and optional auto-mount when the PS5 comes online.
- **LAN auto-discovery**: On-demand scan for active PS5 FTP servers on ports `1337` and `2121` across the local subnet.
- **PS5 quick shortcuts & terminal**: When mounted and reachable, displays one-click pills for existing PS5 directories (`/data`, `/usb0`, `/usb1`, `/ext0`, `/ext1`, `/app`) plus an **Open in terminal** button.
- **Safe unmounting & health guard**:
  - Checks `rclone` VFS metadata (`vfsMeta`) for pending dirty writes before running `fusermount3 -u`, preventing interrupted background transfers.
  - Detects when the PS5 goes offline while still mounted and warns before browsing so file managers do not hang.
  - Requires explicit confirmation before running lazy unmount (`fusermount3 -uz`).
- **Keyboard shortcuts inside panel**:
  - `↑` / `↓` + `Enter` — navigate and activate items
  - `m` — mount / unmount active profile
  - `o` — open mounted folder
  - `g` — open mounted folder in terminal
  - `c` — copy mount path
  - `t` — test TCP connection to FTP port
  - `s` — edit active profile
  - `n` — create new profile
  - `Esc` — cancel / close

## Hyprland Keybind (Optional)

Bind a shortcut in `~/.config/hypr/bindings.conf` to toggle the panel from anywhere:

```ini
bindd = SUPER ALT, P, Toggle PS5 Mount panel, exec, omarchy-shell dorneles.ps5-mount toggle
```

## Localization

Strings follow Omarchy's active language live (including RTL mirroring for Arabic and Urdu) via `Commons.Translations` and ship by default for:

- English (`en`)
- Mandarin Chinese (`zh-CN`)
- Hindi (`hi`)
- Spanish (`es`)
- French (`fr`)
- Modern Standard Arabic (`ar`)
- Bengali (`bn`)
- Portuguese (`pt`, `pt-BR`)
- Russian (`ru`)
- Urdu (`ur`)

## Files & State Written

- `~/.local/state/dorneles.ps5-mount/config.json` (mode `0600`, inside `0700` directory) — saved profiles and active profile selection (no passwords stored here).
- `~/.cache/dorneles.ps5-mount/vfs/<profileId>/` (mode `0700`) — private `rclone` VFS cache directory used to track pending write flushes safely.
- `$XDG_RUNTIME_DIR/dorneles.ps5-mount/rclone-<profileId>.conf` (mode `0600`, inside `0700` directory) — temporary `rclone` FTP configuration created while mounting and removed on unmount.
- Desktop keyring (`secret-tool` under `service=dorneles.ps5-mount`) — stores custom FTP passwords only when a non-anonymous password is saved.

## Removing

To disable and remove the plugin from Omarchy:

```bash
omarchy plugin remove dorneles.ps5-mount
```

Before removing, unmount any active PS5 folder (`fusermount3 -u ~/ps5`).

`omarchy plugin remove dorneles.ps5-mount` removes the plugin directory (`~/.config/omarchy/plugins/dorneles.ps5-mount/`) and its bar entry. The following user data persists across removal unless you delete it yourself:

- Saved profile configuration in `~/.local/state/dorneles.ps5-mount/config.json`
- Private VFS cache in `~/.cache/dorneles.ps5-mount/`
- The local mount directory (e.g., `~/ps5`)
- Any custom FTP password entries stored in the desktop keyring (`secret-tool clear service dorneles.ps5-mount`)
