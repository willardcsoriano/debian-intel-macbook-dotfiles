## Overview

My personal config for the workstation I sit at: a Debian XFCE MacBook that has been through debian-intel-macbook-post-install. One clone and one command set it up. It isn't for headless machines (see [Scope](#scope)). It holds only what is mine: touchpad speed, bash additions, SSH client defaults, VS Code Remote-SSH settings, and my troubleshooting aliases for SSH and the dev VM. MacBook hardware support (keyboard, trackpad feel and resume fix, suspend, Broadcom wifi driver, webcam) lives in the public [debian-intel-macbook-post-install](https://github.com/willardcsoriano/debian-intel-macbook-post-install) toolkit, which this repo assumes is already run. Both are part of the [debian-intel-macbook-guide](https://github.com/willardcsoriano/debian-intel-macbook-guide) series, where this repo is an optional example of a personal layer after Step 2, not a step every reader needs. Server and dev-VM setup lives in debian-server-baselines. Settings are applied at the driver level where possible, so they survive login and hibernate/resume.

```sh
gh repo clone willardcsoriano/debian-intel-macbook-dotfiles ~/repos/dotfiles && ~/repos/dotfiles/install.sh
```

It installs from a clone, so what is installed is exactly what is checked out. Re-run `install.sh` after a `git pull` to pick up changes. Settings apply immediately — no logout needed. It ends with a short report: what it installed, and anything left for you (a new terminal, or a re-login when the touchpad speed could not be applied live). If a step fails, the report names the step it stopped in; every step is safe to run again.

---

## Table of Contents

- [Overview](#overview)
- [Scope](#scope)
- [What's included](#whats-included)
  - [Touchpad](#touchpad)
  - [VS Code Remote-SSH](#vs-code-remote-ssh)
  - [SSH client defaults](#ssh-client-defaults)
  - [Shell (bash)](#shell-bash)
  - [Troubleshooting aliases](#troubleshooting-aliases)
  - [Microsoft Teams](#microsoft-teams)
  - [Steam](#steam)
  - [Viber](#viber)
- [Requirements](#requirements)
- [How it works](#how-it-works)
  - [The install record and `--check`](#the-install-record-and---check)
- [Adding more configs](#adding-more-configs)
- [The public copy](#the-public-copy)
- [Contributing](#contributing)

## Scope

**Target: the screened workstation.** This repo is the personal layer for the machine I sit at, a Debian XFCE MacBook after debian-intel-macbook-post-install. Most of it needs a desktop session: the touchpad, VS Code's desktop settings, the clipboard tools, Steam, Viber, terminal tabs, and the hooks that run on wake. Only the bash additions and the SSH client defaults would mean anything on a headless machine, and the headless machines I use (the dev VM, servers) get their shell, tmux and server setup from debian-server-baselines. Installing this there too would put two repos in charge of one user's config. So `install.sh` refuses to run where no desktop session is installed (no session in `/usr/share/xsessions`), rather than half-installing. It checks the installed sessions, not `$DISPLAY`, so running it over SSH into the laptop still works; and not `systemctl get-default`, which reports `graphical.target` on the headless dev VM too.

- Rejected: a profile-aware `install.sh` with a headless mode. It would duplicate what debian-server-baselines owns, for two files, in an installer path with no machine to test it on.
- What would change it: a second workstation of another kind, or a headless machine I work on directly that needs the bash additions or SSH defaults. Then that part moves out deliberately.


## What's included

### Touchpad

- **Max acceleration speed** — cursor feels snappy from first login
- Configured at the libinput driver level — persists across hibernate/resume, not just login
- Tap-to-click, natural scrolling, two-finger right click and the fix for the trackpad going dead after lid open come from debian-intel-macbook-post-install; this file is numbered after its `30-` one, so it only adds the speed on top

### VS Code Remote-SSH

Turns on VS Code's own reconnect handling for Remote-SSH sessions instead of leaving it on defaults.

- **Connect timeout raised to 60s**: `remote.SSH.connectTimeout` is how long VS Code waits for the whole connect, the ssh login plus starting its server on the remote, + 2s. 60 covers logins over a lossy long-haul link, where the old 15 (a 17s window) failed while plain `ssh` still worked (see `debian-server-baselines/docs/reports/dev-vm-ssh-banner-timeout-cascade.md`). This setting is what counts for VS Code. A `ConnectTimeout` would override it only if written directly in `~/.ssh/config`, because the extension doesn't follow `Include`, so the one in `ssh/defaults.conf` doesn't reach it. Run `vscode-ssh-budget` to see the value VS Code will use. Cost: a dead host takes up to a minute to report failure in VS Code.
- **Local server enabled** — `remote.SSH.useLocalServer` lets VS Code manage a local proxy process for cleaner reconnects
- Merged into `~/.config/Code/User/settings.json` without touching your other settings

### SSH client defaults

Shared `Host *` defaults live in [`ssh/defaults.conf`](ssh/defaults.conf): keep-alives, `ConnectionAttempts 5`, `ControlMaster`, and `ConnectTimeout 30`. That last one was raised from 15 after fresh logins over lossy mobile data took up to 18.3s. It applies to plain `ssh` only: VS Code Remote-SSH doesn't follow `Include`, so it never sees this file, and it passes its own `-o ConnectTimeout` from `remote.SSH.connectTimeout` (see the VS Code section above). The cost: `ssh` to a host that silently drops connections takes longer to give up.

- Installed to `~/.ssh/config.d/dotfiles-defaults.conf` and included at the **end** of `~/.ssh/config`, behind a `Match all`. ssh keeps the first value it finds, so any host-specific setting above it (or in an included file such as `config.local`) still wins.
- Idempotent: the `Include` is appended once. An existing `~/.ssh/config` is never rewritten, only appended to.
- On a machine that already has these options in a hand-written `Host *` block at the top, delete that block after installing, or it keeps overriding the tracked file.

### Shell (bash)

Real personal shell additions — tracked in [`bash/exports.sh`](bash/exports.sh) instead of living only in `~/.bashrc` on one machine.

- `nvm`/`pnpm` setup, and the `~/.local/bin` PATH entry this repo's own aliases depend on
- `cockpit-on`/`cockpit-off`, `netdata-on`/`netdata-off`, `adminui-on`/`adminui-off` — SSH tunnel aliases for a VPS's admin UIs
- One `ssh-agent` for every shell of a login, so a key's passphrase is typed once: `AddKeysToAgent` (in `ssh/defaults.conf`) stores the key in it the first time you use it, and it empties when you log out or restart. A desktop login (XFCE) already starts the agent, so this only steps in when a shell can't reach one (a text-console or SSH login), and then starts it on a fixed socket that every later shell finds. Tests: `bash bash/exports.test.sh`
- Installed by `install.sh` to `~/.config/dotfiles/exports.sh` and sourced from `~/.bashrc` via a guarded block appended once — same idempotent pattern as the SSH `Include` above

### Troubleshooting aliases

Installed to `~/.local/bin/` by `install.sh`. **Don't know which one to run? Run `recon` first** — it checks everything below plus the `dev` VM and tells you exactly what to run next. It works fully offline (no network, no agent) since it only reads local state, which is the point: it exists because of an incident where the network itself was down and there was no way to ask anything what to run.

Wifi and Bluetooth recovery (`fix-wifi`, `fix-wifi --radio`, `fix-wifi --bluetooth` and the `wifi-watchdog` service) come from `debian-intel-macbook-post-install`; its `docs/wifi-recovery.md` says which to run when. `recon` still checks wifi and points there.

Quick reference if you'd rather skip straight to a fix:

| Symptom | Run |
|---|---|
| Not sure / want a diagnosis first | `recon` |
| SSH or VS Code Remote-SSH hanging (not erroring, just hanging) | `fix-ssh` |
| VS Code Remote-SSH won't reconnect, or a new window won't connect while another still works | `fix-ssh --vscode [host]` (default `dev`) |
| Local VS Code window frozen / "Close, Reopen" hang loop | `reset-vscode` |
| Is this network good enough for Remote-SSH? (slow wifi, hotspot, travelling) | `check-net` |
| `dev` VM unreachable or acting up | `check-dev` |
| Copy text out of tmux on `dev` (automatic once installed; by hand when the watcher is down) | `devclip` |
| Get into a tmux session on `dev` (or back into one after the terminal dropped) | `dev SESSION` or `dev REPO` (Tab completes both; any unique repo prefix works) |
| Open a Claude Code agent for every local project, one tab each, in one window | `agents` |

- **`recon`** — runs every check below (wifi, SSH `ControlMaster`, VS Code lock, link to `dev`, `dev` VM) in one pass and prints a diagnosis with the exact alias to run for whatever it finds. Advisory only, never takes action itself. Exits non-zero if it found anything.
- **`dev`** — one step from a laptop terminal into tmux on `dev`, and it never creates a session unless you ask. `dev SESSION` attaches to the session with exactly that name. `dev REPO` (Tab completion or any unique prefix, e.g. `dev thes`) shows a menu for `~/repos/REPO`: each session working there, whatever it is called (a session counts when one of its panes is in that folder), `n` for a new session under the next free name (`REPO`, `REPO-2`, ...), `s` for a plain shell in the folder that ends when you leave, and `q` to cancel. Enter takes the obvious choice: the one session if there is exactly one, the plain shell if there are none; with several you pick a number. Each choice is a single key, acted on at once, and keys that are not a choice (arrows, Esc, Tab) are ignored rather than echoed; a repo with more than nine sessions falls back to typing the number and Enter. `dev REPO N` goes straight to session `REPO-N` if it exists. `dev -n REPO [N]` creates without the menu. With no argument it opens tmux's session picker. An ambiguous or unknown name is refused with the candidates, never guessed. When the link drops (ssh exits 255) it reconnects and reattaches by itself, backing off up to 30s. While it waits, the terminal is back to normal, so the scroll wheel scrolls instead of typing arrow keys, and anything typed is dropped rather than sent to `dev` on reconnect. Detaching (Ctrl+B, then D) or exiting the session ends it. Ctrl-Z is ignored, so a stray press while the link is down or reconnecting can no longer pause `dev` in the background (once connected it still reaches the program on dev). It bypasses `ControlMaster`, so a master frozen by suspend can't trap the reconnect.
- **`fix-ssh`** — cleans up stale local `ControlMaster` sockets left behind by a bad disconnect, and closes masters that still look alive but can't carry a session. `ssh -O check` passes a master frozen by laptop suspend, and would pass one whose remote end has stalled, so `fix-ssh` also opens one real session through each live master and closes any that can't start one within 10s. Safe to run reflexively: only a timeout counts against a master, so a working one is left alone.
- **`fix-ssh --vscode [host]`** (default host: `dev`) — force-kills every `vscode-server` process on the given remote host and lets a fresh one spawn on reconnect. Not safe in the same way as the bare form — it drops any currently-connected window too, not just orphaned ones, since there's no remote-side way to tell the difference. Reach for this when VS Code Remote-SSH won't reconnect, a new window won't connect while an existing one still works, or memory looks pinned by piled-up `vscode-server` processes. Don't use it for a slow link: if its own login takes half of Remote-SSH's budget or more, it warns that the link is the problem and points at `check-net`. See `debian-server-baselines/docs/agent-host.md` ("e. VS Code server reaper") for the incidents this covers.
- **`reset-vscode`** — kills local VS Code processes and clears the stale singleton lock/IPC sockets they leave behind, which is what causes the "Close, Reopen" hang to recur even after reopening. Relaunches VS Code afterward unless run as `reset-vscode --no-relaunch`. The incident behind it: [notes/vscode-close-reopen-hang.md](notes/vscode-close-reopen-hang.md).
- **`check-net [host]`** (default host: `dev`) — grades whether the current network can carry VS Code Remote-SSH. Pings your router, the internet and the host at the same moment, sends one session through any open shared connection (`ControlMaster`) to catch one that has stalled (only a timeout counts as a stall), and times up to three fresh SSH logins. It stops at the first failure, because each failed login is a `PerSourcePenalties` charge on the server and a second one could earn the refusal being diagnosed. It grades the slowest login plus VS Code's server setup time, as measured on its last successful connect (`vscode-ssh-budget --last-connect`), against Remote-SSH's connect window. It then prints GOOD, MARGINAL, POOR or UNREACHABLE and, when the link isn't good, names the hop at fault. It usually takes 20–40s, and a few minutes on a very slow link. It never prints the host's address and never takes action. It exits non-zero unless the verdict is GOOD and the shared connection is working or absent. Tests: `bash scripts/check-net.test.sh`.
- **`vscode-ssh-budget [host]`** (default host: `dev`) — prints how many seconds VS Code Remote-SSH will wait for a connect to the host before `Connecting with SSH timed out`. That window covers the ssh login and starting VS Code's server on the remote. It mirrors the extension's own rule: `remote.SSH.connectTimeout` (15 when unset), replaced by a `ConnectTimeout` that `~/.ssh/config` itself gives the host, then + 2s. The extension doesn't follow `Include`, so a `ConnectTimeout` in an included file (like this repo's defaults) doesn't count, even though `ssh -G` shows it. It follows the extension's quirks, not ssh's. Directive names are case-sensitive, so a lowercase `connecttimeout` reaches ssh but not VS Code. `?` in a pattern matches zero or one character. `Match` blocks are evaluated for `all`, `host`, `originalhost`, `user` and `localuser`. It refuses to guess on a malformed value or a `ConnectTimeout` under `Match exec`/`final`. It also checks itself against VS Code's own log: when the latest `Using connect timeout of N seconds` for the host is newer than the config and disagrees, it prints the logged value and warns that the extension's rule has changed. `--last-connect` prints the server-setup time of the newest successful connect. `check-net`, `check-dev` and `fix-ssh --vscode` all grade logins against this number. Tests: `bash scripts/vscode-ssh-budget.test.sh`.
- **`check-dev`** — advisory-only health check for the `dev` VM. Distinguishes a local `ControlMaster` zombie from `dev` actually being down, and reports which of the known `dev`-side failure mechanisms (Docker crash-loop, `vscode-server` pileup) matches, if any. See `debian-server-baselines/docs/reports/dev-vm-ssh-banner-timeout-cascade.md` and `debian-server-baselines/docs/agent-host.md`. A slice near its memory ceiling or full swap is reported as pressure only when RAM is also short or tasks are stalling on memory (PSI): swap is judged by the system-wide PSI, the slice by its own cgroup PSI; otherwise it prints a NOTE and recommends nothing. If a limit is near and the relevant PSI can't be read, it can't tell idle from pressure, so it says so, points at the manual `cat` and exits non-zero rather than guessing idle. Tests: `bash scripts/check-dev.test.sh`.
- **`agents`** — opens one XFCE Terminal window with a tab per project under `~/repos`, each titled with the project's name and running Claude Code in that folder, so work starts in the repo it belongs to rather than whichever session is open. A project is any folder there that is a git repository or holds a `CLAUDE.md`, found on every run, so a new clone gets a tab with no edit here. Each tab continues that folder's last conversation (`agents --fresh` starts new ones), and a project that already has a Claude Code process of yours working in it is skipped, so running it twice never puts two sessions in one checkout. When Claude exits, the tab stays open as a shell in the folder. `agents --list` shows the projects and which already have an agent, and opens nothing. `AGENTS_ROOT` points it at another folder. Tests: `bash scripts/agents.test.sh`
- **`devclip`** — puts text from `dev` on this machine's clipboard, which XFCE Terminal can't do: it drops the code tmux sends to hand a copy to the terminal. **`devclip watch`** does it for every copy, as a user service (`devclip-watch.service`, started at login): copy anything in tmux on `dev`, by drag or in Claude Code, and it is on this clipboard. By hand: `devclip` takes the last tmux copy, `devclip claude` the last Claude Code `/copy`, and `devclip SESSION [LINES]` a tmux session's window plus LINES of history (default 2000). Every copy loses its control characters (escape sequences included) and the invisible ones that disguise a command, so a paste can't run or hide anything, and each incoming copy shows a brief notice. `DEVCLIP_HOST` picks another host. How it works, and what to check when a copy doesn't arrive: [notes/dev-clipboard.md](notes/dev-clipboard.md). Tests: `bash scripts/devclip.test.sh`
- **`clip-guard`** — puts the clipboard back when Xfce Terminal's Copy (Cmd+C there) empties it with nothing selected, which is what pressing Cmd+C after selecting in tmux on `dev` does. A user service (`clip-guard.service`, started at login). Any other app emptying the clipboard, such as a password manager clearing a password, is left alone. Why: [notes/dev-clipboard.md](notes/dev-clipboard.md). Tests: `bash scripts/clip-guard.test.sh`

### Microsoft Teams

Use the Teams web app at `teams.microsoft.com` in Chromium, which `debian-intel-macbook-post-install` installs and recommends: the unofficial `teams-for-linux` desktop client breaks the camera at the start of a call (see that repo's `docs/teams-for-linux-camera.md`). In Firefox, Teams joins calls with no camera or video at all; why, and the stopgap if Chromium isn't to hand: [notes/teams-web-firefox-camera-blank.md](notes/teams-web-firefox-camera-blank.md).

### Steam

Two fixes for the Debian `steam-installer` package on this XFCE setup, both applied by `install.sh` when `/usr/games/steam` exists:

- **A progress bar while Steam updates itself.** Steam's updater opens no window here: it picks its text-only UI (`Using update UI: console` in `~/.steam/root/logs/updateui_child.txt`) on every launch, so a large update after weeks away looks like Steam doing nothing for many minutes. `steam-launch` starts Steam and mirrors that log in a zenity progress bar. The bar appears only when there is an update and closes when it ends, or when Steam exits first. Closing it by hand only hides it. With Steam already running, it passes the request straight to Steam. The menu entry `Steam` (`~/.local/share/applications/steam.desktop`, replacing the package's `Install Steam`) runs it with an absolute path, because the desktop session's PATH has no `~/.local/bin`, and it still opens `steam://` links. Tests: `bash scripts/steam-launch.test.sh`.
- **The `en_US.UTF-8` locale.** Steam asks for it by name and otherwise falls back to the C locale (`setlocale('en_US.UTF-8') failed` in `console-linux.txt`), which can garble titles in other scripts. `install.sh` generates it alongside the system's own locale, which it leaves unchanged.

### Viber

After a sleep, Viber shows it is online but messages fail to send until it is restarted. During the sleep, Viber's server drops its connection, but Viber is frozen and isn't told. On waking it keeps using the dead connection until TCP keepalive gives up, which with the kernel's defaults takes many minutes.

`viber-reconnect` closes Viber's open connections after every wake, so Viber sees them drop and reconnects at once, without restarting. It first waits up to 30s for a network connection, so the reconnect has one to use. It finds Viber's connections by the program each process runs (`/opt/viber/Viber`), not by its name, and leaves every other program's connections alone.

`install.sh` installs it to `/usr/local/sbin`, with `viber-reconnect.service`, a root unit tied to `sleep.target` that starts the script as the system wakes. The script runs as its own unit (`viber-reconnect-wake`), so its network wait never holds up a sleep. Root is needed because only root can close another program's connections (`ss -K`). The unit is installed only where Viber is, and removed with the script if Viber goes. To see when it last ran: `systemctl show -p ExecStop viber-reconnect.service`; what it closed: `sudo journalctl -u viber-reconnect-wake`. Tests: `bash scripts/viber-reconnect.test.sh`.

---


## Requirements

- A Debian XFCE workstation that has been through [debian-intel-macbook-post-install](https://github.com/willardcsoriano/debian-intel-macbook-post-install), with a graphical session installed: `install.sh` refuses to run without one (see [Scope](#scope))
- X11 with the libinput driver
- `gh` (or plain `git`) to clone it
- `python3` (only needed for the VS Code settings merge; skipped with a warning if absent)

## How it works

`install.sh` copies files from the checkout it sits in, so what gets installed is exactly what is checked out. `bash scripts/install.test.sh` runs it against a throwaway home and fake `/etc` and checks every file lands. System files it places:

| File | What it does |
|------|-------------|
| `/etc/X11/xorg.conf.d/40-libinput-touchpad.conf` | Sets the touchpad speed at the libinput driver level — applies on every X start and device reconnect |

For `vscode/settings.json`, `install.sh` doesn't overwrite the destination file — it merges the two keys into your existing `~/.config/Code/User/settings.json` via `python3`, leaving any other settings you already have in place. VS Code allows comments in that file and a rewrite would drop them, so when it has comments `install.sh` leaves it untouched and lists any missing settings for you to add by hand.

### The install record and `--check`

Installed files are copies, so the machine can drift from the repo. `install.sh` records every file it places in `~/.local/state/dotfiles/manifest`: where it went, which repo file it came from, and both files' hashes. That record does three jobs:

- **Removal.** A file an earlier run installed and this run no longer does (a script dropped or renamed in the repo, or the Steam entry once Steam is gone) is removed, and a user service is stopped and disabled first. If it was changed on this machine since, it is kept and the closing report says so.
- **Local edits survive.** A copy edited on this machine is still replaced by the repo's version, but your version is kept under `~/.local/state/dotfiles/local-edits/` and the report says where.
- **`install.sh --check`.** It reports, without changing anything or asking for sudo, every installed file that is missing, edited here, older than the repo, gone from the repo or copied in by hand without an install (it matches the repo but not the record), and whether `install.sh` itself changed since the last run. It exits non-zero when anything differs.

The record covers files only. The lines appended to `~/.bashrc` and `~/.ssh/config`, the VS Code keys, the locale and the apt packages are not in it. The record starts with the first run that has it, so a file left behind by an older install is not found.

## Adding more configs

This repo is meant to grow. To add a new config:

1. Drop the file or script in a logical folder
2. Add an install step to `install.sh` that installs the file with `put`, so it is recorded (and removed again if the step goes)
3. Document it here under a new section

## The public copy

This repo is published as [debian-intel-macbook-dotfiles](https://github.com/willardcsoriano/debian-intel-macbook-dotfiles), a one-way export from a private working copy. Files are edited only in the working copy; a change made to the public copy directly is overwritten by the next export.

`publish.list` in the working copy decides every tracked file: published, or kept private. `python3 scripts/publish.py` shows what an export would do, and writes nothing:

- **undecided**: files neither published nor kept private, the ones to choose about next;
- **pending**: published files that would be added, changed or removed;
- **blocked**: published text the scan flags: likely secrets (the shared `secrets.py`), this machine's hostname, the hosts in the SSH config, email addresses, public IP addresses, the names of private repos, and any term in `~/.config/dotfiles/publish-deny`. The terms are derived on the machine at run time, never stored in the repo.

`python3 scripts/publish.py publish` writes the export into a clone of the public repo, next to this one, as one commit on a new branch, and refuses while anything is blocked or either side has uncommitted changes. It never pushes: the public repo takes the commit through a PR like any other change. Sections of a published file marked `publish:private-begin` / `publish:private-end` are left out. Tests: `bash scripts/publish.test.sh`.

## Contributing

Every change follows issue → commits → PR → review:

1. **Issue.** Title it in Conventional Commits form, e.g. `fix(ssh): banner timeout on resume`. The bug, feature and incident forms (shared from [willardcsoriano/.github](https://github.com/willardcsoriano/.github)) prefill that shape. The shared labeler then labels the issue from its title:

   | Title | Labels |
   |---|---|
   | `fix` / `feat` / `docs` / `perf` | `bug` / `enhancement` / `documentation` / `performance` |
   | `refactor`, `style`, `test`, `build`, `ci`, `chore`, `revert` | `maintenance` |
   | `(scope)`, comma-separated allowed | `area:<scope>` |
   | `!` before the colon | `breaking` |
   | the word "incident" | `incident` |
   | anything else | `needs-triage`, plus one comment explaining the format |

   Retitling an issue updates its labels. Labels added by hand are never removed.
2. **Commits.** One per concern on a feature branch, with Conventional Commits subjects.
3. **PR.** The template opens with `Closes #`, so merging closes the issue.
4. **Review.** The shared lint review posts shellcheck's findings on every PR as a review. It's a record, not a merge gate.

Issues track work; knowledge that should outlive it goes in this repo's docs, which the issue links to. The issue forms, PR template, labeler and lint review live in [willardcsoriano/.github](https://github.com/willardcsoriano/.github); this repo's `.github/workflows/` holds only short callers.
