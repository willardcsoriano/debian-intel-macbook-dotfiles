#!/bin/sh

set -e

# Installs from the checkout this script sits in, so what gets installed is
# exactly what is checked out.
SRC=$(cd "$(dirname "$0")" && pwd)
if [ ! -f "$SRC/bash/exports.sh" ]; then
    echo "Error: run install.sh from a clone of its repo:" >&2
    echo "  gh repo clone willardcsoriano/debian-intel-macbook-dotfiles dotfiles && ./dotfiles/install.sh" >&2
    exit 1
fi

# The record of what was installed, so a later run can remove what the repo no
# longer installs and `install.sh --check` can report drift. One line per
# file: its installed sha256, its repo source's sha256, the source (relative
# to the checkout) and where it went, tab-separated. Written only when a run
# finishes, so a failed run leaves the last good record.
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles
MANIFEST="$STATE_DIR/manifest"
NEW_MANIFEST="$STATE_DIR/manifest.new"
# The hash of the install.sh that wrote the record: a changed install.sh may
# install files the record has never heard of.
INSTALLER_SUM="$STATE_DIR/install.sh.sha256"
TAB=$(printf '\t')
# For the tests: a directory standing in for / under the /etc paths.
SYSROOT=${DOTFILES_SYSROOT:-}

# at DEST: where DEST really is (/etc paths under SYSROOT).
at() {
    case $1 in
        /etc/* | /usr/local/*) printf '%s%s\n' "$SYSROOT" "$1" ;;
        *) printf '%s\n' "$1" ;;
    esac
}
# as_owner DEST CMD...: run CMD as whoever owns DEST's place (root for /etc).
as_owner() {
    o_dest=$1
    shift
    case $o_dest in
        /etc/* | /usr/local/*) sudo "$@" ;;
        *) "$@" ;;
    esac
}
# sum_of FILE: its sha256, or nothing when it can't be read.
sum_of() { sha256sum < "$1" 2> /dev/null | cut -d' ' -f1; }
# recorded DEST [MANIFEST]: DEST's installed sha256 from the record, if any.
recorded() {
    # No record yet is an empty answer, not a failure (set -e would stop).
    D=$1 awk -F'\t' '$4 == ENVIRON["D"] { print $1; exit }' "${2:-$MANIFEST}" 2> /dev/null || true
}

# install.sh --check: compare this machine with the record and the checkout.
# Read-only: no sudo, no writes. Exits 1 when anything differs.
if [ "${1:-}" = --check ]; then
    if [ ! -f "$MANIFEST" ]; then
        echo "No record of an install on this machine: run install.sh once."
        exit 1
    fi
    drift=0
    total=0
    while IFS="$TAB" read -r c_sum c_src_sum c_src c_dest <&3; do
        total=$((total + 1))
        c_path=$(at "$c_dest")
        if [ ! -f "$SRC/$c_src" ]; then
            state="no longer in the repo: the next install removes it"
        elif [ ! -e "$c_path" ]; then
            state="missing: the next install puts it back"
        elif [ "$(sum_of "$c_path")" != "$c_sum" ]; then
            # Copied by hand from the checkout: nothing to keep aside.
            if [ "$(sum_of "$c_path")" = "$(sum_of "$SRC/$c_src")" ]; then
                state="matches the repo, not the record: the next install records it"
            else
                state="changed on this machine: the next install replaces it and keeps your copy"
            fi
        elif [ "$(sum_of "$SRC/$c_src")" != "$c_src_sum" ]; then
            state="older than the repo: the next install updates it"
        else
            continue
        fi
        drift=$((drift + 1))
        printf '  %s\n    %s\n' "$c_dest" "$state"
    done 3< "$MANIFEST"
    if [ "$(cat "$INSTALLER_SUM" 2> /dev/null)" != "$(sum_of "$SRC/install.sh")" ]; then
        drift=$((drift + 1))
        echo "  install.sh"
        echo "    changed since the last install: it may install more now; run it again"
    fi
    if [ "$drift" -eq 0 ]; then
        echo "All $total installed files match the repo."
        exit 0
    fi
    echo "$drift differences from the repo (install.sh puts them right)."
    exit 1
fi

# Only for a workstation with a desktop session (README, Scope). The test is
# an installed session, not $DISPLAY, so a run over SSH into the laptop still
# works; and not `systemctl get-default`, which says graphical.target on a
# headless VM too.
has_session=no
for s_file in "$SYSROOT/usr/share/xsessions"/*.desktop; do
    [ -f "$s_file" ] && has_session=yes && break
done
if [ "$has_session" = no ]; then
    echo "Error: no desktop session is installed (nothing in /usr/share/xsessions)." >&2
    echo "This repo is for the workstation you sit at, not a headless machine; nothing was installed." >&2
    exit 1
fi

# Require Debian/Ubuntu
if ! command -v apt-get > /dev/null 2>&1; then
    echo "Error: requires a Debian/Ubuntu-based distro with apt."
    exit 1
fi

# The closing report: what was installed and what still needs you. step()
# names the step in progress, so a failure under set -e is reported with the
# step it stopped in rather than leaving a half-finished screen to decode.
INSTALLED=""
NEEDS_YOU=""
CURRENT=""
step() { CURRENT=$1; echo "$2"; }
installed() { INSTALLED="${INSTALLED}  - $CURRENT
"; CURRENT=""; }
needs_you() { NEEDS_YOU="${NEEDS_YOU}  - $1
"; }
report() {
    status=$1
    echo
    if [ -n "$INSTALLED" ]; then
        printf 'Installed:\n%s' "$INSTALLED"
    fi
    if [ "$status" -ne 0 ]; then
        echo "Stopped with an error while installing: ${CURRENT:-(between steps)}"
        echo "Fix the error above and run install.sh again; finished steps are safe to repeat."
    elif [ -n "$NEEDS_YOU" ]; then
        printf 'Needs you:\n%s' "$NEEDS_YOU"
    else
        echo "Nothing needs you."
    fi
}
trap 'report $?' EXIT

mkdir -p "$STATE_DIR"
: > "$NEW_MANIFEST"
RUN_STAMP=$(date +%Y%m%d-%H%M%S)

# put SRC DEST MODE [FILE]: install the repo file SRC (relative to the
# checkout) at DEST with MODE, or FILE when it was rendered from SRC as a
# template; then record it. A copy changed on this machine since the last
# install is kept aside before it is replaced, not silently lost.
put() {
    p_src=$1 p_dest=$2 p_mode=$3 p_content=${4:-$SRC/$1}
    p_path=$(at "$p_dest")
    p_sum=$(sum_of "$p_content")
    if [ -f "$p_path" ] && [ ! -L "$p_path" ]; then
        p_old=$(sum_of "$p_path")
        p_was=$(recorded "$p_dest")
        if [ "$p_old" != "$p_sum" ] && [ "$p_old" != "$p_was" ]; then
            p_keep="$STATE_DIR/local-edits/$RUN_STAMP$p_dest"
            mkdir -p "$(dirname "$p_keep")"
            cp "$p_path" "$p_keep"
            if [ -n "$p_was" ]; then
                needs_you "$p_dest had changes made on this machine: the repo's version replaced it, yours is at $p_keep"
            else
                # No record of what was installed here: most likely an older
                # install from before the record existed, not an edit.
                echo "Replaced an unrecorded copy of $p_dest; it is kept at $p_keep"
            fi
        fi
    fi
    as_owner "$p_dest" mkdir -p "$(dirname "$p_path")"
    # Written beside the target, then renamed over it, never copied into it:
    # bash reads a running script as it goes, so rewriting a script in place
    # (dev runs for hours) makes the running copy resume mid-way through the
    # new text. A rename leaves it its old file, and nothing ever sees a
    # half-written one. A rename also replaces a symlink rather than writing
    # through it: the file behind it belongs to something else (Debian's
    # Steam launcher keeps one at the Steam menu entry's path).
    p_new="$(dirname "$p_path")/.$(basename "$p_path").dotfiles-new"
    as_owner "$p_dest" cp "$p_content" "$p_new"
    as_owner "$p_dest" chmod "$p_mode" "$p_new"
    as_owner "$p_dest" mv -f "$p_new" "$p_path"
    printf '%s\t%s\t%s\t%s\n' "$p_sum" "$(sum_of "$SRC/$p_src")" "$p_src" "$p_dest" >> "$NEW_MANIFEST"
}

# Personal touchpad speed, layered over debian-intel-macbook-post-install's
# trackpad defaults (it also owns the MacBook trackpad resume fix).
step "touchpad speed" "Installing /etc/X11/xorg.conf.d/40-libinput-touchpad.conf..."
put xorg.conf.d/40-libinput-touchpad.conf /etc/X11/xorg.conf.d/40-libinput-touchpad.conf 644
installed

# Merge VS Code Remote-SSH keep-alive settings into the user's settings.json,
# preserving whatever else is already there.
step "VS Code Remote-SSH keep-alives" "Configuring VS Code Remote-SSH keep-alives..."
VSCODE_SETTINGS="$HOME/.config/Code/User/settings.json"
mkdir -p "$(dirname "$VSCODE_SETTINGS")"
[ -f "$VSCODE_SETTINGS" ] || echo '{}' > "$VSCODE_SETTINGS"
if command -v python3 > /dev/null 2>&1; then
    # Exit 0: merged or already set; 3: the file has comments or trailing
    # commas (VS Code allows them), which a rewrite would drop, so the missing
    # settings are printed for adding by hand; 4: not readable as settings.
    vscode_rc=0
    vscode_out=$(python3 - "$VSCODE_SETTINGS" "$SRC/vscode/settings.json" << 'PY'
import json, sys

path, wanted_path = sys.argv[1], sys.argv[2]
with open(wanted_path) as f:
    wanted = json.load(f)
with open(path) as f:
    text = f.read()


def strip_jsonc(s):
    """JSONC to JSON: drop comments and trailing commas outside strings."""
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            j = i + 1
            while j < n and s[j] != '"':
                j += 2 if s[j] == "\\" else 1
            out.append(s[i:j + 1])
            i = j + 1
        elif s.startswith("//", i):
            j = s.find("\n", i)
            i = n if j < 0 else j
        elif s.startswith("/*", i):
            j = s.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            if c in "}]":
                k = len(out) - 1
                while k >= 0 and out[k].isspace():
                    k -= 1
                if k >= 0 and out[k] == ",":
                    del out[k]
            out.append(c)
            i += 1
    return "".join(out)


try:
    existing, strict = json.loads(text), True
except ValueError:
    try:
        existing, strict = json.loads(strip_jsonc(text)), False
    except ValueError:
        sys.exit(4)
if not isinstance(existing, dict):
    sys.exit(4)
missing = {k: v for k, v in wanted.items() if existing.get(k) != v}
if not missing:
    sys.exit(0)
if not strict:
    print(", ".join(f'"{k}": {json.dumps(v)}' for k, v in missing.items()))
    sys.exit(3)
existing.update(missing)
with open(path, "w") as f:
    json.dump(existing, f, indent=4)
    f.write("\n")
PY
    ) || vscode_rc=$?
    case $vscode_rc in
        0)
            echo "Done. VS Code will use the new Remote-SSH settings next time it connects."
            installed
            ;;
        3)
            echo "Skipped: settings.json has comments, which rewriting it would lose."
            needs_you "add to ~/.config/Code/User/settings.json by hand: $vscode_out"
            CURRENT=""
            ;;
        *)
            echo "Skipped: could not read ~/.config/Code/User/settings.json as settings."
            needs_you "fix ~/.config/Code/User/settings.json (VS Code shows what is wrong in it), then run install.sh again"
            CURRENT=""
            ;;
    esac
else
    echo "Skipped: python3 not found, could not safely merge VS Code settings.json."
    needs_you "install python3, then run install.sh again to merge the VS Code Remote-SSH settings"
    CURRENT=""
fi

# Install shared SSH client defaults (keep-alives, ControlMaster and a connect
# timeout for plain ssh; VS Code Remote-SSH doesn't read them) -- see
# ssh/defaults.conf. Included at the END of ~/.ssh/config: ssh keeps the
# first value it finds, so host-specific settings above it still win.
step "SSH client defaults" "Installing SSH client defaults..."
mkdir -p "$HOME/.ssh/config.d"
chmod 700 "$HOME/.ssh" "$HOME/.ssh/config.d"
put ssh/defaults.conf "$HOME/.ssh/config.d/dotfiles-defaults.conf" 600
[ -f "$HOME/.ssh/config" ] || (umask 077 && : > "$HOME/.ssh/config")
if ! grep -q 'config.d/dotfiles-defaults.conf' "$HOME/.ssh/config"; then
    cat >> "$HOME/.ssh/config" <<'EOF'

# dotfiles: shared defaults. Keep this last -- ssh uses the first value it
# finds, so everything above overrides these. "Match all" closes any Host
# block above; without it the Include would apply to that host only.
Match all
Include ~/.ssh/config.d/dotfiles-defaults.conf
EOF
fi
if ! ssh -G localhost > /dev/null 2>&1; then
    echo "Warning: ~/.ssh/config no longer parses -- check it with: ssh -G localhost"
    needs_you "fix ~/.ssh/config, which no longer parses (check it with: ssh -G localhost)"
fi
installed

# Install vscode-ssh-budget (prints how long VS Code Remote-SSH waits for a
# connect; fix-ssh, check-dev and check-net grade logins against it).
step "vscode-ssh-budget" "Installing vscode-ssh-budget to \$HOME/.local/bin..."
put scripts/vscode-ssh-budget.sh "$HOME/.local/bin/vscode-ssh-budget" 755
installed

# Install the fix-ssh utility (cleans up stale ControlMaster sockets left
# behind by a bad disconnect; `fix-ssh --vscode [host]` also force-kills
# orphaned vscode-server sessions on a remote host) so it's runnable as a
# bare command.
step "fix-ssh" "Installing fix-ssh to \$HOME/.local/bin..."
put scripts/fix-ssh.sh "$HOME/.local/bin/fix-ssh" 755
installed

# Install the reset-vscode utility (clears the stale singleton lock/sockets
# left behind after a VS Code window hang, so the next launch doesn't wedge
# into the same "Close/Reopen" unresponsive dialog).
step "reset-vscode" "Installing reset-vscode to \$HOME/.local/bin..."
put scripts/reset-vscode.sh "$HOME/.local/bin/reset-vscode" 755
installed

# Install dev (`dev SESSION` or `dev REPO` gets into a tmux session on the dev
# VM, creating one only when asked, and reattaches by itself when the link drops).
step "dev" "Installing dev to \$HOME/.local/bin..."
put scripts/dev.sh "$HOME/.local/bin/dev" 755
installed

# Install the recon utility (runs every local diagnostic -- wifi, SSH
# ControlMaster, VS Code lock -- plus the dev VM check, and prints exactly
# which command to run for whatever it finds. Advisory only, entirely local).
step "recon" "Installing recon to \$HOME/.local/bin..."
put scripts/recon.sh "$HOME/.local/bin/recon" 755
installed

# Install the ssh-control-reset systemd sleep hook (exits stale SSH
# ControlMaster sockets after resume — suspend freezes the mux process, so
# ServerAliveInterval never gets a chance to notice the connection died
# while asleep, leaving a zombie master that hangs the next real connection).
step "ssh-control-reset sleep hook" "Installing systemd sleep hook /etc/systemd/system-sleep/ssh-control-reset..."
put etc/systemd/system-sleep/ssh-control-reset /etc/systemd/system-sleep/ssh-control-reset 755
installed

# Close Viber's stale connections after every wake. During a sleep the server
# drops Viber's connection without Viber knowing, so messages sent soon after
# waking fail until TCP keepalive notices, many minutes later; closing the
# connections makes it reconnect at once (see scripts/viber-reconnect.sh).
# A root unit, since only root can close another program's connections; it is
# enabled, not started, so it first runs at the next sleep. Only where Viber
# is installed.
step "viber-reconnect" "Installing viber-reconnect and its wake unit..."
if [ -x "$SYSROOT/opt/viber/Viber" ]; then
    put scripts/viber-reconnect.sh /usr/local/sbin/viber-reconnect 755
    put etc/systemd/system/viber-reconnect.service /etc/systemd/system/viber-reconnect.service 644
    sudo systemctl daemon-reload
    sudo systemctl enable --quiet viber-reconnect.service
    installed
else
    echo "Skipped: Viber is not installed (/opt/viber/Viber)."
    CURRENT=""
fi

# Install the check-dev utility (advisory-only health check for the dev VM --
# queries docker.service restarts, swap/memory pressure, and load, then tells
# you what to run, if anything; never takes action itself).
step "check-dev" "Installing check-dev to \$HOME/.local/bin..."
put scripts/check-dev.sh "$HOME/.local/bin/check-dev" 755
installed

# Install the check-net utility (advisory-only: grades whether the current
# network can carry VS Code Remote-SSH to dev, and names the hop at fault --
# router, internet, or the route to dev; never takes action itself).
step "check-net" "Installing check-net to \$HOME/.local/bin..."
put scripts/check-net.sh "$HOME/.local/bin/check-net" 755
installed

# Install agents (one terminal window with a Claude Code tab per project under
# ~/repos, so work starts in the repo it belongs to).
step "agents" "Installing agents to \$HOME/.local/bin..."
put scripts/agents.sh "$HOME/.local/bin/agents" 755
installed

# Install devclip and its watcher (puts text from the dev VM on this machine's
# clipboard: on demand, or every tmux copy on dev as it happens -- the last
# hop VTE terminals can't make over SSH, since they drop tmux's OSC 52; see
# notes/dev-clipboard.md). XFCE never starts graphical-session.target, so a
# login entry starts the service rather than a target pulling it in.
step "devclip" "Installing devclip and the devclip-watch user service..."
if ! command -v xclip > /dev/null 2>&1; then
    echo "Installing xclip..."
    sudo apt-get install -y xclip
fi
# notify-send shows each incoming copy, so a clipboard change you didn't
# make is visible.
if ! command -v notify-send > /dev/null 2>&1; then
    echo "Installing libnotify-bin (notify-send)..."
    sudo apt-get install -y libnotify-bin
fi
put scripts/devclip.sh "$HOME/.local/bin/devclip" 755
put etc/systemd/user/devclip-watch.service "$HOME/.config/systemd/user/devclip-watch.service" 644
put etc/autostart/devclip-watch.desktop "$HOME/.config/autostart/devclip-watch.desktop" 644
if command -v systemctl > /dev/null 2>&1; then
    systemctl --user daemon-reload
    # Started now only inside a desktop session: xclip needs its display.
    # Otherwise the login entry starts it at the next desktop login.
    if [ -n "${DISPLAY:-}" ]; then
        # The session's ssh-agent, as the login entry passes it (see the unit).
        if [ -n "${SSH_AUTH_SOCK:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ]; then
            echo "SSH_AUTH_SOCK=$SSH_AUTH_SOCK" > "$XDG_RUNTIME_DIR/devclip-watch.env"
        fi
        systemctl --user reset-failed devclip-watch.service 2> /dev/null || true
        systemctl --user restart devclip-watch.service
    fi
fi
installed

# Install clip-guard and its user service (puts the clipboard back when Xfce
# Terminal's Copy, Cmd+C there, empties it with nothing selected -- which
# wiped devclip's copies from dev; see notes/dev-clipboard.md). Started the
# same way as devclip-watch: a login entry, since XFCE starts no
# graphical-session.target.
step "clip-guard" "Installing clip-guard and the clip-guard user service..."
if ! python3 -c 'import Xlib' > /dev/null 2>&1; then
    echo "Installing python3-xlib..."
    sudo apt-get install -y python3-xlib
fi
put scripts/clip-guard.py "$HOME/.local/bin/clip-guard" 755
put etc/systemd/user/clip-guard.service "$HOME/.config/systemd/user/clip-guard.service" 644
put etc/autostart/clip-guard.desktop "$HOME/.config/autostart/clip-guard.desktop" 644
if command -v systemctl > /dev/null 2>&1; then
    systemctl --user daemon-reload
    # Started now only inside a desktop session: it needs the display.
    if [ -n "${DISPLAY:-}" ]; then
        systemctl --user reset-failed clip-guard.service 2> /dev/null || true
        systemctl --user restart clip-guard.service
    fi
fi
installed

# Install steam-launch and a Steam menu entry that uses it. Steam's updater
# opens no window on this machine and only logs its progress, so a long update
# looks like Steam doing nothing; steam-launch shows that progress as a bar
# (see the script). The entry has the package's file name, so this user copy
# replaces "Install Steam" in the menu, and it still opens steam:// links.
# Only where Steam is installed.
step "steam-launch" "Installing steam-launch and the Steam menu entry..."
if [ -x /usr/games/steam ]; then
    if ! command -v zenity > /dev/null 2>&1; then
        echo "Installing zenity..."
        sudo apt-get install -y zenity
    fi
    put scripts/steam-launch.sh "$HOME/.local/bin/steam-launch" 755
    # Debian's /usr/games/steam keeps this path a symlink into ~/.steam and
    # rewrites the file behind it on package upgrades, but leaves a regular
    # file alone; put replaces the link rather than writing through it.
    entry=$(mktemp)
    sed "s|@BIN@|$HOME/.local/bin|" "$SRC/etc/applications/steam.desktop" > "$entry"
    put etc/applications/steam.desktop "$HOME/.local/share/applications/steam.desktop" 644 "$entry"
    rm -f "$entry"
    if command -v update-desktop-database > /dev/null 2>&1; then
        update-desktop-database "$HOME/.local/share/applications" 2> /dev/null || true
    fi
    installed
else
    echo "Skipped: Steam is not installed (/usr/games/steam)."
    CURRENT=""
fi

# Generate the en_US.UTF-8 locale. Steam asks for it by name and, without it,
# falls back to the C locale ("International characters may not work"), so
# game titles in other scripts can come out garbled. Generating it changes no
# setting: the system keeps its own locale.
step "en_US.UTF-8 locale" "Generating the en_US.UTF-8 locale..."
if locale -a 2> /dev/null | grep -qix 'en_US.utf8'; then
    echo "Already generated."
else
    if grep -q '^# *en_US.UTF-8 UTF-8$' /etc/locale.gen; then
        sudo sed -i 's/^# *en_US.UTF-8 UTF-8$/en_US.UTF-8 UTF-8/' /etc/locale.gen
    elif ! grep -q '^en_US.UTF-8 UTF-8$' /etc/locale.gen; then
        echo 'en_US.UTF-8 UTF-8' | sudo tee -a /etc/locale.gen > /dev/null
    fi
    sudo locale-gen
fi
installed

# Install personal bash additions (shell aliases, PATH entries, nvm/pnpm
# setup -- see bash/exports.sh) and source them from ~/.bashrc, appended once.
step "bash additions" "Installing bash additions to \$HOME/.config/dotfiles/exports.sh..."
put bash/exports.sh "$HOME/.config/dotfiles/exports.sh" 644
if ! grep -q '.config/dotfiles/exports.sh' "$HOME/.bashrc" 2>/dev/null; then
    cat >> "$HOME/.bashrc" <<'EOF'

# dotfiles: personal bash additions (see bash/exports.sh in the repo).
if [ -f "$HOME/.config/dotfiles/exports.sh" ]; then
    . "$HOME/.config/dotfiles/exports.sh"
fi
EOF
fi
installed

# Remove what an earlier run installed and this one no longer does: a script
# dropped or renamed in the repo, or Steam's entry once Steam is gone. A file
# changed on this machine since then is left in place for you to decide.
step "cleanup" "Removing files the repo no longer installs..."
units_removed=""
system_units_removed=""
if [ -f "$MANIFEST" ]; then
    while IFS="$TAB" read -r r_sum _ r_src r_dest <&3; do
        [ -z "$(recorded "$r_dest" "$NEW_MANIFEST")" ] || continue
        r_path=$(at "$r_dest")
        [ -e "$r_path" ] || continue
        if [ "$(sum_of "$r_path")" != "$r_sum" ]; then
            needs_you "$r_dest is no longer installed by the repo but was changed on this machine, so it was kept: delete it if you don't need it"
            continue
        fi
        case $r_dest in
            "$HOME/.config/systemd/user/"*)
                if command -v systemctl > /dev/null 2>&1; then
                    systemctl --user disable --now "${r_dest##*/}" 2> /dev/null || true
                    units_removed="$units_removed ${r_dest##*/}"
                fi
                ;;
            /etc/systemd/system/*)
                sudo systemctl disable --quiet "${r_dest##*/}" 2> /dev/null || true
                system_units_removed=yes
                ;;
        esac
        as_owner "$r_dest" rm -f "$r_path"
        echo "Removed $r_dest (from $r_src)"
    done 3< "$MANIFEST"
fi
if [ -n "$units_removed" ]; then
    systemctl --user daemon-reload
    # A unit of the same name may still be provided elsewhere and enabled
    # there: debian-intel-macbook-post-install ships wifi-watchdog.service
    # system-wide, enabled for every user. Ours shadowed it; with ours gone,
    # start that one now rather than leave the service off until next login.
    for r_unit in $units_removed; do
        # Only "enabled": is-enabled also succeeds for static, indirect and
        # other states that are not a request to run at login.
        r_state=$(systemctl --user is-enabled "$r_unit" 2> /dev/null) || true
        [ "$r_state" = enabled ] || continue
        if systemctl --user start "$r_unit" 2> /dev/null; then
            echo "Started $r_unit as installed elsewhere on this system"
        else
            needs_you "$r_unit is enabled elsewhere on this system but failed to start: see systemctl --user status $r_unit"
        fi
    done
fi
if [ -n "$system_units_removed" ]; then
    sudo systemctl daemon-reload
fi
mv "$NEW_MANIFEST" "$MANIFEST"
sum_of "$SRC/install.sh" > "$INSTALLER_SUM"
installed

# The tools above live in ~/.local/bin, which exports.sh puts on PATH: a shell
# started before this run has neither.
case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) needs_you "open a new terminal, so ~/.local/bin and the bash additions are loaded" ;;
esac

# Apply to current session immediately via xinput
if command -v xinput > /dev/null 2>&1; then
    TOUCHPAD_ID=$(xinput list | grep -i -E "touchpad|bcm5974|trackpad" | grep -o 'id=[0-9]*' | grep -o '[0-9]*' | head -1)
    if [ -n "$TOUCHPAD_ID" ]; then
        SPEED_PROP=$(xinput list-props "$TOUCHPAD_ID" | grep "Accel Speed (" | grep -v Default | grep -o '([0-9]*)' | grep -o '[0-9]*' | head -1)
        [ -n "$SPEED_PROP" ] && xinput set-prop "$TOUCHPAD_ID" "$SPEED_PROP" 1.0
        echo "Done. Settings applied immediately and will persist across hibernate."
    else
        echo "Done. No touchpad found for immediate apply — settings take effect on next login."
        needs_you "log out and back in for the touchpad speed"
    fi
else
    echo "Done. Settings take effect on next login."
    needs_you "log out and back in for the touchpad speed"
fi
