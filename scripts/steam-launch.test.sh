#!/usr/bin/env bash
# steam-launch.sh returns early when sourced; shellcheck reads that top-level
# return as making the rest unreachable (SC2317). It isn't: the tests run.
# shellcheck disable=SC2317
# The stand-in steam_running() definitions reach the launch through
# declare -f, which shellcheck can't follow (SC2329).
# shellcheck disable=SC2329
# Tests for steam-launch: the log parsing (fed real updater log sequences),
# the label clean-up, and whole launches against a stub Steam that writes the
# updater log and a stub zenity that records what the bar was told.
#   bash scripts/steam-launch.test.sh
set -uo pipefail

# shellcheck source=scripts/steam-launch.sh
. "$(dirname "$0")/steam-launch.sh"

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

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- label
check "Downloading update: 150 of 468 MB" "$(label 'Downloading update (153592 of 479350 KB)...')" \
    "download progress is given in MB"
check "Installing update..." "$(label 'Installing update...')" "other messages pass through"
check "&lt;b&gt;x&lt;/b&gt; &amp; y" "$(label '<b>x</b> & y')" "markup characters are escaped, not rendered"
check "a[31mb" "$(label $'a\e[31mb')" "control characters are dropped; the printable rest stays as plain text"
check "Downloading update (1 of x KB)..." "$(label 'Downloading update (1 of x KB)...')" \
    "a malformed size is left as it is, not guessed"

# --- feed, on updater sessions as the real log records them
update_session='[2026-07-02 19:28:08] Using update UI: console
[2026-07-02 19:28:08] Create window
[2026-07-02 19:28:08] Set status message: Checking for available updates...
[2026-07-02 19:28:10] Show window
[2026-07-02 19:28:11] Set status message: Downloading update (15127 of 437129 KB)...
[2026-07-02 19:28:11] Set percent complete: 3
[2026-07-02 19:29:24] Set status message: Download complete.
[2026-07-02 19:29:24] Set status message: Installing update...
[2026-07-02 19:30:19] Set status message: Update complete, launching Steam...
[2026-07-02 19:30:19] ProcessNextMessage: socket disconnected
[2026-07-02 19:30:19] No more messages are expected - exiting
[2026-07-02 19:30:28] Set status message: Verifying installation...'
check "msg Checking for available updates...|show|msg Downloading update: 15 of 427 MB|pct 3|msg Download complete.|msg Installing update...|msg Update complete, launching Steam...|end" \
    "$(feed <<< "$update_session" | paste -sd'|')" \
    "an update session: shown, followed, and ended at its last message, not past it"
verify_session='[2026-07-02 19:30:28] Using update UI: console
[2026-07-02 19:30:28] Create window
[2026-07-02 19:30:28] Set status message: Verifying installation...
[2026-07-02 19:30:28] Destroy window'
check "msg Verifying installation...|end" "$(feed <<< "$verify_session" | paste -sd'|')" \
    "nothing to update: never shown, and over at Destroy window"
check "show|pct 100|end" \
    "$(printf '%s\n' '[t] Show window' '[t] Set percent complete: 101' '[t] Set percent complete: -1' \
        '[t] Set percent complete: 5x' '[t] Set percent complete: 100' '[t] Destroy window' | feed | paste -sd'|')" \
    "percentages outside 0-100 or not numbers are dropped"
check "" "$(feed < /dev/null)" "no input: no events, no end"

# --- whole launches. Stub Steam: writes $STUB_LOG_LINES (one per line, a
# short pause apart) to the updater log, then stays up $STUB_STAY seconds.
# Stub zenity: records its arguments and everything it reads.
mkdir -p "$tmp/bin" "$tmp/root/logs"
cat > "$tmp/bin/steam" << 'EOF'
#!/usr/bin/env bash
# Like a real Steam started from the menu, keep nothing of the caller's open:
# an inherited stdout would hold the test's command substitution for as long
# as this stub stays up.
exec > /dev/null 2>&1
printf '%s|' "$@" > "$STUB_DIR/steam-args"
log="$STUB_ROOT/logs/updateui_child.txt"
while IFS= read -r l; do
    [ -n "$l" ] || continue
    # No pause before the first line: written the moment Steam starts, as
    # fast as a real one can, which is what the launcher must not miss.
    [ -z "${first_done:-}" ] || sleep 0.1
    first_done=1
    printf '[2026-11-07 15:30:41] %s\n' "$l" >> "$log"
done <<< "$STUB_LOG_LINES"
sleep "${STUB_STAY:-0}"
EOF
cat > "$tmp/bin/zenity" << 'EOF'
#!/usr/bin/env bash
printf '%s|' "$@" > "$STUB_DIR/zenity-args"
# A user closing the bar: stop reading after the first line.
if [ -n "${STUB_ZENITY_QUIT:-}" ]; then
    IFS= read -r l && printf '%s\n' "$l" >> "$STUB_DIR/zenity-in"
    exit 0
fi
cat >> "$STUB_DIR/zenity-in"
EOF
# A tail that is slow to start, as a loaded machine's can be: Steam's first
# lines land before it opens the log, which the launcher must still see.
real_tail=$(command -v tail)
cat > "$tmp/bin/tail" << EOF
#!/usr/bin/env bash
sleep 0.5
exec "$real_tail" "\$@"
EOF
chmod +x "$tmp/bin/steam" "$tmp/bin/zenity" "$tmp/bin/tail"

# An earlier launch's lines are already in the log: they must not count.
# launch LINES [STAY]: runs a launch to its end (bounded by timeout) and
# prints "rc=N secs=S"; the bar's input is left in $tmp/zenity-in.
launch() {
    rm -f "$tmp/zenity-in" "$tmp/zenity-args" "$tmp/steam-args"
    printf '%s\n' '[2026-07-02 19:28:10] Show window' '[2026-07-02 19:28:11] Set percent complete: 99' \
        > "$tmp/root/logs/updateui_child.txt"
    local start=$SECONDS rc
    (
        steam_running() { return 1; }
        export PATH="$tmp/bin:$PATH" STUB_DIR="$tmp" STUB_ROOT="$tmp/root" \
            STUB_LOG_LINES="$1" STUB_STAY="${2:-0}"
        STEAM_BIN="$tmp/bin/steam" STEAM_ROOT="$tmp/root"
        timeout 20 bash -c "$(declare -f steam_running label feed bar main); STEAM_BIN='$STEAM_BIN' STEAM_ROOT='$STEAM_ROOT' main steam://open/games"
    )
    rc=$?
    echo "rc=$rc secs=$((SECONDS - start))"
}

out=$(launch 'Using update UI: console
Create window
Set status message: Checking for available updates...
Show window
Set status message: Downloading update (1024 of 2048 KB)...
Set percent complete: 50
Set status message: <b>Installing</b> update...
No more messages are expected - exiting' 6)
check "rc=0" "${out%% *}" "an update: the launcher finishes"
secs=${out##*secs=}
check "yes" "$( ((secs < 5)) && echo yes || echo no)" "and exits at the update's end, not when Steam exits (took ${secs}s)"
check "steam://open/games|" "$(cat "$tmp/steam-args" 2> /dev/null)" "Steam gets the launcher's arguments (a steam:// link)"
check "--progress|--title=Steam|--width=420|--no-cancel|--percentage=0|--text=Steam is updating itself|" \
    "$(cat "$tmp/zenity-args" 2> /dev/null)" "the bar is a zenity progress dialog with no Cancel"
check "# Checking for available updates...|# Downloading update: 1 of 2 MB|50|# &lt;b&gt;Installing&lt;/b&gt; update..." \
    "$(paste -sd'|' "$tmp/zenity-in" 2> /dev/null)" "the bar shows each status and percentage, escaped"

out=$(launch 'Using update UI: console
Create window
Set status message: Verifying installation...
Destroy window' 6)
check "rc=0" "${out%% *}" "nothing to update: the launcher finishes"
check "no bar" "$([ -e "$tmp/zenity-args" ] && echo bar || echo 'no bar')" "and never shows a bar"

out=$(launch 'Create window
Show window
Set percent complete: 10' 0)
check "rc=0" "${out%% *}" "Steam exits mid-update: the launcher still finishes"
secs=${out##*secs=}
check "yes" "$( ((secs < 5)) && echo yes || echo no)" "promptly, not waiting for lines that never come (took ${secs}s)"

out=$(STUB_ZENITY_QUIT=1 launch 'Create window
Show window
Set percent complete: 10
Set percent complete: 20
Set percent complete: 30
No more messages are expected - exiting' 6)
check "rc=0" "${out%% *}" "the bar closed by hand mid-update: the launcher carries on and finishes"

# Steam already running: straight to the Steam launcher, which forwards it.
check "steam://run/1|" "$(
    steam_running() { return 0; }
    STEAM_BIN="$tmp/bin/steam" STUB_DIR="$tmp" STUB_ROOT="$tmp/root" STUB_LOG_LINES='' \
        bash -c "$(declare -f steam_running main); STEAM_BIN='$tmp/bin/steam' main steam://run/1" 2> /dev/null
    cat "$tmp/steam-args"
)" "Steam already running: the request goes straight to Steam"

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all passed"
