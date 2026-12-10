#!/usr/bin/env bash
# dev.sh returns early when sourced; shellcheck reads that top-level return
# as making the rest unreachable (SC2317). It isn't: the tests run.
# shellcheck disable=SC2317
# The hostile names below are single-quoted on purpose: they must stay
# literal (SC2016).
# shellcheck disable=SC2016
# Tests for dev: repo resolution, session naming, and the exact command line
# shipped to dev -- run here through a real bash with a stub tmux that
# records its arguments, so quoting is checked end to end.
#   bash scripts/dev.test.sh
set -uo pipefail

# shellcheck source=scripts/dev.sh
. "$(dirname "$0")/dev.sh"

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
root="$tmp/home/repos"
mkdir -p "$root"/{billing-portal,debian-server-baselines,debian-intel-macbook-guide,thesis,thesis-old,my.site,'with space'}
: > "$root/notes-file"

# --- resolve_repo
r() { resolve_repo "$root" "$1" 2> /dev/null; echo "rc=$?"; }
check $'thesis\nrc=0'                   "$(r thesis)"     "exact name wins over a longer prefix match"
check $'billing-portal\nrc=0'       "$(r bil)"        "unique prefix resolves"
check $'debian-server-baselines\nrc=0'  "$(r debian-s)"   "prefix unique once long enough"
check 'rc=2'                            "$(r debian)"     "ambiguous prefix is refused, not guessed"
check 'rc=2'                            "$(r thes)"       "ambiguous between thesis and thesis-old"
check 'rc=2'                            "$(r nope)"       "unknown name is refused"
check 'rc=2'                            "$(r notes)"      "a plain file is not a repo"
check 'rc=2'                            "$(r '')"         "empty name is refused"
check 'rc=2'                            "$(r ..)"         "parent directory is refused"
check 'rc=2'                            "$(r ../home)"    "path traversal is refused"
check $'with space\nrc=0'               "$(r with)"       "names with spaces survive the glob"
check "dev: 'debian' matches several repos: debian-intel-macbook-guide debian-server-baselines" \
    "$(resolve_repo "$root" debian 2>&1 > /dev/null)" "ambiguity lists the candidates"

# --- session_name
check my_site      "$(session_name my.site)"    "dots become underscores"
check a_b          "$(session_name a:b)"        "colons become underscores"
check thesis-2     "$(session_name thesis-2)"   "plain names untouched"

# --- remote_command, executed for real: ssh hands the string to the login
# shell, so run it with bash -c under a fake HOME and a recording tmux.
mkdir -p "$tmp/bin"
# Stub tmux: sessions and their panes come from $STUB_PANES ("name<TAB>path"
# per line); has-session answers from it, list-panes prints it, and anything
# else (attach, new-session) is recorded as the action taken.
cat > "$tmp/bin/tmux" << 'EOF'
#!/usr/bin/env bash
case $1 in
    has-session)
        [ -s "$STUB_PANES" ] || exit 1
        [ "${2:-}" = -t ] || exit 0
        # Like real tmux: "=name" matches exactly, a bare name by prefix.
        case $3 in
            =*) cut -f1 "$STUB_PANES" | grep -qxF -- "${3#=}" ;;
            *) cut -f1 "$STUB_PANES" | awk -v p="$3" 'index($0, p) == 1 { f = 1 } END { exit !f }' ;;
        esac
        exit $?
        ;;
    list-panes) cat "$STUB_PANES"; exit 0 ;;
esac
printf '%s|' "$@" > "$STUB_LOG"
EOF
# Stub login shell: records where the plain-shell case landed.
cat > "$tmp/bin/login-shell" << 'EOF'
#!/usr/bin/env bash
printf 'shell|%s|%s|' "$PWD" "$*" > "$STUB_LOG"
EOF
chmod +x "$tmp/bin/tmux" "$tmp/bin/login-shell"
panes() {
    : > "$tmp/panes"
    [ $# -eq 0 ] || printf '%s\n' "$@" > "$tmp/panes"
}
# run_remote ARGS...: the action taken; stdin is $STDIN (for the picker).
run_remote() {
    : > "$tmp/log"
    printf '%b' "${STDIN:-}" | HOME="$tmp/home" PATH="$tmp/bin:$PATH" SHELL="$tmp/bin/login-shell" \
        STUB_LOG="$tmp/log" STUB_PANES="$tmp/panes" \
        bash -c "$(remote_command "$@")" 2> "$tmp/err"
    echo "rc=$? $(cat "$tmp/log")"
}
tab=$'\t'

# No sessions at all: the menu offers a new session or a plain shell
panes
check "rc=0 shell|$root/billing-portal|-l|" "$(STDIN='\n' run_remote bil)" \
    "no session: Enter takes the plain shell, nothing created"
check "yes" "$(grep -q '<- Enter' "$tmp/err" && grep -q 's) just a shell' "$tmp/err" && echo yes)" \
    "and the menu marks the shell as the Enter choice"
check "rc=0 new-session|-s|billing-portal|-c|$root/billing-portal|" "$(STDIN='n\n' run_remote bil)" \
    "no session: n creates one named after the repo"
check "rc=1 " "$(STDIN='q\n' run_remote bil)" "q cancels: nothing attached, nothing created"
check "rc=1 " "$(STDIN='' run_remote bil | tail -n 1)" "Ctrl-D cancels too"
check "rc=0 new-session|-s|thesis-2|-c|$root/thesis|" "$(STDIN='n\n' run_remote thesis 2)" \
    "no session REPO-N: n creates exactly REPO-N"
check "rc=0 new-session|-s|main|-c|$root|" "$(run_remote)" \
    "no name and no sessions: a fresh session in ~/repos (unchanged)"

# Sessions named by hand, in various repos
panes "billing-1${tab}$root/billing-portal" \
    "billing-1${tab}$root/billing-portal/src" \
    "billing-2${tab}$root/billing-portal" \
    "trad-1${tab}$root/thesis-old" \
    "css171${tab}$root/thesis/sub" \
    "thesis-old${tab}$tmp/elsewhere" \
    "notes${tab}$tmp/elsewhere"
check "rc=0 attach|-t|=trad-1|" "$(run_remote trad-1)" "a session name attaches directly, no menu"
check "rc=0 attach|-t|=notes|" "$(run_remote notes)" "even when it is in no repo"
check "rc=0 attach|-t|=thesis-old|" "$(run_remote thesis-old)" \
    "an exact session name wins over a repo of the same name"
check "rc=0 attach|-t|=trad-1|" "$(STDIN='\n' run_remote thesis-ol)" \
    "one session in the repo (by its folder, whatever its name): Enter attaches it"
check "1) trad-1   <- Enter" "$(grep -E '^  1\)' "$tmp/err" | sed 's/^  //')" "and the menu marks it as the Enter choice"
check "rc=0 new-session|-s|thesis-old-2|-c|$root/thesis-old|" "$(STDIN='n\n' run_remote thesis-ol)" \
    "one session: n creates one, skipping the name already taken"
check "rc=0 shell|$root/thesis-old|-l|" "$(STDIN='s\n' run_remote thesis-ol)" "one session: s still gives a plain shell"
check "rc=0 attach|-t|=billing-2|" "$(STDIN='2\n' run_remote bil)" "several sessions: pick by number"
check "  1) billing-1|  2) billing-2" "$(grep -E '^  [0-9]\)' "$tmp/err" | paste -sd'|')" \
    "the menu lists exactly the repo's sessions, once each, with no Enter default"
check "rc=0 attach|-t|=billing-1|" "$(STDIN='\nx\n0\n3\n1\n' run_remote bil)" \
    "several: Enter, junk, 0 and out-of-range ask again rather than guess"
check "rc=0 new-session|-s|billing-portal|-c|$root/billing-portal|" "$(STDIN='n\n' run_remote bil)" \
    "several: n creates the next free name"
check "rc=0 attach|-t|=billing-2|" "$(STDIN='2' run_remote bil)" "a single key acts at once, no Enter needed"
check "Choice: 2" "$(tail -n 1 "$tmp/err")" "and the chosen key is shown"
check "rc=0 attach|-t|=billing-1|" "$(STDIN='\e[A\e[B\eOA\e[1;5C1' run_remote bil)" \
    "arrow keys (plain, application mode, with Ctrl) are swallowed whole, not read as keys"
check "Choice: 1" "$(tail -n 1 "$tmp/err")" "and leave nothing on the Choice line"
check "rc=0 attach|-t|=billing-1|" "$(STDIN='\t\x01\x7f1' run_remote bil)" "control keys are dropped"
check "0" "$(grep -c '^Pick' "$tmp/err")" "quietly, with no hint"
check "rc=0 attach|-t|=billing-1|" "$(STDIN='x 1' run_remote bil)" "a printable key that is no choice"
check "2" "$(grep -c '^Pick 1-2, n, s or q\.$' "$tmp/err")" "gets the hint, once per key"
check "rc=1 " "$(STDIN='\x04' run_remote bil)" "Ctrl-D cancels"
check "rc=1 " "$(STDIN='q' run_remote bil)" "q cancels"
check "rc=1 " "$(STDIN='' run_remote bil)" "end of input cancels"
check "rc=1 " "$(STDIN='\e' run_remote thesis-ol)" \
    "a lone Esc is swallowed, not taken as Enter's default"
check "rc=0 attach|-t|=css171|" "$(STDIN='\n' run_remote thesis)" \
    "a session in a subfolder of the repo counts; one in a look-alike repo does not"
check "rc=0 attach|;|choose-tree|-s|" "$(run_remote)" "no name with sessions: the picker"

# Ten sessions need two-digit numbers, so the menu reads a line instead.
saved_panes=$(cat "$tmp/panes")
ten=()
for i in $(seq 1 10); do ten+=("m-$i${tab}$root/debian-server-baselines"); done
panes "${ten[@]}"
check "rc=0 attach|-t|=m-10|" "$(STDIN='10\n' run_remote debian-s)" "ten sessions: a two-digit pick by line"
check "rc=0 attach|-t|=m-1|" "$(STDIN='11\n1\n' run_remote debian-s)" "ten sessions: out of range asks again"
printf '%s\n' "$saved_panes" > "$tmp/panes"

# -n creates without asking, and never takes a name that is in use
check "rc=0 new-session|-s|billing-portal|-c|$root/billing-portal|" \
    "$(run_remote -n bil)" "-n creates the repo's session"
check "rc=0 new-session|-s|thesis-old-2|-c|$root/thesis-old|" "$(run_remote -n thesis-ol)" \
    "-n picks the next free name when the repo's name is taken"
check "rc=0 new-session|-A|-s|thesis-5|-c|$root/thesis|" "$(run_remote -n thesis 5)" "-n with a number"
check "rc=0 new-session|-A|-s|billing-portal-1|-c|$root/billing-portal|" "$(run_remote -n bil 1)" \
    "-n with a number names REPO-N, never a hand-named session"
check "rc=0 new-session|-s|my_site|-c|$root/my.site|" "$(run_remote -n my)" \
    "dotted repo gets a tmux-safe session name"
check "rc=0 new-session|-s|with space|-c|$root/with space|" "$(run_remote -n 'with space')" \
    "spaces reach dev as one argument"
check "rc=2 " "$(run_remote -n trad-1)" "-n takes a repo, not a session name"
check "rc=2 " "$(run_remote debian)" "ambiguous name exits 2 (not 255) so dev stops"
check "rc=2 " "$(run_remote nope)" "unknown name (no session, no repo) exits 2"

# Hostile names must arrive as data, never run.
for evil in '$(touch PWNED)' '`touch PWNED`' 'x; touch PWNED' "x' ; touch PWNED; '" 'x" ; touch PWNED; "'; do
    (cd "$tmp" && run_remote "$evil" > /dev/null)
    check absent "$([ -e "$tmp/PWNED" ] && echo present || echo absent)" "no injection via: $evil"
    rm -f "$tmp/PWNED"
done

# --- argument checks (main returns before any ssh)
main a b c 2> /dev/null; check 2 "$?" "three arguments refused"
main thesis 'x y' 2> /dev/null; check 2 "$?" "suffix with a space refused"
main thesis '$(id)' 2> /dev/null; check 2 "$?" "suffix with shell syntax refused"
main -n 2> /dev/null; check 2 "$?" "-n without a repo refused"
main -n a b c 2> /dev/null; check 2 "$?" "-n with three arguments refused"

# --- the reconnect loop, with a stub ssh that plays back exit codes and a
# stub sleep that records the waits instead of taking them.
cat > "$tmp/bin/ssh" << 'EOF2'
#!/usr/bin/env bash
n=$(($(cat "$STUB_COUNT" 2> /dev/null || echo 0) + 1))
echo "$n" > "$STUB_COUNT"
read -ra codes <<< "$STUB_CODES"
exit "${codes[n - 1]:-0}"
EOF2
chmod +x "$tmp/bin/ssh"
loop() {
    rm -f "$tmp/count" "$tmp/sleeps"
    (
        # The subshell is the point: the stubs stay inside it.
        # shellcheck disable=SC2030
        PATH="$tmp/bin:$PATH" STUB_COUNT="$tmp/count" STUB_CODES="$1"
        export STUB_COUNT STUB_CODES
        sleep() { echo "$1" >> "$tmp/sleeps"; }
        main thesis > /dev/null 2>&1
        echo "rc=$? calls=$(cat "$tmp/count") waits=$(paste -sd, "$tmp/sleeps" 2> /dev/null)"
    )
}
check "rc=0 calls=1 waits="              "$(loop '0')"                "detach on the first try: no retry"
check "rc=0 calls=3 waits=2,4"           "$(loop '255 255 0')"        "dropped twice, then reattached"
check "rc=2 calls=2 waits=2"             "$(loop '255 2')"            "a refusal from dev stops the loop"
check "rc=1 calls=1 waits="              "$(loop '1')"                "a remote error is not retried"
check "rc=0 calls=7 waits=2,4,8,16,30,30" "$(loop '255 255 255 255 255 255 0')" "backoff doubles and caps at 30s"

# Ctrl-Z sends SIGTSTP to the terminal's whole foreground process group. Run
# dev as a job of its own (set -m gives it a process group), with an ssh that
# takes a moment, send that group a real SIGTSTP while ssh runs, and see that
# nothing stopped: dev finishes. Not setsid: a new session's group is
# orphaned, and the kernel drops stop signals sent to an orphaned group, so
# the check would pass with or without the fix.
mkdir -p "$tmp/tstp"
cat > "$tmp/tstp/ssh" << 'EOF4'
#!/usr/bin/env bash
sleep 0.6
EOF4
chmod +x "$tmp/tstp/ssh"
tstp() {
    (
        set -m
        # This shell's PATH, not the one the reconnect tests set in a subshell.
        # shellcheck disable=SC2031
        PATH="$tmp/tstp:$PATH" bash "$1" thesis > /dev/null 2>&1 &
        local pid=$! state rc
        command sleep 0.3
        kill -TSTP -- "-$pid" 2> /dev/null
        command sleep 1
        state=$(ps -o stat= -p "$pid" 2> /dev/null | cut -c1)
        if [ -n "$state" ]; then
            kill -CONT -- "-$pid" 2> /dev/null
            kill -- "-$pid" 2> /dev/null
        fi
        wait "$pid" 2> /dev/null
        rc=$?
        echo "${state:-gone} rc=$rc"
        # Job control prints a "Done" line for the job; it is not a result.
    ) 2> /dev/null
}
check "gone rc=0" "$(tstp "$(dirname "$0")/dev.sh")" "Ctrl-Z while connecting pauses neither dev nor ssh"
# The check itself must catch a stop: the same run without the ignore stops.
sed "s/^    trap '' TSTP\$/    :/" "$(dirname "$0")/dev.sh" > "$tmp/dev-no-ignore.sh"
check "T" "$(tstp "$tmp/dev-no-ignore.sh" | cut -c1)" "and without the ignore, the same Ctrl-Z stops it"

# --- after a drop: the terminal goes back to normal, and keys pressed while
# disconnected never reach dev. These run in a real pseudo-terminal, since
# typeahead only exists on one. pty_run waits for each WAIT text in the
# output, then types its SEND bytes (Python escapes), and prints the output.
cat > "$tmp/pty_run.py" << 'EOF5'
import codecs, os, select, subprocess, sys, time
sep = sys.argv.index("--")
steps, cmd = sys.argv[1:sep], sys.argv[sep + 1:]
master, slave = os.openpty()
proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
os.close(slave)
out = b""
def pump(until, limit):
    global out
    end = time.time() + limit
    while time.time() < end and (until is None or until not in out):
        if select.select([master], [], [], 0.05)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                return
            if not chunk:
                return
            out += chunk
        elif until is None and proc.poll() is not None:
            return
for wait, send in zip(steps[::2], steps[1::2]):
    pump(wait.encode(), 5)
    os.write(master, codecs.decode(send, "unicode_escape").encode("latin-1"))
pump(None, 10)
proc.wait(5)
sys.stdout.write(out.decode("utf-8", "replace"))
EOF5
dev_sh="$(cd "$(dirname "$0")" && pwd)/dev.sh"
check "1" "$(terminal_restore | grep -c $'\033\\[?1049l.*\033\\[?1l')" "restore leaves tmux's full screen and arrow-key mode"
check "1" "$(terminal_restore | grep -c $'\033\\[?1006l')" "restore turns mouse reporting off"

got=$(python3 "$tmp/pty_run.py" ready '\x1bOA\x1bOAls' asked 'keep\n' -- bash -c "
    . '$dev_sh'; echo ready; command sleep 0.3; discard_typeahead; echo asked
    IFS= read -r -t 2 line; echo \"got=[\$line]\"" | grep -a '^got=' | tr -d '\r')
check "got=[keep]" "$got" "typeahead (arrows, a half-typed word) is dropped; later input is kept"
check "x" "$(echo x | discard_typeahead; echo x | { discard_typeahead; cat; })" "not a terminal: nothing is read"

# The loop end to end: ssh drops, keys arrive during the wait (arrows, a
# command and Enter), and the reconnected ssh records what it was sent.
mkdir -p "$tmp/pty"
cat > "$tmp/pty/ssh" << 'EOF6'
#!/usr/bin/env bash
n=$(($(cat "$STUB_COUNT" 2> /dev/null || echo 0) + 1))
echo "$n" > "$STUB_COUNT"
[ "$n" -gt 1 ] || exit 255
IFS= read -r -t 1 line
printf '[%s]' "$line" > "$STUB_GOT"
EOF6
printf '#!/bin/sh\nexec %s 0.5\n' "$(command -v sleep)" > "$tmp/pty/sleep"
chmod +x "$tmp/pty/ssh" "$tmp/pty/sleep"
reconnect_sends() {
    rm -f "$tmp/count" "$tmp/got"
    # shellcheck disable=SC2031
    PATH="$tmp/pty:$PATH" STUB_COUNT="$tmp/count" STUB_GOT="$tmp/got" \
        python3 "$tmp/pty_run.py" reconnecting '\x1bOA\x1bOAecho hi\r' -- bash "$1" thesis > /dev/null
    cat "$tmp/got" 2> /dev/null
}
check "[]" "$(reconnect_sends "$dev_sh")" "keys pressed while reconnecting never reach dev"
sed '/^        discard_typeahead$/d' "$dev_sh" > "$tmp/dev-no-discard.sh"
check "[echo hi]" "$(reconnect_sends "$tmp/dev-no-discard.sh" | tr -d $'\033' | sed 's/OA//g')" \
    "and without the discard, the same keys run on dev"

# --- Tab completion (bash/exports.sh), against a stub ssh that plays dev's
# listing back: repos and sessions, a name that is both, and one with a space.
eval "$(sed -n '/^_dotfiles_dev_complete() {$/,/^}$/p' "$(dirname "$0")/../bash/exports.sh")"
cat > "$tmp/bin/ssh" << 'EOF3'
#!/usr/bin/env bash
[ -e "$STUB_SSH_DOWN" ] && exit 255
printf 'repo\t%s\n' tradeboard css171 'with space' thesis
printf 'session\t%s\n' trad-1 css171 thesis-1
EOF3
chmod +x "$tmp/bin/ssh"
comp() {
    local COMPREPLY=() COMP_WORDS=("$@") COMP_CWORD=$(($# - 1))
    # Reads this shell's PATH, not the one the reconnect tests set in a subshell.
    # shellcheck disable=SC2031
    local -x PATH="$tmp/bin:$PATH" XDG_CACHE_HOME="$tmp/cache" STUB_SSH_DOWN="$tmp/down"
    _dotfiles_dev_complete
    [ ${#COMPREPLY[@]} -eq 0 ] || printf '%s|' "${COMPREPLY[@]}"
}
rm -rf "$tmp/cache" "$tmp/down"
check "tradeboard|trad-1|" "$(comp dev tr)" "dev <Tab>: repos and sessions"
check "css171|" "$(comp dev css)" "a name that is both a repo and a session is offered once"
check "with space|" "$(comp dev wit)" "a repo name with a space stays one completion"
check "tradeboard|" "$(comp dev -n tr)" "dev -n <Tab>: repos only, no sessions"
check "" "$(comp dev thesis '')" "nothing completes a session number"
: > "$tmp/down"
check "thesis|thesis-1|" "$(comp dev th)" "dev unreachable: the cached list still completes"
rm -rf "$tmp/cache"
check "" "$(comp dev th)" "dev unreachable and no cache: no completions, no error"
rm -f "$tmp/down"

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all passed"
