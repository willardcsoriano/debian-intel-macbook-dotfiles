#!/usr/bin/env bash
# agents: one terminal window with a tab per local project, each running
# Claude Code in that project's folder, so work lands in the repo it belongs
# to instead of whichever session happens to be open.
#
#   agents           open the window: one tab per project, titled with its
#                    name, continuing that folder's last conversation (a
#                    folder with none starts a new one)
#   agents --fresh   the same, but every tab starts a new conversation
#   agents --list    print the projects and which already have an agent;
#                    opens nothing
#
# A project is a directory directly under $AGENTS_ROOT (default ~/repos) that
# is a git repository or holds a CLAUDE.md, found fresh on every run, so a new
# clone gets a tab without editing this script. A project that already has a
# Claude Code process of yours working in it is skipped, so running `agents`
# twice doesn't put two sessions in one checkout. When Claude exits, its tab
# stays open as a shell in that folder.
set -euo pipefail

root=${AGENTS_ROOT:-$HOME/repos}
terminal=xfce4-terminal

mode=open
claude_cmd="claude --continue"
for arg in "$@"; do
    case $arg in
        --list) mode=list ;;
        --fresh) claude_cmd="claude" ;;
        -h | --help) sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
        *) echo "agents: unknown option '$arg' (see agents --help)" >&2; exit 2 ;;
    esac
done

if [[ ! -d $root ]]; then
    echo "agents: no project folder at $root" >&2
    exit 1
fi

# Projects, sorted by name (the glob sorts), as real paths so they compare
# equal to what /proc reports as a process's working directory.
projects=()
for dir in "$root"/*/; do
    dir=${dir%/}
    if [[ -e $dir/.git || -f $dir/CLAUDE.md ]]; then
        projects+=("$(realpath "$dir")")
    fi
done
if (( ${#projects[@]} == 0 )); then
    echo "agents: no git repositories or CLAUDE.md folders under $root" >&2
    exit 1
fi

# Folders where one of this user's Claude Code processes is working. A process
# can exit between pgrep and readlink; that one simply isn't counted.
busy=$'\n'
while read -r pid; do
    cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null) && busy+="$cwd"$'\n'
done < <(pgrep -u "$(id -u)" -x claude || true)
has_agent() { [[ $busy == *$'\n'"$1"$'\n'* ]]; }

if [[ $mode == list ]]; then
    for dir in "${projects[@]}"; do
        if has_agent "$dir"; then state="agent running"; else state="-"; fi
        printf '%-40s %s\n' "$(basename "$dir")" "$state"
    done
    exit 0
fi

if ! command -v "$terminal" > /dev/null 2>&1; then
    echo "agents: $terminal is not installed" >&2
    exit 1
fi

# One --window, then a --tab per further project; the options after each one
# describe that tab. --command takes a single string the terminal splits like
# a shell would, hence the %q quoting. bash -i reads ~/.bashrc, which is what
# puts claude (installed under nvm) on PATH in a terminal opened from the menu.
args=()
opened=() skipped=()
for dir in "${projects[@]}"; do
    name=$(basename "$dir")
    if has_agent "$dir"; then
        skipped+=("$name")
        continue
    fi
    if (( ${#opened[@]} == 0 )); then args+=(--window); else args+=(--tab); fi
    args+=(
        "--title=$name"
        --dynamic-title-mode=none
        "--working-directory=$dir"
        "--command=$(printf 'bash -ic %q' "$claude_cmd; exec bash")"
    )
    opened+=("$name")
done

if (( ${#skipped[@]} )); then
    echo "already have an agent: ${skipped[*]}"
fi
if (( ${#opened[@]} == 0 )); then
    echo "every project already has an agent; nothing to open"
    exit 0
fi
"$terminal" "${args[@]}"
echo "opened: ${opened[*]}"
