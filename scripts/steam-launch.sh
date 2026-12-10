#!/usr/bin/env bash
# steam-launch: start Steam, and show a progress bar while it updates itself.
#
# Steam's updater on this laptop always picks its text-only UI ("Using update
# UI: console" on every launch logged since 2026-04). It writes its progress
# to ~/.steam/root/logs/updateui_child.txt and opens no window, so a large
# update after weeks away looks like Steam doing nothing for many minutes.
# This follows that log and mirrors it in a zenity progress bar:
#
#   - shown only once the updater logs "Show window", so a launch with
#     nothing to update shows nothing;
#   - closed when that updater session ends ("No more messages are expected"
#     or "Destroy window"), or when Steam exits first;
#   - closing the bar by hand only hides it: Steam carries on.
#
# With Steam already running it hands straight to the Steam launcher, which
# passes the request (a steam:// link, or just "show the window") to that
# instance. The script never waits on Steam itself: it exits once the update
# is over and leaves Steam running.
#
# STEAM_BIN and STEAM_ROOT override the paths (the tests use them).
set -uo pipefail

STEAM_BIN=${STEAM_BIN:-/usr/games/steam}
STEAM_ROOT=${STEAM_ROOT:-$HOME/.steam/root}

# True when this user already runs the Steam client (process name "steam";
# the launcher scripts are bash, so they don't match).
steam_running() {
    pgrep -u "$(id -u)" -x steam > /dev/null 2>&1
}

# One status message, made fit for the bar's label: control characters
# dropped, Pango markup characters escaped (zenity renders the label as
# markup), and "Downloading update (N of M KB)..." given in MB.
label() {
    local s=$1 done_kb total_kb
    s=${s//[[:cntrl:]]/}
    if [[ $s =~ ^Downloading\ update\ \(([0-9]+)\ of\ ([0-9]+)\ KB\)\.\.\.$ ]]; then
        done_kb=${BASH_REMATCH[1]}
        total_kb=${BASH_REMATCH[2]}
        s="Downloading update: $(((done_kb + 512) / 1024)) of $(((total_kb + 512) / 1024)) MB"
    fi
    # Quoted replacements: bash 5.2 reads a bare & in one as the matched text.
    s=${s//&/'&amp;'}
    s=${s//</'&lt;'}
    s=${s//>/'&gt;'}
    printf '%s\n' "$s"
}

# Reads updater log lines on stdin and prints one event per line: "show",
# "pct N", "msg TEXT", and "end" when the updater session is over, after
# which it stops reading.
feed() {
    local line n
    while IFS= read -r line; do
        # Each line starts with a "[date time] " stamp.
        line=${line#\[*\] }
        case $line in
            'Show window') echo show ;;
            'Set percent complete: '*)
                n=${line#Set percent complete: }
                [[ $n =~ ^[0-9]{1,3}$ ]] && ((n <= 100)) && echo "pct $n"
                ;;
            'Set status message: '*) echo "msg $(label "${line#Set status message: }")" ;;
            'No more messages are expected - exiting' | 'Destroy window')
                echo end
                return 0
                ;;
        esac
    done
}

# Reads feed's events and drives the bar: starts zenity on "show", feeds it
# the percentage and label, and closes it at "end" or when the events stop.
# A bar the user closed takes no more writes; nothing else changes.
bar() {
    local ev text='Checking for available updates...' fd=0 pid=''
    while IFS= read -r ev; do
        case $ev in
            show)
                [ -n "$pid" ] && continue
                exec {fd}> >(exec zenity --progress --title=Steam --width=420 \
                    --no-cancel --percentage=0 --text="Steam is updating itself" 2> /dev/null)
                pid=$!
                printf '# %s\n' "$text" 1>&"$fd" 2> /dev/null || fd=0
                ;;
            'pct '*) ((fd)) && { printf '%s\n' "${ev#pct }" 1>&"$fd" 2> /dev/null || fd=0; } ;;
            'msg '*)
                text=${ev#msg }
                ((fd)) && { printf '# %s\n' "$text" 1>&"$fd" 2> /dev/null || fd=0; }
                ;;
            end) break ;;
        esac
    done
    if [ -n "$pid" ]; then
        ((fd)) && exec {fd}>&-
        kill "$pid" 2> /dev/null
    fi
    return 0
}

main() {
    if steam_running; then
        exec "$STEAM_BIN" "$@"
    fi
    local log="$STEAM_ROOT/logs/updateui_child.txt" size tail_pid steam_pid guard_pid
    # A closed bar must not end this script mid-update.
    trap '' PIPE
    # Read from the byte where the log ends now, before Steam starts: "tail
    # -n 0" would start wherever the log ends once tail gets going, and lines
    # Steam wrote before then would be lost. -F also waits for the file on a
    # first launch, before it exists (size 0: read it from the start).
    size=$(stat -c %s "$log" 2> /dev/null || echo 0)
    exec 3< <(exec tail -c "+$((size + 1))" -F "$log" 2> /dev/null)
    tail_pid=$!
    "$STEAM_BIN" "$@" &
    steam_pid=$!
    # If Steam exits before its updater session ends, stop following the log
    # so the bar closes instead of waiting for lines that will never come.
    (
        while kill -0 "$steam_pid" 2> /dev/null; do sleep 2; done
        kill "$tail_pid" 2> /dev/null
    ) &
    guard_pid=$!
    feed <&3 | bar
    kill "$tail_pid" "$guard_pid" 2> /dev/null
    exec 3<&-
    return 0
}

# Sourced (by the tests): define, don't run.
(return 0 2> /dev/null) && return 0
main "$@"
