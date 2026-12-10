# shellcheck shell=bash
# Personal bash additions -- tracked in dotfiles (bash/exports.sh). Sourced,
# not executed, so it has no shebang -- the directive above tells shellcheck
# the target shell instead.
#
# install.sh copies this to ~/.config/dotfiles/exports.sh and sources it from
# ~/.bashrc via a guarded block appended once, the same pattern ssh/defaults.conf
# uses for ~/.ssh/config. Safe to re-run: every PATH addition below is guarded
# against double-prepending.

# nvm -- installed separately, not part of this repo, so shellcheck can't
# follow these.
export NVM_DIR="$HOME/.config/nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

# pnpm
export PNPM_HOME="$HOME/.local/share/pnpm"
case ":$PATH:" in
    *":$PNPM_HOME/bin:"*) ;;
    *) export PATH="$PNPM_HOME/bin:$PATH" ;;
esac

# User-local scripts (dotfiles' own aliases install here, as do several
# third-party CLI installers e.g. Antigravity).
case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) export PATH="$HOME/.local/bin:$PATH" ;;
esac

# VPS admin-UI tunnel aliases
alias cockpit-on='ssh -fN vps1-cockpit && echo "Cockpit  → http://localhost:9090" && xdg-open http://localhost:9090'
alias cockpit-off='pkill -f "ssh -fN vps1-cockpit"'
alias netdata-on='ssh -fN vps1-netdata && echo "Netdata  → http://localhost:19999" && xdg-open http://localhost:19999'
alias netdata-off='pkill -f "ssh -fN vps1-netdata"'
alias adminui-on='cockpit-on && netdata-on'
alias adminui-off='cockpit-off; netdata-off'

# One ssh-agent for every shell of this login, so a key's passphrase is typed
# once: ssh/defaults.conf's AddKeysToAgent stores the key in it on first use.
# A desktop login (XFCE) starts an agent and passes SSH_AUTH_SOCK down, so
# usually this does nothing. It steps in only when this shell can't reach an
# agent (a text-console or SSH login), and then uses one fixed socket, so every
# later shell finds the same agent instead of starting its own.
_dotfiles_ssh_agent() {
    local sock="${XDG_RUNTIME_DIR:-$HOME/.ssh}/ssh-agent.socket"
    # ssh-add -l exits 2 when it can't reach an agent, 0 or 1 when it can
    if [ -n "${SSH_AUTH_SOCK:-}" ]; then
        ssh-add -l > /dev/null 2>&1
        [ $? -ne 2 ] && return
    fi
    export SSH_AUTH_SOCK="$sock"
    ssh-add -l > /dev/null 2>&1
    [ $? -ne 2 ] && return
    rm -f "$sock"  # left behind by an agent that has exited
    eval "$(ssh-agent -s -a "$sock")" > /dev/null
}
_dotfiles_ssh_agent
unset -f _dotfiles_ssh_agent

# Tab completion for dev (scripts/dev.sh): after `dev`, repo names under
# ~/repos on the dev VM and tmux session names there; after `dev -n`, repo
# names only. The list is cached for 10 minutes (sessions come and go more
# often than repos) so a Tab rarely waits on the network. The fetch is capped
# at 4s (a frozen ControlMaster can outlast ssh's own ConnectTimeout); when it
# fails the last list, however old, is used.
_dotfiles_dev_complete() {
    local kind
    case $COMP_CWORD in
        1) kind='repo|session' ;;
        2) [ "${COMP_WORDS[1]}" = -n ] && kind=repo || return 0 ;;
        *) return 0 ;;
    esac
    local cache="${XDG_CACHE_HOME:-$HOME/.cache}/dotfiles/dev-targets" fresh
    # Runs on dev: one "repo<TAB>name" or "session<TAB>name" line per target.
    # Its $d stays single-quoted here.
    # shellcheck disable=SC2016
    local list='cd ~/repos && for d in */; do printf "repo\t%s\n" "${d%/}"; done
tmux ls -F "session	#{session_name}" 2> /dev/null'
    if [ ! -s "$cache" ] || [ -z "$(find "$cache" -mmin -10 2> /dev/null)" ]; then
        if fresh=$(timeout 4 ssh -o BatchMode=yes -o ConnectTimeout=3 "${DEV_HOST:-dev}" "$list" 2> /dev/null) &&
            [ -n "$fresh" ]; then
            mkdir -p "${cache%/*}" && printf '%s\n' "$fresh" > "$cache"
        fi
    fi
    [ -s "$cache" ] || return 0
    local IFS=$'\n'
    mapfile -t COMPREPLY < <(compgen -W "$(awk -F '\t' -v k="^($kind)\$" '$1 ~ k && !seen[$2]++ { print $2 }' "$cache")" \
        -- "${COMP_WORDS[COMP_CWORD]}")
}
complete -F _dotfiles_dev_complete dev

# Mouse reporting off at every prompt. tmux and Claude Code on a remote host
# turn the terminal's mouse reporting on; when the SSH connection drops, the
# remote side never turns it off, so every scroll lands at this prompt as
# "0;32;16M..." junk. A prompt only shows when nothing else is in the
# foreground, so turning the modes off here never takes the mouse from a
# program that wants it. (The alternate screen is left alone: switching back
# at every prompt would move the cursor. `reset` clears that case.)
case $- in
    *i*)
        _dotfiles_mouse_off() { printf '\033[?1000l\033[?1002l\033[?1003l\033[?1005l\033[?1006l\033[?1015l'; }
        # Added the way /etc/profile.d/vte-2.91.sh adds its own hook: newer
        # bash keeps PROMPT_COMMAND as an array, older as one string.
        if [[ "$(declare -p PROMPT_COMMAND 2> /dev/null)" == "declare -a"* ]]; then
            case " ${PROMPT_COMMAND[*]} " in
                *" _dotfiles_mouse_off "*) ;;
                *) PROMPT_COMMAND+=(_dotfiles_mouse_off) ;;
            esac
        else
            # This branch only runs when PROMPT_COMMAND is not an array.
            # shellcheck disable=SC2128,SC2178
            case ";${PROMPT_COMMAND:-};" in
                *";_dotfiles_mouse_off;"*) ;;
                *) PROMPT_COMMAND="_dotfiles_mouse_off${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
            esac
        fi
        ;;
esac
