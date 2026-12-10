#!/usr/bin/env bash
# devclip against stub ssh and xclip: what it asks the host for, what reaches
# the clipboard, and how it refuses bad input or a failed fetch.
#   bash scripts/devclip.test.sh
# Stub bodies are single-quoted on purpose: they expand when the stub runs
# (SC2016); the check helpers are called through check "$@" (SC2317).
# shellcheck disable=SC2016,SC2317
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/devclip.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
export CALLS="$T/calls" CLIP="$T/clip" REPLY_FILE="$T/reply" REPLY_STATUS="$T/status"
export CLIPS="$T/clips" CONNS="$T/conns" BUFS="$T/bufs" CMDS="$T/cmds" ARGS="$T/args" NOTES="$T/notes"
mkdir -p "$CLIPS" "$CONNS" "$BUFS"

stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
# ssh: record the host and command, answer with the prepared reply and status.
# For `tmux -C attach` it plays tmux's control mode instead, following the
# script $CONNS/N for the Nth connection (none left: no server running):
#   emit LINE    print LINE as tmux would
#   err LINE     print LINE on stderr, as ssh does when a link drops
#   exit N       drop the connection with status N
#   hold         stay connected (records its PID in $CONNS/held)
# For `tmux show-buffer -b 'NAME'` (the watcher's fetch) it prints $BUFS/NAME
# or fails as tmux does. Like real ssh it first reads its stdin to the end, so
# a fetch that does not give ssh -n swallows the notifications behind it.
cat > "$T/bin/ssh" <<'STUB'
#!/usr/bin/env bash
for a; do last=$a; done
echo "$last" >> "$CALLS"
case "$last" in
*"tmux -C attach"*)
    echo "$*" >> "$ARGS"
    n=$(( $(cat "$CONNS/count" 2> /dev/null || echo 0) + 1 )); echo "$n" > "$CONNS/count"
    [ -f "$CONNS/$n" ] || { echo "no server running on /tmp/tmux-1000/default" >&2; exit 1; }
    echo "%begin 1 1 0"; echo "%end 1 1 0"
    while read -r d arg; do
        case $d in
            emit) printf '%s\n' "$arg" ;;
            err) printf '%s\n' "$arg" >&2 ;;
            exit) exit "$arg" ;;
            hold) echo $$ > "$CONNS/held"; exec sleep 30 ;;
        esac
    done < "$CONNS/$n"
    exit 0 ;;
"tmux show-buffer -b '"*)
    case " $* " in *" -n "*) exec < /dev/null ;; esac
    cat > /dev/null
    echo "$last" >> "$CMDS"; echo "$*" >> "$ARGS.fetch"
    name=${last#"tmux show-buffer -b '"}; name=${name%"'"}
    [ -f "$BUFS/$name" ] || { echo "no buffer $name" >&2; exit 1; }
    cat "$BUFS/$name"; exit 0 ;;
esac
cat "$REPLY_FILE"; exit "$(cat "$REPLY_STATUS")"
STUB
chmod +x "$T/bin/ssh"
# notify-send: record each notice's arguments, one line per notice
stub notify-send 'echo "$*" >> "$NOTES"'
# xclip: keep every copy, numbered, and the latest as $CLIP
stub xclip 'n=$(( $(cat "$CLIPS/count" 2> /dev/null || echo 0) + 1 )); echo "$n" > "$CLIPS/count"
cat > "$CLIPS/$n"; cp "$CLIPS/$n" "$CLIP"'

fails=0
check() {
    local desc=$1; shift
    if "$@"; then printf 'ok    %s\n' "$desc"; else printf 'FAIL  %s\n' "$desc"; fails=$((fails + 1)); fi
}
# run REPLY STATUS ARGS...: devclip with the host answering REPLY and exiting STATUS
run() {
    printf '%s' "$1" > "$REPLY_FILE"; echo "$2" > "$REPLY_STATUS"; shift 2
    rm -f "$CALLS" "$CLIP"
    PATH="$T/bin:$PATH" bash "$SCRIPT" "$@" > "$T/out" 2> "$T/err"
    echo $? > "$T/rc"
}
rc_is() { [ "$(cat "$T/rc")" = "$1" ]; }
clip_is() { [ "$(cat "$CLIP" 2> /dev/null)" = "$1" ]; }
asked() { grep -qF -- "$1" "$CALLS"; }
no_call() { [ ! -e "$CALLS" ]; }

run $'line one\nline two\n' 0
check "default: exits 0"                    rc_is 0
check "default: asks for the tmux buffer"   asked 'tmux show-buffer'
check "default: buffer reaches clipboard"   clip_is $'line one\nline two'
check "default: reports what it copied"     grep -q '^Copied the last tmux selection from dev: 2 lines' "$T/out"
run 'one line, no newline' 0
check "a last line without a newline counts" grep -q ': 1 lines, 20 characters' "$T/out"

run 'reply' 0 claude
check "claude: reads Claude Code's /copy file" asked 'claude-$(id -u)/response.md'
check "claude: text reaches clipboard"      clip_is reply

run 'pane' 0 wfmc-1
check "session: captures with 2000 lines of history" asked "tmux capture-pane -p -J -S -2000 -t 'wfmc-1'"
run 'pane' 0 wfmc-1 300
check "session: LINES is passed through"    asked "-S -300 -t 'wfmc-1'"
check "session: says window plus history"   grep -q 'window plus 300 lines of history' "$T/out"

run 'x' 0 'bad;name'
check "hostile session name: refused"       rc_is 2
check "hostile session name: host never asked" no_call
run 'x' 0 wfmc-1 '10;rm'
check "non-numeric LINES: refused"          rc_is 2
check "non-numeric LINES: host never asked" no_call
run 'x' 0 claude extra
check "extra argument: usage, exit 2"       rc_is 2

run '' 0
check "empty buffer: exits 1"               rc_is 1
check "empty buffer: clipboard untouched"   sh -c '[ ! -e "$1" ]' _ "$CLIP"
check "empty buffer: says so"               grep -q 'is empty; nothing copied' "$T/err"

run 'no buffers' 1
check "host failure: exits 1"               rc_is 1
check "host failure: clipboard untouched"   sh -c '[ ! -e "$1" ]' _ "$CLIP"

DEVCLIP_HOST=other run 'x' 0
check "DEVCLIP_HOST names the host"         grep -q 'from other:' "$T/out"

# Control characters never reach the clipboard: an escape sequence in a paste
# can end bracketed paste and run what follows. Tab, newline and UTF-8 stay.
run "$(printf 'safe\033[201~echo pwned\r\302\233x\001\177\tok \303\261\n')" 0
check "control characters are stripped"     clip_is "$(printf 'safe[201~echo pwnedx\tok \303\261')"
# Invisible characters that make a command read differently from what runs:
# right-to-left override, isolates, zero-width space, marks, BOM, soft hyphen.
# Emoji joiners and ordinary punctuation stay.
run "$(printf 'rm\342\200\256x\342\201\246y\342\200\213z\342\200\216\330\234\357\273\277w\302\255v \360\237\221\250\342\200\215\360\237\221\251 \342\200\224')" 0
check "look-alike characters are stripped"  clip_is "$(printf 'rmxyzwv \360\237\221\250\342\200\215\360\237\221\251 \342\200\224')"
run "$(printf '\033\r\177')" 0
check "only control characters: exits 1"    rc_is 1
check "only control characters: says empty" grep -q 'is empty; nothing copied' "$T/err"

# watch: a scripted run of copies over two connections.
# A buffer whose text holds tmux's own framing, a tab and two trailing newlines.
printf 'line one\n%%end 1 2 1\n%%error 1 2 1\n\ttabbed\nlast line\n\n' > "$BUFS/b1"
cp "$BUFS/b1" "$BUFS/b2"
printf 'safe\033[201~echo pwned\r\302\233x\000\tok \342\200\256\303\261\n' > "$BUFS/hostile"
printf 'safe[201~echo pwnedx\tok \303\261\n' > "$T/hostile.plain"
printf '\033\r\177' > "$BUFS/onlyctl"
: > "$BUFS/empty"
printf 'second connection' > "$BUFS/b3"
printf '%s\n' \
    'emit %paste-buffer-changed b1' \
    'emit %paste-buffer-changed b2' \
    'emit %paste-buffer-changed hostile' \
    'emit %paste-buffer-changed onlyctl' \
    'emit %paste-buffer-changed gone' \
    'emit %begin 1 50 0' 'emit %paste-buffer-changed evil' 'emit %end 1 50 0' \
    "emit %paste-buffer-changed it's" \
    'emit %paste-buffer-changed empty' \
    'err Connection to dev closed by remote host.' 'exit 255' > "$CONNS/1"
printf '%s\n' 'emit %paste-buffer-changed b3' 'exit 0' > "$CONNS/2"
rm -rf "$CALLS" "$CLIP" "$CLIPS" "$NOTES"; mkdir -p "$CLIPS" "$T/run"
XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:$PATH" bash "$SCRIPT" watch > "$T/out" 2> "$T/err" &
watcher=$!
for _ in $(seq 100); do [ "$(cat "$CLIPS/count" 2> /dev/null)" = 3 ] && break; sleep 0.1; done
sleep 0.5
kill "$watcher"; wait "$watcher" 2> /dev/null
check "watch: a copy reaches the clipboard byte for byte" cmp -s "$BUFS/b1" "$CLIPS/1"
check "watch: a repeated copy lands once"    [ "$(cat "$CLIPS/count")" = 3 ]
check "watch: control characters are stripped" cmp -s "$T/hostile.plain" "$CLIPS/2"
check "watch: copies after a reconnect arrive" cmp -s "$BUFS/b3" "$CLIPS/3"
check "watch: fetches only buffers announced outside a reply" \
    [ "$(cat "$CMDS")" = "$(printf "tmux show-buffer -b '%s'\n" b1 b2 hostile onlyctl gone empty b3)" ]
check "watch: a quoted name is skipped and said" grep -q 'skipped a buffer whose name holds a quote' "$T/err"
check "watch: logs the drop with ssh's status" grep -q 'connection to dev ended (ssh exit 255)' "$T/err"
check "watch: logs ssh's reason for the drop" grep -q 'exit 255): Connection to dev closed by remote host.' "$T/err"
check "watch: logs counts, never the text"   sh -c '! grep -q "line one" "$1"' _ "$T/err"
check "watch: counts lines as the one-shot does" grep -q 'copied 6 lines, ' "$T/err"
check "watch: one notice per copy that landed" [ "$(wc -l < "$NOTES")" -eq 3 ]
check "watch: the notice gives counts only"  grep -qx -- "-a devclip -u low -t 4000 -e Clipboard replaced from dev 6 lines, $(wc -m < "$BUFS/b1" | tr -d ' ') characters" "$NOTES"
check "watch: notices never hold the text"   sh -c '! grep -q -e "line one" -e "pwned" -e "connection" "$1"' _ "$NOTES"
check "watch: own master, keep-alives"       grep -q "ControlMaster=yes -o ControlPath=$T/run/.*/cm .*ServerAliveInterval=10" "$ARGS"
check "watch: fetches through that master only" sh -c '! grep -v "ControlMaster=no -o ControlPath=$1/.*/cm" "$2"' _ "$T/run" "$ARGS.fetch"
check "watch: fetches never read its input"  grep -q -- '^-n ' "$ARGS.fetch"
check "watch: read-only client that ignores size" grep -q 'no-output,ignore-size,read-only' "$ARGS"
check "watch: leaves nothing in the runtime dir" [ -z "$(ls -A "$T/run")" ]
# A stop signal ends the watcher's own children: the connection while it is
# up, the pause while it waits to reconnect. Nothing may outlive it.
children() { ps -o pid= --ppid "$1" | tr -d ' '; }
gone() { for p in $1; do ! kill -0 "$p" 2> /dev/null || return 1; done; }
rm -rf "$CONNS"; mkdir -p "$CONNS"; echo hold > "$CONNS/1"
PATH="$T/bin:$PATH" bash "$SCRIPT" watch 2> /dev/null &
watcher=$!
for _ in $(seq 50); do [ -s "$CONNS/held" ] && break; sleep 0.1; done
kids=$(children "$watcher")
kill "$watcher"; sleep 0.5
check "stop while connected: the connection is ended" gone "$(cat "$CONNS/held")"
check "stop while connected: no child outlives it" gone "$kids"
check "stop while connected: the watcher exits" gone "$watcher"
rm -rf "$CONNS"; mkdir -p "$CONNS"
PATH="$T/bin:$PATH" bash "$SCRIPT" watch 2> /dev/null &
watcher=$!
for _ in $(seq 50); do [ -s "$CONNS/count" ] && break; sleep 0.1; done
sleep 0.3
kids=$(children "$watcher")
kill "$watcher"; sleep 0.5
check "stop while pausing: the pause is ended" [ -n "$kids" ]
check "stop while pausing: no child outlives it" gone "$kids"
run 'x' 0 watch extra
check "watch with an argument: usage, exit 2" rc_is 2

# No xclip anywhere: a PATH holding only the tools devclip needs, minus xclip.
mkdir -p "$T/noclip"
for tool in bash sh cat sed wc tr mktemp rm printf awk; do
    p=$(command -v "$tool") && ln -s "$p" "$T/noclip/$tool"
done
ln -s "$T/bin/ssh" "$T/noclip/ssh"
printf 'x' > "$REPLY_FILE"; echo 0 > "$REPLY_STATUS"; rm -f "$CALLS" "$CLIP"
PATH="$T/noclip" bash "$SCRIPT" > "$T/out" 2> "$T/err"; echo $? > "$T/rc"
check "no xclip: exits 1"                   rc_is 1
check "no xclip: names the install"         grep -q 'sudo apt install xclip' "$T/err"
check "no xclip: host never asked"          no_call

exit "$fails"
