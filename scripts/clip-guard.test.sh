#!/usr/bin/env bash
# Tests for clip-guard against a real Xfce Terminal on a private X display
# (Xvfb), so this machine's clipboard is never touched. Needs Xvfb, xdotool,
# xclip and xfce4-terminal; a missing one fails the run rather than skipping.
#   bash scripts/clip-guard.test.sh
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
for tool in Xvfb xdotool xclip xfce4-terminal dbus-run-session python3; do
    command -v "$tool" > /dev/null || { echo "FAIL  $tool is needed to run these tests"; exit 1; }
done
T=$(mktemp -d)
pids=()
cleanup() {
    for p in "${pids[@]}"; do kill "$p" 2> /dev/null; done
    rm -rf "$T"
}
trap cleanup EXIT

fails=0
check() {
    local want=$1 got=$2 desc=$3
    if [ "$want" = "$got" ]; then
        printf 'ok    %s\n' "$desc"
    else
        printf 'FAIL  %s: want %q, got %q\n' "$desc" "$want" "$got"
        fails=$((fails + 1))
    fi
}

# A private display: Xvfb picks a free number and writes it to fd 3.
exec 3> "$T/display"
Xvfb -displayfd 3 -screen 0 1024x768x24 -nolisten tcp > /dev/null 2>&1 &
pids+=($!)
exec 3>&-
for _ in $(seq 50); do [ -s "$T/display" ] && break; sleep 0.1; done
DISPLAY=":$(cat "$T/display")"
export DISPLAY
unset WAYLAND_DISPLAY

dbus-run-session -- xfce4-terminal --disable-server -x sleep 600 > /dev/null 2>&1 &
pids+=($!)
win=""
for _ in $(seq 50); do
    win=$(xdotool search --onlyvisible --class xfce4-terminal 2> /dev/null | tail -1)
    [ -n "$win" ] && break
    sleep 0.2
done
[ -n "$win" ] || { echo "FAIL  the test terminal never opened"; exit 1; }
# Found as soon as it is created; give it time to finish starting up.
sleep 2

clip() { xclip -o -selection clipboard 2> /dev/null; }
put() { printf '%s' "$1" | xclip -selection clipboard; sleep 0.3; }
# The terminal's Copy with nothing selected, as Cmd+C sends it.
# No window manager here: focus the terminal so the key reaches it.
terminal_copy() {
    xdotool windowfocus --sync "$win" 2> /dev/null
    xdotool key --window "$win" ctrl+shift+c 2> /dev/null
    sleep 0.8
}

# Control, without the guard: the terminal really does empty the clipboard.
put 'copied in tmux on dev'
terminal_copy
check "" "$(clip)" "without the guard, the terminal's empty Copy empties the clipboard"

python3 "$REPO/scripts/clip-guard.py" 2> "$T/log" &
guard=$!
pids+=("$guard")
sleep 1

put 'copied in tmux on dev'
terminal_copy
check "copied in tmux on dev" "$(clip)" "with the guard, the text the terminal emptied is put back"
terminal_copy
check "copied in tmux on dev" "$(clip)" "and again on a second empty Copy"

put 'a newer copy'
terminal_copy
check "a newer copy" "$(clip)" "it puts back the latest text, not the first"

# Another app emptying the clipboard on purpose, like a password manager
# clearing a copied password: respected, and nothing comes back later.
put 'a password'
put ''
check "" "$(clip)" "another app emptying the clipboard is left alone"
terminal_copy
check "" "$(clip)" "and a later terminal Copy does not bring the cleared text back"

check "yes" "$(kill -0 "$guard" 2> /dev/null && echo yes)" "the guard is still running"
check "0" "$(grep -c -e 'copied in tmux' -e 'password' -e 'newer copy' "$T/log")" \
    "its log never contains clipboard text"
check "yes" "$(grep -q 'put the previous text back' "$T/log" && echo yes)" "its log records each restore"

if [ "$fails" -ne 0 ]; then
    echo "--- guard log"
    cat "$T/log"
    echo "$fails failed"
    exit 1
fi
echo "all passed"
