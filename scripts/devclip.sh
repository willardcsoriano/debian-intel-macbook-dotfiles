#!/usr/bin/env bash
set -uo pipefail

# Puts text from a remote host (the dev VM by default) on this machine's
# clipboard. Selecting inside a remote tmux works -- the drag lands in tmux's
# own paste buffer, and so does a copy made in Claude Code running in tmux --
# but the last hop to the local clipboard does not: VTE terminals (XFCE
# Terminal) drop the OSC 52 sequence tmux sends. This fetches the text over
# SSH instead and hands it to xclip. See notes/dev-clipboard.md.
#
#   devclip                  the last selection made in tmux on the host
#   devclip claude           the last Claude Code /copy on the host
#   devclip SESSION [LINES]  a tmux session's visible window plus LINES of
#                            history above it (default 2000)
#   devclip watch            keep running: put every new tmux copy on the
#                            host on this clipboard as it happens (the
#                            devclip-watch user service runs this)
#
# DEVCLIP_HOST overrides the host (default: dev).

HOST="${DEVCLIP_HOST:-dev}"

usage() {
    sed -n '/^#   devclip /,/^# DEVCLIP_HOST/p' "$0" | sed 's/^# \{0,3\}//' >&2
    exit 2
}

remote() { ssh -o ConnectTimeout=10 -o BatchMode=yes "$HOST" "$1"; }

log() { printf 'devclip watch: %s\n' "$*" >&2; }

# Text from the host is untrusted, and a terminal acts on control characters
# in a paste: an escape sequence can end bracketed paste and run the rest of
# the paste as typed commands. So every copy loses its control characters --
# C0 (ESC, CR and NUL included), DEL, and C1 written as UTF-8 (U+0080 to
# U+009F) -- keeping tab and newline. It also loses the invisible characters
# that make a command look different from what runs: bidirectional controls
# (U+200E, U+200F, U+061C, U+202A to U+202E, U+2066 to U+2069), zero-width
# space U+200B, word joiner U+2060, byte-order mark U+FEFF and soft hyphen
# U+00AD. Zero-width (non-)joiners stay: emoji and some scripts need them.
# Each pattern starts with a UTF-8 lead byte, which never occurs inside
# another character, so no pattern can cut into one.
plain() {
    tr -d '\000-\010\013-\037\177' | LC_ALL=C sed '
        s/\xc2[\x80-\x9f]//g
        s/\xc2\xad//g
        s/\xd8\x9c//g
        s/\xe2\x80[\x8b\x8e\x8f\xaa-\xae]//g
        s/\xe2\x81[\xa0\xa6-\xa9]//g
        s/\xef\xbb\xbf//g'
}

# Says on screen that the clipboard just changed, so a change you did not make
# is visible: the host can replace the clipboard at any moment, not only when
# you copy. The count only, never the text. Transient, so the notification
# log keeps no record; bounded, so a stuck notification daemon cannot hold up
# the next copy; skipped when notify-send is missing.
notify() {
    command -v notify-send > /dev/null 2>&1 || return 0
    timeout 5 notify-send -a devclip -u low -t 4000 -e "Clipboard replaced from $HOST" "$1" 2> /dev/null || true
}

# Fetches buffer $1 over the watcher's own connection (the master at
# $dir/cm) and puts it, without control characters, on the clipboard, unless
# that leaves it empty or the same as the last copy on this connection
# (Claude Code writes two identical buffers per copy). The text never passes
# through the shell: ssh writes it to a file that plain and xclip read, so
# it is exact for any bytes and fast at any size.
copy_buffer() {
    # The name sits in single quotes for the host's shell; relay has made
    # sure it holds none. -n: relay's input is the control connection, which
    # this ssh must not read.
    if ! ssh -n -T -o BatchMode=yes -o ControlMaster=no -o ControlPath="$dir/cm" "$HOST" \
        "tmux show-buffer -b '$1'" > "$dir/new" 2> /dev/null; then
        return 0 # deleted before it was fetched
    fi
    plain < "$dir/new" > "$dir/clean"
    [ -s "$dir/clean" ] || return 0
    ! cmp -s "$dir/clean" "$dir/last" || return 0
    if xclip -selection clipboard < "$dir/clean"; then
        mv "$dir/clean" "$dir/last"
        # Never the text itself: it can be anything, secrets included.
        local count
        count="$(awk 'END { print NR }' "$dir/last") lines, $(wc -m < "$dir/last" | tr -d ' ') characters"
        log "copied $count from $HOST"
        notify "$count"
    else
        log "xclip failed; is the desktop session still running?"
    fi
}

# Reads one tmux control-mode connection and copies each paste buffer tmux
# announces. Replies to commands tmux runs for this client (from its config,
# say) arrive framed as `%begin TIME NUM FLAGS`, unescaped lines, then `%end`
# or `%error` with the same fields, so everything inside one is skipped up to
# the exact matching line: a notification-shaped line there is output, not
# an event.
relay() {
    local line name tag="" connected=0
    while IFS= read -r line; do
        if [ -n "$tag" ]; then
            [ "$line" != "%end $tag" ] && [ "$line" != "%error $tag" ] || tag=""
            continue
        fi
        [ "$connected" -eq 1 ] || { log "connected to tmux on $HOST"; connected=1; }
        case "$line" in
            '%begin '*) tag=${line#%begin } ;;
            '%paste-buffer-changed '*)
                name=${line#%paste-buffer-changed }
                # Single quotes take no escapes, so a name holding one cannot
                # be quoted; tmux's own names (bufferN) never do.
                case "$name" in *"'"*) log "skipped a buffer whose name holds a quote"; continue ;; esac
                copy_buffer "$name"
                ;;
        esac
    done
}

# Keeps one control-mode connection to tmux on the host open, reconnecting
# after a drop (wifi, suspend, a reboot of the host) with a growing pause.
# The connection is its own SSH session and the master for nothing but this
# watcher's fetches, never the shared ControlMaster, so a master frozen by
# suspend cannot hang it, and keep-alives notice a dead link within 30
# seconds. The client is read-only and ignores size, so it never
# types into or resizes a session; it attaches to whichever session tmux picks
# and follows tmux to another one if that session ends.
#
# ssh and the pause between attempts run in the background with their PIDs
# kept, and relay and wait run in this shell, so a stop signal is handled at
# once and ends exactly those two: killing only this script must not leave a
# connection, and a tmux client on the host, running without it.
watch() {
    local dir="" rc err delay=2 started child=""
    trap '[ -z "$child" ] || kill "$child" 2> /dev/null; [ -z "$dir" ] || rm -rf "$dir"; exit 0' TERM INT HUP
    log "watching $HOST for copies"
    while :; do
        # Under the runtime dir, which the unit's sandbox leaves writable.
        dir=$(mktemp -d -p "${XDG_RUNTIME_DIR:-/tmp}") || exit 1
        # tmux leaves control mode at end of input, so its input is a FIFO
        # this shell holds open and never writes to.
        mkfifo "$dir/in" "$dir/out" || exit 1
        exec 3<> "$dir/in"
        started=$SECONDS
        ssh -T -o BatchMode=yes -o ConnectTimeout=10 \
            -o ControlMaster=yes -o ControlPath="$dir/cm" -o ControlPersist=no \
            -o ServerAliveInterval=10 -o ServerAliveCountMax=3 "$HOST" \
            'exec tmux -C attach -f no-output,ignore-size,read-only' <&3 > "$dir/out" 2> "$dir/err" &
        child=$!
        relay < "$dir/out"
        wait "$child"
        rc=$?
        exec 3>&-
        err=$(tail -n 1 "$dir/err" 2> /dev/null)
        log "connection to $HOST ended (ssh exit $rc)${err:+: $err}"
        rm -rf "$dir"
        dir=""
        # A connection that held for a minute was healthy: start over at 2s.
        [ $((SECONDS - started)) -lt 60 ] || delay=2
        sleep "$delay" &
        child=$!
        wait "$child"
        child=""
        delay=$((delay * 2 > 60 ? 60 : delay * 2))
    done
}

case "${1:-}" in
    -h | --help) usage ;;
    "")
        what="the last tmux selection"
        cmd='tmux show-buffer'
        ;;
    claude)
        [ $# -eq 1 ] || usage
        what="the last Claude Code /copy"
        # Claude Code writes /copy's text under its per-user temp folder. The
        # single quotes are deliberate: this expands on the host, not here.
        # shellcheck disable=SC2016
        cmd='cat "${TMPDIR:-/tmp}/claude-$(id -u)/response.md"'
        ;;
    watch)
        [ $# -eq 1 ] || usage
        what=watch
        ;;
    *)
        [ $# -le 2 ] || usage
        session=$1
        lines=${2:-2000}
        case "$session" in *[!A-Za-z0-9._-]*) echo "devclip: not a tmux session name: $session" >&2; exit 2 ;; esac
        case "$lines" in '' | *[!0-9]*) echo "devclip: LINES must be a number: $lines" >&2; exit 2 ;; esac
        what="tmux session $session (window plus $lines lines of history)"
        # -J joins lines tmux wrapped, so long lines paste as one.
        cmd="tmux capture-pane -p -J -S -$lines -t '$session'"
        ;;
esac

if ! command -v xclip > /dev/null 2>&1; then
    echo "devclip: xclip is not installed (sudo apt install xclip)" >&2
    exit 1
fi

if [ "$what" = watch ]; then
    watch
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
if ! remote "$cmd" > "$tmp" 2> "$tmp.err"; then
    echo "devclip: could not read $what on $HOST:" >&2
    sed 's/^/  /' "$tmp.err" >&2
    rm -f "$tmp.err"
    exit 1
fi
rm -f "$tmp.err"
plain < "$tmp" > "$tmp.plain" && mv "$tmp.plain" "$tmp"
if [ ! -s "$tmp" ]; then
    echo "devclip: $what on $HOST is empty; nothing copied" >&2
    exit 1
fi

xclip -selection clipboard < "$tmp"
printf 'Copied %s from %s: %s lines, %s characters.\n' "$what" "$HOST" \
    "$(awk 'END { print NR }' "$tmp")" "$(wc -m < "$tmp" | tr -d ' ')"
