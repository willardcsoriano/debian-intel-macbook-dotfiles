#!/usr/bin/env bash
# Runs install.sh for real against a throwaway HOME, with sudo, apt-get,
# systemctl, ssh and xinput stubbed: sudo maps /etc/... into a fake root, so
# nothing on this machine changes. Then checks what landed where.
#   bash scripts/install.test.sh
# Stub bodies are single-quoted on purpose: they expand when the stub runs
# (SC2016), and same() is called through check "$@" (SC2317, which
# newer versions report as SC2329).
# shellcheck disable=SC2016,SC2317,SC2329
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" ROOT="$T/root" CALLS="$T/calls"
# install.sh places its /etc files under DOTFILES_SYSROOT; the sudo stub below
# maps the /etc paths of its other sudo commands (the locale) the same way.
export DOTFILES_SYSROOT="$ROOT"
unset XDG_STATE_HOME
STATE="$HOME/.local/state/dotfiles"
mkdir -p "$HOME" "$ROOT" "$T/bin"

stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
# sudo: run the command with every /etc/ and /usr/local/ argument moved under $ROOT
stub sudo 'echo "sudo $*" >> "$CALLS"
for a; do shift; case $a in /etc/*|/usr/local/*) set -- "$@" "$ROOT$a";; *) set -- "$@" "$a";; esac; done
exec "$@"'
stub apt-get 'echo "apt-get $*" >> "$CALLS"'
# systemctl: recorded. is-enabled prints "disabled" (exit 1) for the units in
# $NOT_ENABLED, "static" (exit 0, as the real one does) for those in $STATIC,
# else "enabled"; start fails for the units in $FAIL_START.
stub systemctl 'echo "systemctl $*" >> "$CALLS"
for a; do last=$a; done
case "$*" in
    *is-enabled*)
        for u in ${NOT_ENABLED:-}; do [ "$last" = "$u" ] && { echo disabled; exit 1; }; done
        for u in ${STATIC:-}; do [ "$last" = "$u" ] && { echo static; exit 0; }; done
        echo enabled ;;
    *" start "*) for u in ${FAIL_START:-}; do [ "$last" = "$u" ] && exit 1; done ;;
esac
exit 0'
stub ssh 'exit 0'
stub xinput 'exit 0'
stub xclip 'exit 0'
stub notify-send 'exit 0'
export PATH="$T/bin:$PATH"

fails=0
check() {
    local desc=$1; shift
    if "$@"; then
        printf 'ok    %s\n' "$desc"
    else
        printf 'FAIL  %s\n' "$desc"
        fails=$((fails + 1))
    fi
}
same() { cmp -s "$REPO/$1" "$2"; }

# A headless machine: no desktop session installed. Refused before anything
# is touched, even with a DISPLAY set (a forwarded X connection is not a
# desktop). An empty sessions directory counts as none.
mkdir -p "$ROOT/usr/share/xsessions"
: > "$ROOT/usr/share/xsessions/README"
DISPLAY=:0 sh "$REPO/install.sh" > "$T/out" 2>&1
check "headless: install.sh refuses" [ $? -ne 0 ]
check "and says why" grep -q "no desktop session is installed" "$T/out"
check "and touches nothing: no files, no sudo, no record" sh -c '[ -z "$(find "$1" "$2" -mindepth 1 -not -path "$2/usr" -not -path "$2/usr/share*")" ] && [ ! -s "$3" ]' _ "$HOME" "$ROOT" "$CALLS"
rm "$ROOT/usr/share/xsessions/README"
# The workstation: an XFCE session is installed.
: > "$ROOT/usr/share/xsessions/xfce.desktop"

mkdir -p "$HOME/.config/Code/User"
echo '{"editor.fontSize": 15}' > "$HOME/.config/Code/User/settings.json"

# A symlink where a tool goes: replaced, and the file behind it left alone.
mkdir -p "$HOME/.local/bin"
echo 'not ours' > "$T/elsewhere"
ln -s "$T/elsewhere" "$HOME/.local/bin/dev"
# A copy from an install made before the record existed.
echo '# an older fix-ssh' > "$HOME/.local/bin/fix-ssh"
# Held open as a running script holds itself: it must keep its old text.
exec 8< "$HOME/.local/bin/fix-ssh"

# Viber installed, so its wake unit is installed too.
mkdir -p "$ROOT/opt/viber"
printf '#!/bin/sh\n' > "$ROOT/opt/viber/Viber"
chmod +x "$ROOT/opt/viber/Viber"

mkdir -p "$T/run"
DISPLAY=:0 SSH_AUTH_SOCK=/tmp/agent.test XDG_RUNTIME_DIR="$T/run" sh "$REPO/install.sh" > "$T/out" 2>&1
check "install.sh exits 0" [ $? -eq 0 ]
check "a running copy keeps its old file (replaced, not rewritten)" [ "$(cat <&8)" = '# an older fix-ssh' ]
exec 8<&-
check "fix-ssh replaced" same scripts/fix-ssh.sh "$HOME/.local/bin/fix-ssh"
check "no half-written files left behind" [ -z "$(find "$HOME" "$ROOT" -name '.*.dotfiles-new')" ]

check "viber-reconnect installed" same scripts/viber-reconnect.sh "$ROOT/usr/local/sbin/viber-reconnect"
check "as root, by sudo"          grep -q "^sudo .*/usr/local/sbin/viber-reconnect" "$CALLS"
check "its wake unit installed"   same etc/systemd/system/viber-reconnect.service "$ROOT/etc/systemd/system/viber-reconnect.service"
check "the unit is enabled after a reload" sh -c 'grep -n -x -e "systemctl daemon-reload" -e "systemctl enable --quiet viber-reconnect.service" "$1" | cut -d: -f2 | paste -sd, | grep -q "systemctl daemon-reload,systemctl enable --quiet viber-reconnect.service"' _ "$CALLS"
check "but not started (it runs at the next wake)" sh -c '! grep -q -e "start viber-reconnect" -e "enable --now.*viber-reconnect" -e "restart viber-reconnect" "$1"' _ "$CALLS"
check "touchpad config"        same xorg.conf.d/40-libinput-touchpad.conf "$ROOT/etc/X11/xorg.conf.d/40-libinput-touchpad.conf"
check "ssh-control-reset hook" same etc/systemd/system-sleep/ssh-control-reset "$ROOT/etc/systemd/system-sleep/ssh-control-reset"
check "hook is executable"     [ -x "$ROOT/etc/systemd/system-sleep/ssh-control-reset" ]
check "no touchpad-resume hook (post-install owns it)" [ ! -e "$ROOT/etc/systemd/system-sleep/touchpad-resume" ]
check "ssh defaults"           same ssh/defaults.conf "$HOME/.ssh/config.d/dotfiles-defaults.conf"
check "devclip-watch unit"     same etc/systemd/user/devclip-watch.service "$HOME/.config/systemd/user/devclip-watch.service"
check "devclip-watch login entry" same etc/autostart/devclip-watch.desktop "$HOME/.config/autostart/devclip-watch.desktop"
check "clip-guard"             same scripts/clip-guard.py "$HOME/.local/bin/clip-guard"
check "clip-guard executable"  [ -x "$HOME/.local/bin/clip-guard" ]
check "clip-guard unit"        same etc/systemd/user/clip-guard.service "$HOME/.config/systemd/user/clip-guard.service"
check "clip-guard login entry" same etc/autostart/clip-guard.desktop "$HOME/.config/autostart/clip-guard.desktop"
check "no tmux config (debian-server-baselines owns it)" [ ! -e "$HOME/.tmux.conf" ]
check "bash additions"         same bash/exports.sh "$HOME/.config/dotfiles/exports.sh"
for tool in vscode-ssh-budget fix-ssh reset-vscode recon check-dev check-net devclip agents; do
    check "$tool installed"     same "scripts/$tool.sh" "$HOME/.local/bin/$tool"
    check "$tool executable"    [ -x "$HOME/.local/bin/$tool" ]
done
check "VS Code settings merged, existing key kept" python3 -c '
import json, sys
s = json.load(open(sys.argv[1])); new = json.load(open(sys.argv[2]))
sys.exit(not (s["editor.fontSize"] == 15 and all(s[k] == v for k, v in new.items())))
' "$HOME/.config/Code/User/settings.json" "$REPO/vscode/settings.json"
check "nothing installed when xclip and notify-send exist" sh -c '! grep -q -e "install -y xclip" -e "install -y libnotify-bin" "$1"' _ "$CALLS"
check "devclip-watch gets the session's agent" grep -qx 'SSH_AUTH_SOCK=/tmp/agent.test' "$T/run/devclip-watch.env"
check "devclip-watch started in a desktop session" grep -qx 'systemctl --user restart devclip-watch.service' "$CALLS"
check "clip-guard started in a desktop session" grep -qx 'systemctl --user restart clip-guard.service' "$CALLS"
check "an unrecorded older copy is replaced" same scripts/fix-ssh.sh "$HOME/.local/bin/fix-ssh"
check "and kept aside, said in passing" grep -q "Replaced an unrecorded copy of $HOME/.local/bin/fix-ssh" "$T/out"
check "not as an edit for you to look at" sh -c '! grep -q "fix-ssh had changes made on this machine" "$1"' _ "$T/out"
check "a symlink at a destination is replaced by the file" [ ! -L "$HOME/.local/bin/dev" ]
check "and the file behind it is untouched" grep -qx 'not ours' "$T/elsewhere"
check "the record lists every installed file" [ "$(wc -l < "$STATE/manifest")" -eq "$(grep -c '^ *put ' "$REPO/install.sh")" ]
check "each record line is sum, source sum, source, destination" \
    awk -F'\t' 'NF != 4 || length($1) != 64 || length($2) != 64 { bad = 1 } END { exit bad }' "$STATE/manifest"
check "the record holds the real path of /etc files" grep -q "$(printf '\t')/etc/X11/xorg.conf.d/40-libinput-touchpad.conf\$" "$STATE/manifest"

env -u DISPLAY sh "$REPO/install.sh" > "$T/out2" 2>&1
check "a second run exits 0" [ $? -eq 0 ]
check "ssh Include appended once"  [ "$(grep -c 'config.d/dotfiles-defaults.conf' "$HOME/.ssh/config")" -eq 1 ]
check "clip-guard not started without a display" [ "$(grep -cx 'systemctl --user restart clip-guard.service' "$CALLS")" -eq 1 ]
check "devclip-watch not started without a display" [ "$(grep -cx 'systemctl --user restart devclip-watch.service' "$CALLS")" -eq 1 ]
check "bashrc block appended once" [ "$(grep -c '.config/dotfiles/exports.sh' "$HOME/.bashrc")" -eq 2 ]

# --- install.sh --check: drift between this machine, the record and the repo.
calls_before=$(wc -l < "$CALLS")
sh "$REPO/install.sh" --check > "$T/chk" 2>&1
check "--check after an install: exit 0" [ $? -eq 0 ]
check "and says everything matches" grep -q '^All [0-9]* installed files match the repo\.$' "$T/chk"
check "--check runs no sudo, systemctl or apt" [ "$(wc -l < "$CALLS")" -eq "$calls_before" ]
# A copy of the checkout to change, standing in for a later git pull.
mkdir -p "$T/repo"
tar -C "$REPO" --exclude=.git -cf - . | tar -C "$T/repo" -xf -
echo '# local tweak' >> "$HOME/.local/bin/reset-vscode"
rm "$HOME/.local/bin/check-dev"
echo '# newer' >> "$T/repo/scripts/fix-ssh.sh"
rm "$T/repo/scripts/recon.sh"
echo '# a new step' >> "$T/repo/install.sh"
echo '# newer, copied by hand' >> "$T/repo/scripts/check-net.sh"
cp "$T/repo/scripts/check-net.sh" "$HOME/.local/bin/check-net"
sh "$T/repo/install.sh" --check > "$T/chk2" 2>&1
check "--check with drift: exit 1" [ $? -eq 1 ]
after() { grep -A1 -x "  $1" "$T/chk2" | tail -1 | grep -q "$2"; }
check "a copy edited here is reported"        after "$HOME/.local/bin/reset-vscode" 'changed on this machine'
check "a deleted copy is reported"            after "$HOME/.local/bin/check-dev" 'missing'
check "a copy behind the repo is reported"    after "$HOME/.local/bin/fix-ssh" 'older than the repo'
check "a file gone from the repo is reported" after "$HOME/.local/bin/recon" 'no longer in the repo'
check "a changed install.sh is reported"      after install.sh 'changed since the last install'
check "a hand-copied repo version is not called an edit" after "$HOME/.local/bin/check-net" 'matches the repo, not the record'
check "only those six"                        grep -qx '6 differences from the repo (install.sh puts them right).' "$T/chk2"
check "--check without a record says to install" sh -c 'HOME="$1" sh "$2" --check | grep -q "run install.sh once"' _ "$T/nohome" "$REPO/install.sh"

# The next install: the edited copy is replaced but kept aside, and the missing
# one comes back.
sh "$REPO/install.sh" > "$T/out6" 2>&1
check "an install over drift exits 0" [ $? -eq 0 ]
check "the edited copy is replaced" same scripts/reset-vscode.sh "$HOME/.local/bin/reset-vscode"
kept=$(find "$STATE/local-edits" -path '*/.local/bin/reset-vscode' 2> /dev/null)
check "and the local version is kept aside" grep -qx '# local tweak' "$kept"
check "and the report says where" grep -q "reset-vscode had changes made on this machine.*$kept" "$T/out6"
check "the deleted copy is back" same scripts/check-dev.sh "$HOME/.local/bin/check-dev"
check "an unchanged copy is not kept aside" [ -z "$(find "$STATE/local-edits" -path '*/check-dev')" ]

# Removal: a record from an earlier install that also placed a tool and a user
# service this one no longer installs, and a third file since changed here.
for f in old-tool old-edited; do echo "#!/bin/sh" > "$HOME/.local/bin/$f"; done
# old.service stands in for one still provided (and enabled) elsewhere, the
# way post-install ships wifi-watchdog.service; lone.service for one that isn't;
# stat.service for one that is only static there; broke.service for one enabled
# there that fails to start.
units="old lone stat broke"
for u in $units; do echo '[Unit]' > "$HOME/.config/systemd/user/$u.service"; done
for f in "$HOME/.local/bin/old-tool" "$HOME/.local/bin/old-edited" $(for u in $units; do echo "$HOME/.config/systemd/user/$u.service"; done); do
    printf '%s\t%s\tscripts/gone.sh\t%s\n' "$(sha256sum < "$f" | cut -d' ' -f1)" "$(sha256sum < "$f" | cut -d' ' -f1)" "$f" >> "$STATE/manifest"
done
echo 'echo mine' >> "$HOME/.local/bin/old-edited"
NOT_ENABLED=lone.service STATIC=stat.service FAIL_START=broke.service sh "$REPO/install.sh" > "$T/out7" 2>&1
check "an install with leftovers exits 0" [ $? -eq 0 ]
check "a tool no longer installed is removed" [ ! -e "$HOME/.local/bin/old-tool" ]
check "a unit no longer installed is removed" [ ! -e "$HOME/.config/systemd/user/old.service" ]
check "after being stopped and disabled" grep -qx 'systemctl --user disable --now old.service' "$CALLS"
check "the copy provided elsewhere starts now, not at next login" \
    grep -qx 'systemctl --user start old.service' "$CALLS"
check "after the reload that makes it visible" sh -c 'grep -n -x -e "systemctl --user daemon-reload" -e "systemctl --user start old.service" "$1" | tail -2 | cut -d: -f2 | paste -sd, | grep -qx "systemctl --user daemon-reload,systemctl --user start old.service"' _ "$CALLS"
check "one provided nowhere else is not started" sh -c '! grep -qx "systemctl --user start lone.service" "$1"' _ "$CALLS"
check "one only static elsewhere is not started" sh -c '! grep -qx "systemctl --user start stat.service" "$1"' _ "$CALLS"
check "a start that fails is not reported as started" sh -c '! grep -q "Started broke.service" "$1"' _ "$T/out7"
check "and is reported as needing you" grep -q 'broke.service is enabled elsewhere on this system but failed to start' "$T/out7"
check "while the one that started is reported" grep -q 'Started old.service' "$T/out7"
check "one changed here is kept" grep -qx 'echo mine' "$HOME/.local/bin/old-edited"
check "and the report says so" grep -q 'old-edited is no longer installed by the repo but was changed' "$T/out7"
check "the record forgets what was removed" sh -c '! grep -q -e old-tool -e old.service -e lone.service -e stat.service -e broke.service "$1"' _ "$STATE/manifest"
check "files still installed are not removed" same scripts/dev.sh "$HOME/.local/bin/dev"

# A failed run keeps the last good record.
cp "$STATE/manifest" "$T/manifest.good"

# The old one-liner (curl ... | sh) has no checkout next to it: refuse, say how.
mkdir -p "$T/fresh"
(cd "$T" && HOME="$T/fresh" sh < "$REPO/install.sh") > "$T/out3" 2>&1
check "piped run outside a clone fails" [ $? -ne 0 ]
check "and says to clone" grep -q 'gh repo clone' "$T/out3"
check "and installs nothing" [ -z "$(ls -A "$T/fresh")" ]

# The closing report of the first run: every step listed as installed, and
# what is left for the user (xinput finds no touchpad; this PATH lacks
# ~/.local/bin, as a shell started before the install would).
installed_count() { sed -n '/^Installed:$/,/^Needs you:$/p' "$1" | grep -c '^  - '; }
# Every step() call in install.sh, counted from the script itself so a new
# step can't leave this number behind.
steps=$(grep -c '^step ' "$REPO/install.sh")
check "report lists all $steps steps as installed" [ "$(installed_count "$T/out")" -eq "$steps" ]
check "report asks for a re-login for the touchpad" grep -q 'log out and back in for the touchpad speed' "$T/out"
check "report asks for a new terminal"  grep -q 'open a new terminal' "$T/out"
check "report claims no error"          sh -c '! grep -q "Stopped with an error" "$1"' _ "$T/out"

# A failing step: the run stops, the report names that step, lists only what
# finished before it, and shows no needs-you list.
stub sudo 'case "$*" in *system-sleep*) exit 1;; esac
for a; do shift; case $a in /etc/*|/usr/local/*) set -- "$@" "$ROOT$a";; *) set -- "$@" "$a";; esac; done
exec "$@"'
sh "$REPO/install.sh" > "$T/out4" 2>&1
check "a failing step exits non-zero"   [ $? -ne 0 ]
check "report names the failed step"    grep -q 'while installing: ssh-control-reset sleep hook' "$T/out4"
check "steps before it are listed"      grep -qx '  - recon' "$T/out4"
check "steps after it are not"          sh -c '! grep -qx "  - check-dev" "$1"' _ "$T/out4"
check "no needs-you list after a failure" sh -c '! grep -q "^Needs you:" "$1"' _ "$T/out4"
stub sudo 'exit 1'
sh "$REPO/install.sh" > "$T/out5" 2>&1
check "a failed run keeps the last good record" cmp -s "$T/manifest.good" "$STATE/manifest"
check "failing first step names it"     grep -q 'while installing: touchpad speed' "$T/out5"
check "and lists nothing as installed"  sh -c '! grep -q "^Installed:" "$1"' _ "$T/out5"

# --- VS Code settings.json with comments (VS Code allows them): never rewritten.
stub sudo 'for a; do shift; case $a in /etc/*|/usr/local/*) set -- "$@" "$ROOT$a";; *) set -- "$@" "$a";; esac; done
exec "$@"'
vs="$HOME/.config/Code/User/settings.json"
printf '%s\n' '{' '    // font' '    "editor.fontSize": 15, /* big */' '    "url": "http://x//y",' '}' > "$vs"
cp "$vs" "$T/vs.before"
sh "$REPO/install.sh" > "$T/out8" 2>&1
check "settings with comments: the install still exits 0" [ $? -eq 0 ]
check "and the file is left exactly as it was" cmp -s "$T/vs.before" "$vs"
check "and the report names each missing setting" sh -c 'grep "add to ~/.config/Code/User/settings.json by hand" "$1" | grep -q "\"remote.SSH.connectTimeout\": 60.*\"remote.SSH.useLocalServer\": true"' _ "$T/out8"
printf '%s\n' '{' '    // set by hand' '    "remote.SSH.connectTimeout": 60,' '    "remote.SSH.useLocalServer": true,' '    "s": "a,}",' '}' > "$vs"
cp "$vs" "$T/vs.before"
sh "$REPO/install.sh" > "$T/out9" 2>&1
check "settings with comments, already set: left alone" cmp -s "$T/vs.before" "$vs"
check "and nothing asked of you about them" sh -c '! grep -q "settings.json" "$1"' _ "$T/out9"
check "and the step counts as installed" grep -qx '  - VS Code Remote-SSH keep-alives' "$T/out9"
echo '{ "a": ' > "$vs"
sh "$REPO/install.sh" > "$T/out10" 2>&1
check "unreadable settings: the install still exits 0" [ $? -eq 0 ]
check "and asks you to fix the file" grep -q 'fix ~/.config/Code/User/settings.json' "$T/out10"

# --- Viber uninstalled: its wake unit and script go, and the unit is disabled.
stub sudo 'echo "sudo $*" >> "$CALLS"
for a; do shift; case $a in /etc/*|/usr/local/*) set -- "$@" "$ROOT$a";; *) set -- "$@" "$a";; esac; done
exec "$@"'
echo '{}' > "$vs"
rm "$ROOT/opt/viber/Viber"
: > "$CALLS"
sh "$REPO/install.sh" > "$T/out11" 2>&1
check "Viber gone: the install still exits 0" [ $? -eq 0 ]
check "and says the step was skipped" grep -q 'Skipped: Viber is not installed' "$T/out11"
check "its script is removed" [ ! -e "$ROOT/usr/local/sbin/viber-reconnect" ]
check "its unit is removed" [ ! -e "$ROOT/etc/systemd/system/viber-reconnect.service" ]
check "after being disabled" grep -qx 'systemctl disable --quiet viber-reconnect.service' "$CALLS"
check "and systemd is reloaded afterwards" sh -c 'tail -n +"$(grep -n -x "systemctl disable --quiet viber-reconnect.service" "$1" | tail -1 | cut -d: -f1)" "$1" | grep -qx "systemctl daemon-reload"' _ "$CALLS"
check "and it is not listed as installed" sh -c '! grep -qx "  - viber-reconnect" "$1"' _ "$T/out11"

[ "$fails" -eq 0 ] || { echo "--- install output"; cat "$T/out"; }
exit "$fails"
