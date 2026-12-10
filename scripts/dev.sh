#!/usr/bin/env bash
# Reopen a tmux session on the dev VM in one step. It never creates a session
# unless asked, so a typo or a stray command can't leave clutter behind.
#
#   dev                  tmux's session picker on dev (a fresh session in
#                        ~/repos when none exist yet)
#   dev SESSION          attach to the session with exactly that name
#   dev REPO             a menu for ~/repos/REPO: each session working there
#                        (whatever it is called), a new session, or a plain
#                        shell in the folder. Enter takes the obvious choice:
#                        the one session if there is exactly one, the plain
#                        shell if there are none; with several, pick one.
#   dev REPO N           attach to session REPO-N if it exists, else the menu
#                        (where "new" creates REPO-N)
#   dev -n REPO [N]      create a session in ~/repos/REPO without asking:
#                        REPO-N, or else the first free name of REPO, REPO-2,
#                        REPO-3... (-n REPO N attaches if REPO-N exists)
#
# REPO may be any unique prefix of a repo name; an ambiguous or unknown one is
# refused with the candidates, never guessed. A session counts as working in
# a repo when any of its panes is in that repo's folder. The plain shell ends
# when you leave it; nothing keeps running there.
#
# When the connection drops (ssh exits 255: network change, suspend, link
# timeout) it reconnects and reattaches by itself, backing off up to 30s;
# the tmux session on dev never went away. Before the wait it puts the
# terminal back to normal (so scrolling scrolls), and anything typed during
# the wait is dropped rather than sent to dev on reconnect. Detaching (prefix d) or exiting
# the session ends it. Ctrl-C stops a reconnect wait.
#
# Ctrl-Z is ignored. Once connected it reaches the program on dev as usual
# (the terminal is raw, so it travels as a key); it only reached dev itself
# while connecting or waiting to reconnect, where it paused the loop silently
# until `fg` -- after a resume, keys pressed at a frozen window did exactly
# that. The cost: ssh's own ~^Z escape does nothing here.
#
# Each connection bypasses ControlMaster (ControlPath=none): after a resume a
# shared master can look alive while carrying nothing (see
# notes/ssh-controlmaster-zombie-after-resume.md), and a reconnect loop that
# reuses it would retry into the same dead socket.
#
# DEV_HOST overrides the ssh host (default: dev).
set -uo pipefail

DEV_HOST=${DEV_HOST:-dev}
MAX_BACKOFF=30

# Runs ON dev, shipped there with declare -f, so the copy tested locally is
# the copy that runs. Prints the one repo under ROOT matching NAME (exact
# name first, then unique prefix); otherwise explains on stderr and returns 2.
resolve_repo() {
    local root=$1 name=$2 d
    local -a hits=()
    case $name in
        '' | */* | . | ..)
            echo "dev: not a repo name: '$name'" >&2
            return 2
            ;;
    esac
    if [ -d "$root/$name" ]; then
        printf '%s\n' "$name"
        return 0
    fi
    for d in "$root/$name"*/; do
        [ -d "$d" ] || continue
        d=${d%/}
        hits+=("${d##*/}")
    done
    case ${#hits[@]} in
        1)
            printf '%s\n' "${hits[0]}"
            return 0
            ;;
        0) echo "dev: no repo in $root matches '$name'" >&2 ;;
        *) echo "dev: '$name' matches several repos: ${hits[*]}" >&2 ;;
    esac
    return 2
}

# tmux turns '.' and ':' in a session name into '_' (they're target
# separators); doing it here keeps the name we ask for the name we get.
session_name() {
    local s=$1
    s=${s//./_}
    s=${s//:/_}
    printf '%s\n' "$s"
}

# Runs ON dev: the sessions with a pane in folder $1 or below it, one per
# line, each once.
repo_sessions() {
    tmux list-panes -a -F '#{session_name}'$'\t''#{pane_current_path}' 2> /dev/null |
        awk -F '\t' -v d="$1" '($2 == d || index($2, d "/") == 1) && !seen[$1]++ { print $1 }'
}

# Runs ON dev: the first of NAME, NAME-2, NAME-3... with no session yet.
free_session_name() {
    local base n=2 s
    base=$(session_name "$1")
    s=$base
    # "=" makes tmux match the name exactly, never as a prefix.
    while tmux has-session -t "=$s" 2> /dev/null; do
        s="$base-$n"
        n=$((n + 1))
    done
    printf '%s\n' "$s"
}

# Runs ON dev: after an Esc, read and drop the rest of the key's escape
# sequence -- CSI (Esc [ params final, e.g. arrows, Ctrl-arrows, F5+) or SS3
# (Esc O x, arrows in application mode, F1-F4) -- so none of its bytes are
# taken as keys, and nothing after it is. A lone Esc or Alt-key reads at most
# one more byte; the short timeout keeps a bare Esc from waiting.
skip_escape() {
    local c n
    IFS= read -rsn1 -t 0.05 c || return 0
    case $c in
        '[')
            while IFS= read -rsn1 -t 0.05 c; do
                # A CSI sequence ends at its first byte in @ through ~
                # (0x40-0x7e), compared by code: a bracket range would
                # follow the locale's collation.
                printf -v n '%d' "'$c"
                ((n >= 0x40 && n <= 0x7e)) && return 0
            done
            ;;
        O) IFS= read -rsn1 -t 0.05 c || : ;;
    esac
    return 0
}

# Runs ON dev: the menu for one repo. $1 is the repo folder, $2 the name a new
# session would get, the rest the sessions working there. Enter takes the
# default (the one session, or the plain shell when there are none; several
# have no default). q or Ctrl-D cancels.
#
# With nine sessions or fewer each choice is one key, acted on at once, and
# keys that are not a choice are dropped without being echoed: an arrow key
# or a stray Esc used to land on the Choice line as ^[[A. More than nine need
# two-digit numbers, so the menu falls back to reading a line.
repo_menu() {
    local dir=$1 newname=$2 default='' raw ans i key=0
    local hint
    shift 2
    case $# in
        0) default=s ;;
        1) default=1 ;;
    esac
    (($# <= 9)) && key=1
    printf '%s\n' "${dir/#$HOME/\~}" >&2
    for ((i = 1; i <= $#; i++)); do
        printf '  %d) %s%s\n' "$i" "${!i}" "$([ "$default" = "$i" ] && echo '   <- Enter')" >&2
    done
    printf '  n) new session (%s)\n' "$newname" >&2
    printf '  s) just a shell in the folder%s\n' "$([ "$default" = s ] && echo '   <- Enter')" >&2
    printf '  q) cancel\n' >&2
    hint="Pick $( (($# > 0)) && printf '1-%d, ' $#)n, s or q."
    printf 'Choice: ' >&2
    while :; do
        if ((key)); then
            IFS= read -rsn1 raw || { echo >&2; exit 1; }
            case $raw in
                $'\e')
                    skip_escape
                    continue
                    ;;
                $'\x04') echo >&2; exit 1 ;;
            esac
        else
            IFS= read -r raw || { echo >&2; exit 1; }
        fi
        ans=${raw:-$default}
        case $ans in
            n | s | q) ;;
            *) [[ $ans =~ ^[1-9][0-9]*$ ]] && ((ans <= $#)) || ans='' ;;
        esac
        if [ -z "$ans" ]; then
            # Not a choice. A printable key, or Enter with no default, gets
            # the hint; a control character (Tab, Ctrl-x) is dropped quietly.
            if ((key)) && [[ -n $raw && $raw != [[:print:]] ]]; then
                continue
            fi
            ((key)) && echo >&2
            printf '%s\nChoice: ' "$hint" >&2
            continue
        fi
        ((key)) && printf '%s\n' "$ans" >&2
        case $ans in
            n) exec tmux new-session -s "$newname" -c "$dir" ;;
            s)
                printf 'A plain shell: it ends when you leave, and nothing keeps running.\n' >&2
                cd "$dir" || exit 1
                exec "${SHELL:-/bin/bash}" -l
                ;;
            q) exit 1 ;;
            *) exec tmux attach -t "=${!ans}" ;;
        esac
    done
}

# Runs ON dev: [-n] NAME [SUFFIX], or the picker when no name is given. See
# the usage at the top for what each form does.
remote_main() {
    local root="$HOME/repos" new=0 repo sess
    local -a sessions=()
    if [ "${1:-}" = -n ]; then
        new=1
        shift
    fi
    if [ -z "${1:-}" ]; then
        if tmux has-session 2> /dev/null; then
            exec tmux attach \; choose-tree -s
        fi
        exec tmux new-session -s main -c "$root"
    fi
    if [ "$new" -eq 0 ] && [ -z "${2:-}" ] && tmux has-session -t "=$1" 2> /dev/null; then
        exec tmux attach -t "=$1"
    fi
    repo=$(resolve_repo "$root" "$1") || exit 2
    if [ -n "${2:-}" ]; then
        sess=$(session_name "$repo-$2")
        if [ "$new" -eq 1 ] || tmux has-session -t "=$sess" 2> /dev/null; then
            exec tmux new-session -A -s "$sess" -c "$root/$repo"
        fi
        repo_menu "$root/$repo" "$sess"
    fi
    if [ "$new" -eq 1 ]; then
        exec tmux new-session -s "$(free_session_name "$repo")" -c "$root/$repo"
    fi
    mapfile -t sessions < <(repo_sessions "$root/$repo")
    repo_menu "$root/$repo" "$(free_session_name "$repo")" "${sessions[@]}"
}

# The command line ssh hands dev's login shell: the functions above plus
# the call, every piece %q-quoted so repo names reach dev as data.
remote_command() {
    local script q arg
    script="$(declare -f resolve_repo session_name repo_sessions free_session_name skip_escape repo_menu remote_main); remote_main \"\$@\""
    q="bash -c $(printf '%q' "$script") dev"
    for arg in "$@"; do
        q+=" $(printf '%q' "$arg")"
    done
    printf '%s\n' "$q"
}

# Undoes the terminal modes tmux on dev turned on, which a dropped link never
# turns off: mouse reporting (scrolls print as "0;64;20M"), the alternate
# screen (where XFCE Terminal turns the wheel into arrow keys, so scrolling
# while disconnected typed ^[OA), application cursor keys and keypad,
# bracketed paste, and a hidden cursor. tmux sets them all again on reattach.
terminal_restore() {
    printf '\033[?1000l\033[?1002l\033[?1003l\033[?1005l\033[?1006l\033[?1015l'
    printf '\033[?1049l\033[?1l\033>\033[?2004l\033[?25h'
}

# Drops whatever was typed (or scrolled) while disconnected, so none of it
# reaches the menu or shell on dev once ssh reconnects: Up arrows there recall
# old commands, and one stray Enter would run one. Read in non-canonical mode
# with a short timeout, so a half-typed line is dropped too; bounded, so a
# held key cannot keep it here.
discard_typeahead() {
    [ -t 0 ] || return 0
    local _ n=0
    while ((n++ < 4096)) && IFS= read -rsn1 -t 0.05 _; do :; done
    return 0
}

main() {
    case ${1:-} in
        -h | --help)
            sed -n '2,/^set -uo/{/^set -uo/d;s/^# \{0,1\}//;p}' "$0"
            return 0
            ;;
    esac
    local -a new=()
    if [ "${1:-}" = -n ]; then
        new=(-n)
        shift
        if [ -z "${1:-}" ]; then
            echo "dev: -n needs a repo: dev -n REPO [N]" >&2
            return 2
        fi
    fi
    if [ $# -gt 2 ]; then
        echo "usage: dev [-n] [REPO [N]] | dev SESSION" >&2
        return 2
    fi
    if [ -n "${2:-}" ] && ! [[ $2 =~ ^[0-9A-Za-z_-]+$ ]]; then
        echo "dev: session suffix must be letters, digits, - or _: '$2'" >&2
        return 2
    fi

    local cmd rc backoff=2 started
    cmd=$(remote_command "${new[@]}" "$@")
    # Ignored, not trapped: ssh and sleep inherit the ignore, so a Ctrl-Z
    # while connecting or waiting pauses none of them (see the top).
    trap '' TSTP
    while :; do
        started=$SECONDS
        ssh -t -o ControlPath=none "$DEV_HOST" "$cmd"
        rc=$?
        # 255 is ssh's own failure (no route, timeout, dropped link);
        # anything else came from dev: a detach, an exit, a refused name.
        [ "$rc" -eq 255 ] || return "$rc"
        terminal_restore
        # A connection that held for a while earns a quick retry; repeated
        # failures to connect back off.
        if [ $((SECONDS - started)) -ge 60 ]; then backoff=2; fi
        printf '\ndev: connection to %s lost; reconnecting in %ss (Ctrl-C to stop)\n' "$DEV_HOST" "$backoff" >&2
        sleep "$backoff" || return 130
        discard_typeahead
        backoff=$((backoff * 2 > MAX_BACKOFF ? MAX_BACKOFF : backoff * 2))
    done
}

# Sourced (by the tests): define, don't run.
(return 0 2> /dev/null) && return 0
main "$@"
