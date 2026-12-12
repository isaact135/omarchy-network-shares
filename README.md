# Network Shares

An [Omarchy](https://omarchy.org) shell plugin that lets you mount, browse, and
manage SMB/CIFS network shares directly from the bar.

![kind: bar-widget](https://img.shields.io/badge/kind-bar--widget-blue)

![The share panel with one mounted share](assets/screenshot.png)

## Features

- Bar icon indicating when one or more shares are mounted (left-click toggles
  the panel; right-click refreshes mount state).
- Panel listing all saved shares, their mount state, and total mounted count.
- Add / edit / remove share definitions (label, server, share, domain, user).
- One-click mount / unmount via `gio mount` (gvfs).
- Browse a mounted share's directory listing in-panel, and open it in your
  file manager.
- Optional auto-mount on shell start, with a configurable retry interval.
- Passwords are stored in the session keyring
  (`org.gnome.keyring.NetworkPassword`) and never placed on the command line
  or in the share URI.

## Installation

```bash
omarchy plugin add https://github.com/isaact135/omarchy-network-shares.git --enable
```

Or install by hand: clone this repo into
`~/.config/omarchy/plugins/isaact135.network-shares/`, run
`omarchy-shell shell rescanPlugins`, then `omarchy plugin enable isaact135.network-shares`.

## Removal

```bash
omarchy plugin remove isaact135.network-shares
```

Or remove by hand: run `omarchy plugin disable isaact135.network-shares`,
delete `~/.config/omarchy/plugins/isaact135.network-shares/`, and run
`omarchy-shell shell rescanPlugins`.

To also delete saved share definitions, remove `~/.config/omarchy/smb/shares.json`.
Any stored SMB passwords can be cleared from your session keyring with
`secret-tool clear xdg:schema org.gnome.keyring.NetworkPassword protocol smb server <server> user <user>`.

## Requirements

All dependencies (`gvfs-smb`, `libsecret`, `xdg-utils`) ship with Omarchy by
default — no extra packages to install.

## Configuration

The widget exposes two settings via `omarchy bar set isaact135.network-shares <key> <value>` (or inline under `bar.layout` in `~/.config/omarchy/shell.json`; enable/disable the plugin under Setup → Plugins):

| Key                 | Default | Description                                  |
|---------------------|---------|----------------------------------------------|
| `refreshIntervalSec`| 5       | Mount-state poll while the panel is open (s) |
| `autoRetrySec`      | 60      | Auto-mount retry interval (s)                |

Share definitions are stored per-user in
`~/.config/omarchy/smb/shares.json`; credentials live in the session keyring,
not in that file.

## IPC

The plugin registers the `isaact135.network-shares` shell IPC target:

```bash
omarchy-shell isaact135.network-shares toggle          # open/close the panel
omarchy-shell isaact135.network-shares list            # JSON array of shares + mount state
omarchy-shell isaact135.network-shares mount <id>      # mount a share
omarchy-shell isaact135.network-shares unmount <id>    # unmount a share
omarchy-shell isaact135.network-shares refresh         # re-poll mount state
```

## License

[MIT](LICENSE)
