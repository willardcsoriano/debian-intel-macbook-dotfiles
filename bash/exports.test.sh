#!/usr/bin/env bash
# The ssh-agent part of exports.sh, in fresh shells: each case sources the
# real file in a clean environment and checks which agent the shell ends up
# with. Agents this test starts are stopped by their own PIDs at the end.
#   bash bash/exports.test.sh
# cleanup runs from the EXIT trap (SC2317); the shell() body is single-quoted
# on purpose, it expands in the child shell (SC2016).
# shellcheck disable=SC2317,SC2016
set -uo pipefail

EXPORTS="$(cd "$(dirname "$0")" && pwd)/exports.sh"
T=$(mktemp -d)
RUN="$T/run"
mkdir -m 700 "$RUN"
PIDS=()
cleanup() {
    for pid in "${PIDS[@]}"; do kill "$pid" 2> /dev/null; done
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

# A fresh login shell's view after sourcing exports.sh, as "SOCK PID REACH",
# where REACH is ssh-add -l's exit code (2 = no agent reachable).
shell() {
    env -i HOME="$T" PATH="$PATH" XDG_RUNTIME_DIR="$RUN" "$@" bash --norc --noprofile -c '
        . "$0"
        ssh-add -l > /dev/null 2>&1; reach=$?
        printf "%s %s %s\n" "${SSH_AUTH_SOCK:-none}" "${SSH_AGENT_PID:-none}" "$reach"
    ' "$EXPORTS"
}
started() { [ "$2" != none ] && PIDS+=("$2"); }

SHARED="$RUN/ssh-agent.socket"

# No agent reachable: one is started on the shared socket.
read -r sock pid reach <<< "$(shell)"
started "$sock" "$pid"
check "$SHARED" "$sock" "no agent: uses the shared socket"
check 1 "$reach" "no agent: the new agent is reachable (no keys yet)"
check yes "$([ "$pid" != none ] && echo yes)" "no agent: one was started"

# The next shell finds that agent instead of starting another.
read -r sock pid reach <<< "$(shell)"
started "$sock" "$pid"
check "$SHARED" "$sock" "second shell: same socket"
check none "$pid" "second shell: no new agent"
check 1 "$reach" "second shell: reachable"

# A working agent passed down by the desktop session is left alone.
eval "$(ssh-agent -s -a "$T/desktop.sock")" > /dev/null
PIDS+=("$SSH_AGENT_PID")
read -r sock pid reach <<< "$(shell SSH_AUTH_SOCK="$T/desktop.sock")"
check "$T/desktop.sock" "$sock" "desktop agent: kept"
check none "$pid" "desktop agent: nothing started"

# SSH_AUTH_SOCK pointing at nothing falls back to the shared agent.
read -r sock pid reach <<< "$(shell SSH_AUTH_SOCK="$T/gone.sock")"
started "$sock" "$pid"
check "$SHARED" "$sock" "dead SSH_AUTH_SOCK: falls back to the shared socket"
check none "$pid" "dead SSH_AUTH_SOCK: reuses the running shared agent"

# A socket file left by an agent that has exited is replaced.
for p in "${PIDS[@]}"; do kill "$p" 2> /dev/null; done
PIDS=()
for _ in 1 2 3 4 5 6 7 8 9 10; do
    SSH_AUTH_SOCK="$SHARED" ssh-add -l > /dev/null 2>&1; [ $? -eq 2 ] && break
    sleep 0.1
done
touch "$SHARED"
read -r sock pid reach <<< "$(shell)"
started "$sock" "$pid"
check "$SHARED" "$sock" "stale socket: shared path reused"
check 1 "$reach" "stale socket: a fresh agent answers there"

# Mouse reporting off at every prompt: an interactive shell sources the file
# (twice, as a nested shell or a re-sourced .bashrc would) with PROMPT_COMMAND
# preset by the given declaration, and prints what PROMPT_COMMAND ends up as.
prompt_cmd() {
    env -i HOME="$T" PATH="$PATH" XDG_RUNTIME_DIR="$RUN" SSH_AUTH_SOCK="$T/desktop.sock" \
        bash --norc --noprofile -i -c "$1"'
        . "$0"; . "$0"
        declare -p PROMPT_COMMAND | sed "s/^declare -[a-z-]* //"
    ' "$EXPORTS" 2> /dev/null
}
check 'PROMPT_COMMAND="_dotfiles_mouse_off"' "$(prompt_cmd '')" "unset: the hook alone, added once"
check 'PROMPT_COMMAND="_dotfiles_mouse_off;__vte_prompt_command"' \
    "$(prompt_cmd 'PROMPT_COMMAND=__vte_prompt_command;')" "string: kept, hook added once"
check 'PROMPT_COMMAND=([0]="__vte_precmd" [1]="__vte_osc7" [2]="_dotfiles_mouse_off")' \
    "$(prompt_cmd 'PROMPT_COMMAND=(__vte_precmd __vte_osc7);')" "array: kept, hook appended once"
check 'PROMPT_COMMAND="__vte_prompt_command"' \
    "$(env -i HOME="$T" PATH="$PATH" XDG_RUNTIME_DIR="$RUN" SSH_AUTH_SOCK="$T/desktop.sock" \
        bash --norc --noprofile -c '
        PROMPT_COMMAND=__vte_prompt_command; . "$0"; declare -p PROMPT_COMMAND | sed "s/^declare -[a-z-]* //"
    ' "$EXPORTS")" "non-interactive shell: untouched"
# What the hook writes: each mouse-reporting mode switched off, nothing else.
check "$(printf '\033[?1000l\033[?1002l\033[?1003l\033[?1005l\033[?1006l\033[?1015l' | od -An -c | tr -s ' ')" \
    "$(env -i HOME="$T" PATH="$PATH" XDG_RUNTIME_DIR="$RUN" SSH_AUTH_SOCK="$T/desktop.sock" \
        bash --norc --noprofile -i -c '. "$0"; _dotfiles_mouse_off' "$EXPORTS" 2> /dev/null | od -An -c | tr -s ' ')" \
    "the hook writes only the mouse-off sequences"

exit "$fails"
