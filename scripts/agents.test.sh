#!/usr/bin/env bash
# Tests for agents: which folders become tabs, what each tab runs, and that a
# folder with a Claude Code process already working in it is left alone.
#   bash scripts/agents.test.sh
# The terminal is a stub that records its arguments. The running agent is a
# real process named claude (a copy of sleep) working in a project folder, so
# detection is exercised against /proc rather than a mock.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
agent_pid=
cleanup() { [[ -n $agent_pid ]] && kill "$agent_pid" 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT
fails=0
check() {  # <description> <condition...>
    local what=$1; shift
    if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}

root=$tmp/repos
mkdir -p "$root"/{alpha/.git,beta,plain,"with space"/.git,worktree} "$tmp/bin"
echo "# notes" > "$root/beta/CLAUDE.md"
echo "gitdir: elsewhere" > "$root/worktree/.git"   # a linked worktree's .git is a file
echo "not a folder" > "$root/stray-file"

calls=$tmp/terminal.args
cat > "$tmp/bin/xfce4-terminal" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$calls"
EOF
chmod +x "$tmp/bin/xfce4-terminal"

run() { rm -f "$calls"; PATH="$tmp/bin:$PATH" AGENTS_ROOT=$root bash "$here/agents.sh" "$@"; }
absent() { ! grep -q "$@"; }
arg_lines() { grep -c -- "$1" "$calls"; }
# The --command value, split the way the terminal splits it (shell rules).
tab_command() {
    sed -n 's/^--command=//p' "$calls" | sed -n "${1}p" |
        python3 -c 'import shlex, sys; print("\n".join(shlex.split(sys.stdin.read())))'
}

# --- which folders are projects ------------------------------------------
out=$(run --list); rc=$?
check 'list: exits 0'                       test "$rc" -eq 0
check 'list: git repo included'             grep -q '^alpha ' <<< "$out"
check 'list: CLAUDE.md folder included'     grep -q '^beta ' <<< "$out"
check 'list: worktree (.git file) included' grep -q '^worktree ' <<< "$out"
check 'list: name with a space included'    grep -q '^with space ' <<< "$out"
check 'list: plain folder left out'         absent '^plain' <<< "$out"
check 'list: stray file left out'           absent '^stray' <<< "$out"
check 'list: opens nothing'                 test ! -e "$calls"

# --- opening ---------------------------------------------------------------
out=$(run); rc=$?
check 'open: exits 0'                        test "$rc" -eq 0
check 'open: one window'                     test "$(arg_lines '^--window$')" -eq 1
check 'open: window comes first'             test "$(head -1 "$calls")" = --window
check 'open: a tab for each other project'   test "$(arg_lines '^--tab$')" -eq 3
check 'open: tabs in name order'             test "$(sed -n 's/^--title=//p' "$calls" | paste -sd,)" = "alpha,beta,with space,worktree"
check 'open: each tab in its folder'         grep -qx -- "--working-directory=$(realpath "$root/with space")" "$calls"
check 'open: titles stay the project name'   test "$(arg_lines '^--dynamic-title-mode=none$')" -eq 4
check 'open: continues the last conversation' test "$(tab_command 1 | paste -sd'|')" = 'bash|-ic|claude --continue; exec bash'
check 'open: reports what it opened'         grep -q 'opened: alpha beta with space worktree' <<< "$out"

run --fresh > /dev/null
check 'fresh: starts new conversations'      test "$(tab_command 2 | paste -sd'|')" = 'bash|-ic|claude; exec bash'

# --- a project that already has an agent ----------------------------------
cp "$(command -v sleep)" "$tmp/bin/claude"
(cd "$root/alpha" && exec "$tmp/bin/claude" 60) &
agent_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ $(readlink "/proc/$agent_pid/cwd" 2>/dev/null) == "$(realpath "$root/alpha")" ]] && break
    sleep 0.1
done

out=$(run --list)
check 'list: running agent shown'            grep -q '^alpha .*agent running' <<< "$out"
check 'list: idle project not marked'        absent '^beta .*agent running' <<< "$out"
out=$(run)
check 'busy: its tab is skipped'             absent -x -- --title=alpha "$calls"
check 'busy: the next project gets the window' test "$(sed -n 2p "$calls")" = --title=beta
check 'busy: says which was skipped'         grep -q 'already have an agent: alpha' <<< "$out"

for p in beta "with space" worktree; do
    (cd "$root/$p" && exec "$tmp/bin/claude" 60) & pids+=("$!")
done
sleep 0.3
out=$(run); rc=$?
kill "${pids[@]}" 2>/dev/null
check 'all busy: opens nothing'              test ! -e "$calls"
check 'all busy: says so, exits 0'           test "$rc" -eq 0 -a -n "$(grep 'nothing to open' <<< "$out")"
kill "$agent_pid" 2>/dev/null; agent_pid=

# --- refusals --------------------------------------------------------------
run --bogus 2> "$tmp/err"; rc=$?
check 'unknown option: exits 2'              test "$rc" -eq 2
check 'unknown option: opens nothing'        test ! -e "$calls"
AGENTS_ROOT=$tmp/nowhere bash "$here/agents.sh" 2> "$tmp/err"; rc=$?
check 'missing root: exits 1'                test "$rc" -eq 1
mkdir "$tmp/empty"
AGENTS_ROOT=$tmp/empty bash "$here/agents.sh" 2> "$tmp/err"; rc=$?
check 'no projects: exits 1 with a reason'   test "$rc" -eq 1 -a -n "$(grep 'no git repositories' "$tmp/err")"
# A PATH holding only what the script uses, so a terminal installed on this
# machine can't be found (and opened) instead.
mkdir "$tmp/bare"
for tool in realpath readlink pgrep id basename sed; do ln -s "$(command -v "$tool")" "$tmp/bare/$tool"; done
PATH=$tmp/bare AGENTS_ROOT=$root "$(command -v bash)" "$here/agents.sh" 2> "$tmp/err"; rc=$?
check 'no terminal: exits 1 with a reason'   test "$rc" -eq 1 -a -n "$(grep 'not installed' "$tmp/err")"
check 'help: prints usage'                   grep -q -- --fresh <(bash "$here/agents.sh" --help)

if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
