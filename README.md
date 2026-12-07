# sxott.wgpvpn — WireGuard / AmneziaWG control panel

An Omarchy shell plugin: discovers WireGuard and AmneziaWG client configs,
toggles each VPN up/down from the bar, and manages per-VPN extra routes
(including LAN bypass routes).

![The panel with an active VPN: root-hooks and full-tunnel-plus-bypass badges, tunnel address and traffic, the route manager with a bypass route, and the post-toggle status listing the root hook commands that ran](preview.png)

## Install

```sh
omarchy plugin add https://github.com/Sxott-93/omarchy-wgpvpn.git --enable
```

## Requirements

- **AmneziaWG VPNs** — `amneziawg-tools` (the `awg-quick` binary).
- **Plain WireGuard VPNs** — `wireguard-tools` (`wg-quick`);
  `amneziawg-tools` works for these too.

Which tool is available is detected automatically when the panel opens and
re-checked on every scan, so installing a tool later is picked up without a
restart. A VPN whose required tool is missing shows a hint on its row and
its toggle is disabled.

- A polkit agent (standard on desktops). No custom polkit rule is needed —
  each toggle gets one ordinary password prompt.

## Usage

- **Click the key icon** in the bar to open the panel. The icon is tinted
  while any configured VPN is up.
- **Toggle a VPN** with the switch on its row. The row shows the tunnel
  address while up, plus a badge for where generic traffic goes:
  *full tunnel*, *LAN bypass*, or *full tunnel + N bypass(es)* when
  the profile carries bypass routes.
- **Root hooks** — a config with `PreUp`, `PostUp`, `PreDown` or `PostDown`
  lines opens a confirmation dialog listing every command that will run as
  root before the toggle. A remember box skips later dialogs for that
  profile; any config edit brings the dialog back. Details under *What the
  privileged helper checks*.
- **Manage routes** — click the ▸ (or the row). Add a CIDR like
  `192.168.1.0/24`; with *bypass LAN* on, that CIDR is routed around the
  tunnel via your regular network interface (off = through the tunnel).
  Stored routes are listed under the VPN and can be deleted individually.
- **Scan for configs** — the ↻ button in the panel header (or the button in
  the empty panel) rescans `~/.config/amnezia/`, `~/.config/wireguard/`,
  `/etc/amnezia/`, `/etc/wireguard/`. Found configs can be added to the list.
- **Refresh status immediately** — middle-click the bar icon (otherwise it
  refreshes every 30 s).
- **Escape** or a click outside closes the panel; with a dialog open, the
  first Escape cancels the dialog instead.

## Uninstall

```sh
omarchy plugin remove sxott.wgpvpn
```

State lives in `~/.local/share/omarchy-wgpvpn/` and can be deleted by hand.
Routes applied by an up VPN disappear with the interface on down/reboot.

## How it works

- Config files are used **in place, never modified**. Your VPN's interface
  name is the config file name (`sxott.conf` → `sxott`). The privileged
  child runs against a temporary root-only snapshot of the verified bytes
  in `/run/omarchy-wgpvpn/`, named `<name>.conf` because the quick tool
  derives the interface name from the file name. Its create is atomic per
  name, so a second concurrent toggle is refused. The snapshot is deleted
  when the child returns.
- AmneziaWG configs are recognized by their AmneziaWG-specific
  `[Interface]` parameters; everything else is treated as plain WireGuard.
- The only privileged step is one `pkexec` helper invocation per toggle:
  it runs the appropriate `*-quick` up/down for that VPN and applies or
  removes your routes by prefix. A pre-existing route that shares your
  prefix is replaced on up and removed on down. No daemons, no services,
  nothing installed.
- Routes the plugin applied are recorded in `/run/omarchy-wgpvpn/` (tmpfs)
  so a down removes precisely what an up added. A down runs the quick tool
  first: if the quick tool fails while the interface is still up, your
  routes and record stay in place.
- Removing a VPN that is up is refused, in the panel and in the command
  line. Bring it down first, so an interface is never orphaned from the
  list.

## What the privileged helper checks

The helper runs as root, so it re-checks the inputs it is given instead of
trusting the desktop session:

- **The `*-quick` binary** must be a root-owned regular file that is not
  writable by group or others, and it must be executable. Its directory is
  not restricted, so an install outside your package manager still works.
  A binary you own, or one anyone else could rewrite, is refused. Root would
  otherwise run code that the password prompt did not describe.
  The binary is opened once and the checks run on that open file descriptor;
  the child is executed through the descriptor, so the file that runs is the
  file that was checked, even if the pathname is swapped in between.
- **The config content.** The hash is mandatory: a toggle without it is
  refused. The panel passes the sha256 of the config it listed and you
  approved; the helper reads the config once, through one open descriptor,
  and refuses if the bytes on disk differ. The child then runs against a
  root-only snapshot of those exact bytes, so a change between
  verification and execution, even an in-place rewrite, cannot alter what
  runs. On a refusal the panel drops the remembered approval, so the next
  toggle shows the commands again even when the change was only a comment.
- **Config hook commands.** `wg-quick` and `awg-quick` run the `PreUp`,
  `PostUp`, `PreDown` and `PostDown` lines of a config as root. The plugin
  keeps working with those configs and asks first. Toggling a VPN whose
  config has hooks opens a dialog listing every command that will run as
  root, and nothing is executed until you confirm. The password prompt on
  its own does not show them: it only says that a program will run as
  another user. Confirmed with the button or Enter; Escape or the left
  button cancels, and Cancel is the resting choice so a stray Enter does
  not run anything. A VPN with hooks also shows a **root hooks** badge in
  the panel, and hovering it reads the commands out. The dialog lists only
  the `[Interface]` hook directives, with the value exactly as written in
  the file: awg-quick strips inline comments from what it runs and
  wg-quick does not, so the shown value is a superset of both. The shown
  list and the approved hash come from one read of the file. After a toggle the status line records the hook
  commands that ran, one per line. It reports them whenever the child
  started, so a failed down that already ran PreDown is recorded too. The
  dialog also offers a remember box: approving stores the exact command
  list for this profile and skips the dialog on later toggles. Any edit
  to the config's hooks makes the stored list differ and brings the
  dialog back. The gate also notes when the config differs from the bytes
  of the last successful run, so a change made while the panel was closed
  is disclosed the next time the dialog opens. Confirming without the
  remember box drops a stored approval. Treat a config you did not write
  as untrusted.
- **The VPN name** must be a usable interface name: at most 15 characters,
  the quick tool's limit. This also keeps the route records under
  `/run/omarchy-wgpvpn/` inside that directory.

## Tests

`python3 helper-test.py` runs the helper and store tests. No root and no
network: the `ip` and quick tools are stubbed. The tests cover the name
rules, hook disclosure including lowercase section headers and hook lines
with embedded breaks, hash enforcement, snapshot cleanup, SIGTERM
forwarding to the child, and the remove-while-up refusal.

## License

MIT — see `LICENSE`.
