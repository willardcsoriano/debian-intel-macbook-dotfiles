# Copying and scrolling in tmux on the dev VM

## Overview

Development happens in tmux on the `dev` VM, reached over SSH from XFCE Terminal on this laptop. Two things broke there. Copies never reached the laptop clipboard, because XFCE Terminal drops the escape sequence (OSC 52) tmux uses to hand a copy to the terminal. And the wheel scrolled nothing in Claude Code sessions started with the fullscreen renderer, because tmux keeps no history for the screen those draw on. `devclip watch` fixes copying: a user service on this laptop watches tmux on `dev` and puts every new copy on this clipboard, with nothing installed on `dev`. The tmux side, wheel included, is debian-server-baselines' `~/.tmux.conf`. This note explains both, how to use them, and what to check when a copy doesn't arrive.

## Table of Contents

- [Overview](#overview)
- [Using it](#using-it)
- [Why copying broke](#why-copying-broke)
- [How `devclip watch` works](#how-devclip-watch-works)
- [Why scrolling broke](#why-scrolling-broke)
- [Why pasting broke](#why-pasting-broke)
- [Clipboard history](#clipboard-history)
- [When a copy doesn't arrive](#when-a-copy-doesnt-arrive)

## Using it

| You want | Do |
|---|---|
| Copy from a classic Claude session, a shell, or any pane | Drag in tmux on `dev`, no Shift. It is on this clipboard a moment later. |
| Copy from a fullscreen Claude session | Drag inside Claude, or `/copy`. Claude puts it in a tmux buffer, and the watcher brings it over. |
| Scroll a fullscreen Claude session | Wheel, or PgUp/PgDn (`Fn`+arrows on a Mac keyboard). Claude scrolls itself. |
| Search or copy a whole fullscreen conversation with tmux | `Ctrl+o`, then `[`: Claude writes it into tmux's history. |
| An older copy from `dev` | `tmux choose-buffer` on `dev`: tmux keeps the latest 50. |
| A copy by hand, when the watcher is down | `devclip` (last tmux copy), `devclip claude` (last `/copy`), `devclip SESSION [LINES]` (a window plus its history). |

## Why copying broke

A copy in tmux goes into tmux's own paste buffer on `dev`. With `set-clipboard on`, tmux then sends an OSC 52 escape sequence to the attached terminal, asking it to put the text on the local clipboard. VS Code's terminal and kitty honour that sequence. VTE terminals (XFCE Terminal, GNOME Terminal) silently drop it, so the copy stays on `dev`. Holding Shift makes the terminal select instead of tmux, but that only covers what is on screen.

`dev` has no display and no clipboard of its own, so tmux's paste buffers are the only clipboard there. Every copy lands in them: a drag in tmux, and a drag or `/copy` in Claude Code running inside tmux, which writes two identical buffers per copy.

## How `devclip watch` works

It runs on this laptop as `devclip-watch.service`, a systemd user service:

1. It opens its own SSH connection to `dev` and runs `tmux -C attach -f no-output,ignore-size,read-only`. That is a tmux control-mode client: tmux tells it about events as text lines, and the flags keep it from receiving pane output, resizing a window, or typing into a session.
2. Each copy on `dev` makes tmux send `%paste-buffer-changed NAME`.
3. The watcher fetches that buffer with `ssh dev tmux show-buffer -b NAME`. The command rides on the watcher's own connection, which is the SSH master for nothing else. The text goes straight to a file and never through the shell, so it is exact for any bytes and fast at any size: 4.6 MB took about 5 seconds, most of it the network.
4. It strips control characters (below), skips a copy that is then empty or identical to the last one, and hands the file to `xclip -selection clipboard`.

Nothing waits on a timer: between copies the connection is idle. Each copy that lands shows a brief notice, "Clipboard replaced from dev" with its line and character counts. The journal records the same counts, never the text.

**Reconnecting.** A dropped link (wifi, suspend, a reboot of `dev`) ends the connection. The watcher waits 2 seconds, then doubles the wait up to 60 until a connection holds for a minute. Keep-alives (`ServerAliveInterval 10`, three misses) notice a dead link within about 30 seconds. The connection never uses your shared `ControlMaster`, so a master frozen by suspend can't hang it. Copies made while it is disconnected are not fetched later; they are still among `dev`'s 50 buffers. A stop signal ends its ssh and its pause by PID, so nothing outlives it on either machine.

**Hardening.**
- *Control characters.* Every copy, from the watcher or from `devclip` by hand, loses its control characters: ESC, CR, NUL and the rest of C0, DEL, and C1. Tab and newline stay. Text from `dev` is untrusted. An escape sequence in a paste can end the terminal's bracketed paste, which would otherwise hold a pasted command until Enter, and run the rest as typed. Colour codes go too, which is what you want in a paste anyway.
- *Look-alike characters.* Every copy also loses the invisible characters that make a command look different from what runs. That means bidirectional controls such as the right-to-left override (`ls ` + U+202E + `txt.hs` displays as `ls sh.txt`), zero-width space, word joiner, byte-order mark and soft hyphen. Zero-width joiners stay, because emoji and some scripts need them.
- *Notice on every copy.* `dev` can replace this clipboard at any moment, not only when you copy, so each copy that lands shows a low-priority notice for four seconds. A notice you didn't cause means something on `dev` copied. It gives counts only, and it is transient, so XFCE's notification log keeps no record of it. `install.sh` installs `notify-send` (libnotify-bin) if it is missing.
- *Limits.* The unit caps memory at 256M and tasks at 32. A runaway is killed and restarted instead of swelling.
- *Sandbox.* The unit sets `NoNewPrivileges` and `UMask=0077` and filters system calls: no privileged or resource-limit calls, no namespaces, no socket families beyond Unix and IP.
- *What's left out.* Filesystem confinement (`ProtectSystem`, `ProtectHome`, `PrivateDevices`) needs a user namespace in a user service. In one, root-owned files show as owned by nobody, and ssh then refuses `/etc/ssh/ssh_config.d` as badly owned. Making ssh skip the system config would bypass that check rather than satisfy it. The code never executes what it reads, either: lines are matched with `case`, and copies go file to file.

What can't be hardened away: `dev` can put text on this clipboard, which is the feature. A compromised `dev` already holds your keys and code, so this adds little. Stripping removes the parts that could run a command when pasted, or disguise one; the notice makes an unexpected replacement visible. Still, read a command before pressing Enter on it. X11 also lets any app on this laptop read the clipboard, whatever this service does.

**Logging in.** The service needs the desktop session's ssh-agent, which holds the key. systemd's user manager carries a different agent's socket, so at login `~/.config/autostart/devclip-watch.desktop` writes the session's `SSH_AUTH_SOCK` to `$XDG_RUNTIME_DIR/devclip-watch.env`, which the unit reads, then restarts the service. XFCE never starts `graphical-session.target`, which is why a login entry starts it rather than a target. If the agent has no key loaded yet, logins fail until the key is first used in the session, and the watcher keeps retrying at most once a minute.

**On `dev`.** Nothing is installed. The control client counts as attached to whichever session it joined, so that session's `session_attached` reads 1 even with nobody looking.

## Why scrolling broke

Claude Code has two renderers. The classic one writes the conversation into the terminal, so tmux's history holds it. The fullscreen one (`"tui": "fullscreen"` in Claude's settings since 2026-10-24) draws on the alternate screen, like vim, and scrolls itself. Sessions started before that date kept the classic renderer until restarted. tmux keeps no history for the alternate screen, and a restarted session showed `history_size` 0. The old tmux config forced every wheel-up into tmux's copy mode, so the wheel scrolled an empty history.

The tmux config now sends wheel-up to copy mode only on the main screen, and to the app on the alternate screen. Both renderers scroll. That config lives in debian-server-baselines (`scripts/dev.sh`, section 9/9 part f; `docs/agent-host.md`), since it belongs to the server, not to this laptop.

## Why pasting broke

Twice in a week (2026-11-10 and 2026-11-13) a copy from `dev` arrived but would not paste, not even with right-click Paste. The watcher had logged each copy. Xfce Terminal itself owned the clipboard afterwards, and in a private test display its Copy (Ctrl+Shift+C, which Cmd+C sends there) with nothing selected took the clipboard and left it empty. Text selected in tmux is not a terminal selection, so pressing Cmd+C after selecting in tmux, out of Mac habit, wiped the copy devclip had just delivered. Re-sending the per-app keys looked like the fix the first time only because the next copy refilled the clipboard.

`clip-guard` (a user service, started at login like the watcher) watches who takes the clipboard. When Xfce Terminal takes it and leaves it empty, it puts back the text that was there. Any other app emptying the clipboard is respected and also forgets that text, so a password manager's clear is never undone. The text is held in memory only and never logged. Tests: `bash scripts/clip-guard.test.sh`, against a real Xfce Terminal on a private X display.

## Clipboard history

Everything the watcher copies also reaches Clipman, XFCE's clipboard manager, which keeps recent copies and saves them to `~/.cache/xfce4/clipman/` (private to this user). A secret copied on `dev` would sit there until it drops off the list. The decision so far is to accept this rather than exclude the watcher's copies.

## When a copy doesn't arrive

A copy that arrives (the journal says `copied`) but pastes nothing is the case above: check `systemctl --user status clip-guard` and `journalctl --user -u clip-guard`.

```sh
systemctl --user status devclip-watch       # running?
journalctl --user -u devclip-watch -n 20    # connected? copied? why it dropped
cat "$XDG_RUNTIME_DIR/devclip-watch.env"    # the agent socket it uses (a path, not a secret)
```

- `Permission denied (publickey)`: the agent has no key, or the env file names the wrong agent. Run any `ssh dev` in a terminal to load the key, or log out and in to rewrite the file.
- `no server running`: tmux isn't running on `dev`. It reconnects once a session starts.
- `xclip failed`: the desktop session is gone (logged out).
- Restart it by hand: `systemctl --user restart devclip-watch`.

Tests: `bash scripts/devclip.test.sh` plays tmux's control mode through a stand-in `ssh`. It covers:
- exact bytes, and stripped control characters (a bracketed-paste end, NUL, C1);
- repeated and control-only copies, and a deleted buffer;
- a notification faked inside a reply;
- a fetch that would read the control connection (no `-n`);
- a dropped and resumed connection;
- a stop signal mid-connection and mid-pause.
