#!/usr/bin/env bash
set -uo pipefail

# Advisory-only health check for the dev VM. Queries the same signals used to
# tell apart the two confirmed failure mechanisms during live incidents (see
# debian-server-baselines/docs/reports/dev-vm-ssh-banner-timeout-cascade.md)
# and prints what to run, if anything -- it never takes any action itself.
# Each check is timeout-wrapped individually so one hung command (expected
# once the VM is actually under real pressure -- see that same report's
# "Later incidents on this VM" section) doesn't block the rest, and a hang is
# itself treated as a signal.

HOST="${1:-dev}"
TIMEOUT=8

q() { timeout "$TIMEOUT" ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" "$1" 2>/dev/null; }

# memory_signature SWAP_PCT AVAIL_PCT SYS_PSI SLICE_PCT SLICE_PSI
#   -> pressure | idle | unknown | ok
# Full swap or a slice at its MemoryHigh ceiling is only pressure when memory
# is actually short: RAM nearly gone, or tasks stalling on memory (PSI). Swap
# fills with paged-out idle processes, and the slice's MemoryCurrent counts
# reclaimable page cache, so a busy slice sits near its ceiling in normal use
# (dotfiles#28, #49). Each limit is judged by the stall it can cause: swap by
# the system-wide PSI, the slice by its own cgroup PSI (the slice can be
# throttled at MemoryHigh while the host as a whole is fine).
# "idle" = near a limit with nothing stalling. An EMPTY (unreadable) PSI is not
# 0: without it, "nothing stalling" is unproven, so a near limit that low RAM
# doesn't already show as short is "unknown", never "idle".
# Precedence: pressure > unknown > idle > ok.
memory_signature() {
    local swap=$1 avail=$2 sys_psi=$3 slice=$4 slice_psi=$5
    local swap_near=0 slice_near=0 a b
    [ "$swap" -ge 80 ] && swap_near=1
    [ "$slice" -ge 90 ] && slice_near=1
    a=$(_limit_state "$swap_near" "$avail" "$sys_psi")
    b=$(_limit_state "$slice_near" "$avail" "$slice_psi")
    if [ "$a" = pressure ] || [ "$b" = pressure ]; then echo pressure
    elif [ "$a" = unknown ] || [ "$b" = unknown ]; then echo unknown
    elif [ "$a" = idle ] || [ "$b" = idle ]; then echo idle
    else echo ok
    fi
}

# _limit_state NEAR(0|1) AVAIL_PCT PSI -> pressure | idle | unknown | ok
# "short" = AVAIL < 15, or PSI >= 5. PSI `some avg60` is the share of the last
# 60 s in which at least one task waited on memory: ~0 on a healthy host, and
# MemoryHigh throttling or real thrashing push it well above. 5% (3 s/min)
# separates sustained stalls from momentary reclaim. No recorded incident
# captured PSI under real pressure, so 5 is reasoned, not data-tuned: record
# readings in future incident write-ups and retune.
_limit_state() {
    local near=$1 avail=$2 psi=$3
    [ "$near" -eq 1 ] || { echo ok; return; }
    if [ "$avail" -lt 15 ]; then echo pressure
    elif [ -z "$psi" ]; then echo unknown
    elif [ "$psi" -ge 5 ]; then echo pressure
    else echo idle
    fi
}

# Tests source this file for memory_signature only.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

# vscode-ssh-budget sits next to this script, both in the repo (*.sh) and
# once installed to ~/.local/bin (no suffix); PATH is the last resort.
vscode_ssh_budget() {
    local dir cand
    dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
    for cand in "$dir/vscode-ssh-budget.sh" "$dir/vscode-ssh-budget"; do
        [ -x "$cand" ] && { "$cand" "$@"; return; }
    done
    if command -v vscode-ssh-budget > /dev/null 2>&1; then
        vscode-ssh-budget "$@"
        return
    fi
    echo "vscode-ssh-budget not found -- re-run install.sh" >&2
    return 1
}

# VS Code Remote-SSH's connect budget (vscode-ssh-budget has the derivation),
# and the remote server must also start inside the window. Flag a fresh
# handshake that uses half the budget -- see
# incident-2026-10-12-slow-mobile-link-remote-ssh-timeout.md.
VSCODE_BUDGET_SECS=$(vscode_ssh_budget "$HOST") || exit 2
SLOW_HANDSHAKE_SECS=$(( (VSCODE_BUDGET_SECS + 1) / 2 ))

# Wall-clock seconds for one fresh, non-multiplexed handshake, or empty if it
# failed. Generous timeouts on purpose: a slow-but-working link must not be
# misread as a dead VM or a zombie ControlMaster. Probes inherit the host's
# own ConnectTimeout and get Remote-SSH's whole budget plus slack, so
# raising ConnectTimeout in ssh config can't leave a stale cap here.
PROBE_TIMEOUT_SECS=$(( VSCODE_BUDGET_SECS + 3 ))
fresh_handshake_secs() {
    local start end
    start=$(date +%s%N)
    timeout "$PROBE_TIMEOUT_SECS" ssh -o ControlPath=none -o BatchMode=yes "$HOST" true </dev/null 2>/dev/null || return 1
    end=$(date +%s%N)
    echo $(( (end - start) / 1000000000 ))
}

echo "Checking $HOST..."

# A zombie ControlMaster needs an existing master socket. Resolve the path
# before probing, since the probe itself may create a fresh master.
CTL_PATH=$(ssh -G "$HOST" 2>/dev/null | awk '$1 == "controlpath" { print $2 }')
HAD_MASTER=0
[ -n "$CTL_PATH" ] && [ "$CTL_PATH" != "none" ] && [ -S "$CTL_PATH" ] && HAD_MASTER=1

if ! timeout "$PROBE_TIMEOUT_SECS" ssh -o BatchMode=yes "$HOST" true </dev/null 2>/dev/null; then
    # A failure here could mean dev is actually down, the local ControlMaster
    # to dev is a zombie (see dotfiles/notes/ssh-controlmaster-zombie-after-resume.md
    # -- ssh -O check misleadingly reports it "alive"), or the client network is
    # slow/flaky. A fresh, non-multiplexed connection tells them apart.
    if FRESH_SECS=$(fresh_handshake_secs); then
        echo ""
        if [ "$HAD_MASTER" -eq 1 ]; then
            echo "LOCAL ISSUE -- dev is fine (a non-multiplexed connection succeeded), but the"
            echo "connection through your existing SSH ControlMaster to $HOST failed -- that master is likely a zombie."
            echo "-> fix-ssh (no flags) to clear it. This should already auto-run on every laptop"
            echo "   resume via the ssh-control-reset sleep hook -- if you're seeing this, worth"
            echo "   confirming that hook is still installed: ls /etc/systemd/system-sleep/ssh-control-reset"
        else
            echo "FLAKY LINK -- dev is fine, but the first connection attempt failed and a retry"
            echo "succeeded (${FRESH_SECS}s handshake). No ControlMaster existed, so this is your"
            echo "client network, not dev and not a zombie master."
            echo "-> Nothing to run on dev. If VS Code Remote-SSH keeps timing out, switch networks."
        fi
        exit 1
    fi
    echo ""
    echo "UNREACHABLE -- $HOST didn't respond even to a fresh, non-multiplexed connection."
    echo "-> (cd ~/repos/debian-server-baselines && make check) for metrics,"
    echo "   then make recover if it's actually down (may need a VM reboot/reset)."
    exit 1
fi

# dev answered, but measure a fresh handshake anyway: the multiplexed probe
# above can succeed instantly over an existing master and hide a link too slow
# for any new connection (VS Code Remote-SSH opens its own).
FRESH_SECS=$(fresh_handshake_secs)
SLOW_LINK=0
[ -n "$FRESH_SECS" ] && [ "$FRESH_SECS" -ge "$SLOW_HANDSHAKE_SECS" ] && SLOW_LINK=1

DOCKER_RESTARTS=$(q "systemctl --user show docker.service -p NRestarts --value")
MEM_USED=$(q "free -m | awk '/Mem:/{print \$3}'")
MEM_TOTAL=$(q "free -m | awk '/Mem:/{print \$2}'")
MEM_AVAIL=$(q "free -m | awk '/Mem:/{print \$7}'")
# Share of the last 60s some task stalled on memory (PSI). Integer part only.
PSI_SOME60=$(q "awk -F'[ =]' '/^some/{print int(\$5)}' /proc/pressure/memory")
# Same, for the slice's own cgroup: MemoryHigh throttling shows here even when
# the system-wide figure is calm.
SLICE_PSI_FILE=/sys/fs/cgroup/user.slice/user-1000.slice/memory.pressure
SLICE_PSI60=$(q "awk -F'[ =]' '/^some/{print int(\$5)}' $SLICE_PSI_FILE")
SWAP_USED=$(q "free -m | awk '/Swap:/{print \$3}'")
SWAP_TOTAL=$(q "free -m | awk '/Swap:/{print \$2}'")
SLICE_CUR=$(q "systemctl show user-1000.slice -p MemoryCurrent --value")
SLICE_HIGH=$(q "systemctl show user-1000.slice -p MemoryHigh --value")
LOAD1=$(q "cut -d' ' -f1 /proc/loadavg")
EXTHOST_COUNT=$(q "pgrep -fc 'type=extensionHost'")
OLDEST_SECS=$(q "ps -eo etimes,cmd --sort=start_time | grep '[.]vscode-server/' | head -1 | awk '{print \$1}'")

HUNG=0
for v in "$DOCKER_RESTARTS" "$MEM_USED" "$SWAP_TOTAL" "$SLICE_CUR" "$LOAD1"; do
    [ -z "$v" ] && HUNG=1
done

if [ "$HUNG" -eq 1 ]; then
    echo ""
    echo "PARTIAL/HUNG -- basic checks (free/systemctl) took too long or failed."
    echo "That itself is a distress signal (seen during the 2026-08-17 incident, where"
    echo "even 'free -h' and 'ps aux' stalled under real pressure)."
    echo "-> fix-ssh --vscode $HOST is the first thing to try; if that also hangs/fails,"
    echo "   (cd ~/repos/debian-server-baselines && make recover)."
    exit 1
fi

SWAP_PCT=0
[ "$SWAP_TOTAL" -gt 0 ] 2>/dev/null && SWAP_PCT=$((SWAP_USED * 100 / SWAP_TOTAL))

AVAIL_PCT=100
[ "${MEM_TOTAL:-0}" -gt 0 ] 2>/dev/null && AVAIL_PCT=$((MEM_AVAIL * 100 / MEM_TOTAL))

SLICE_PCT=0
[ "${SLICE_HIGH:-0}" -gt 0 ] 2>/dev/null && SLICE_PCT=$((SLICE_CUR * 100 / SLICE_HIGH))
MEMORY=$(memory_signature "$SWAP_PCT" "$AVAIL_PCT" "$PSI_SOME60" "$SLICE_PCT" "$SLICE_PSI60")

echo ""
OLDEST_HOURS=0
[ "${OLDEST_SECS:-0}" -gt 0 ] 2>/dev/null && OLDEST_HOURS=$((OLDEST_SECS / 3600))

echo "  docker.service restarts : $DOCKER_RESTARTS"
echo "  RAM used                : ${MEM_USED}Mi / ${MEM_TOTAL}Mi"
echo "  RAM available            : ${MEM_AVAIL}Mi (${AVAIL_PCT}%)"
echo "  swap used                : ${SWAP_USED}Mi / ${SWAP_TOTAL}Mi (${SWAP_PCT}%)"
echo "  memory stall (PSI 60s)   : ${PSI_SOME60:-?}%"
echo "  slice stall (PSI 60s)    : ${SLICE_PSI60:-?}%"
echo "  user-1000.slice          : ${SLICE_PCT}% of MemoryHigh ceiling"
echo "  load average (1m)        : $LOAD1"
echo "  open vscode windows      : ${EXTHOST_COUNT:-0} (extensionHost count)"
echo "  oldest vscode session    : ~${OLDEST_HOURS}h old"
echo ""

ACTION=""
if [ "${DOCKER_RESTARTS:-0}" -gt 0 ] 2>/dev/null; then
    echo "SIGNATURE: docker.service has restarted -- matches the Docker crash-loop mechanism."
    echo "-> (cd ~/repos/debian-server-baselines && make recover) -- likely needs a VM reboot."
    ACTION=1
fi

if [ "$MEMORY" = idle ] && [ "$SWAP_PCT" -ge 80 ]; then
    echo "NOTE: swap is ${SWAP_PCT}% full, but ${AVAIL_PCT}% of RAM is available and nothing is"
    echo "stalling on memory -- idle processes paged out, not pressure. Headroom is thin, though:"
    echo "-> see what's holding it: ssh $HOST 'tmux ls' (long-idle agent sessions are the usual cause)."
fi
if [ "$MEMORY" = idle ] && [ "$SLICE_PCT" -ge 90 ]; then
    echo "NOTE: user-1000.slice is at ${SLICE_PCT}% of its MemoryHigh ceiling, but nothing is"
    echo "stalling on memory -- the kernel is reclaiming page cache there, which is normal."
    echo "Nothing to run."
fi

# unknown counts as a finding (exit 1): a limit is near and the PSI reading that
# would tell idle from pressure is missing, so a human should look. No fix-ssh
# advice, since nothing is shown to be wrong.
if [ "$MEMORY" = unknown ]; then
    UNREADABLE=""
    [ "$SWAP_PCT" -ge 80 ] && [ -z "$PSI_SOME60" ] && UNREADABLE="system-wide (/proc/pressure/memory)"
    if [ "$SLICE_PCT" -ge 90 ] && [ -z "$SLICE_PSI60" ]; then
        UNREADABLE="${UNREADABLE:+$UNREADABLE and }user-1000.slice's own ($SLICE_PSI_FILE)"
    fi
    echo "NOTE: a memory limit is near, but the $UNREADABLE memory pressure (PSI) reading"
    echo "couldn't be read, so this can't tell idle from pressure. Check by hand:"
    echo "-> ssh $HOST 'cat /proc/pressure/memory $SLICE_PSI_FILE'"
    ACTION=1
fi

if [ "$MEMORY" = pressure ]; then
    echo "SIGNATURE: swap/memory ceiling pressure."
    if [ "$OLDEST_HOURS" -ge 12 ] 2>/dev/null; then
        echo "Oldest session is ~${OLDEST_HOURS}h old (well past a normal work session) -- this"
        echo "matches the vscode-server orphaned-session pileup mechanism."
        echo "-> fix-ssh --vscode $HOST (safe with tmux-hosted agent sessions -- see"
        echo "   debian-server-baselines/docs/agent-host.md, 'e. VS Code server reaper')."
        echo "   May need 2-3 attempts under real pressure; check this script again"
        echo "   afterward to confirm recovery."
    else
        echo "Oldest session is only ~${OLDEST_HOURS}h old with ${EXTHOST_COUNT:-0} window(s) open --"
        echo "this looks like real, current usage (e.g. multiple heavy Remote-SSH windows), not"
        echo "an orphaned pileup. fix-ssh --vscode $HOST kills EVERY session indiscriminately,"
        echo "live ones included -- confirm the open-window count matches what you actually have"
        echo "open before running it. If it doesn't match, or you don't need all of them open,"
        echo "closing a window (or fix-ssh --vscode $HOST if you're fine losing all of them) will"
        echo "relieve the pressure directly."
    fi
    ACTION=1
fi

if [ "$SLOW_LINK" -eq 1 ]; then
    echo "SIGNATURE: slow client link -- a fresh SSH handshake took ~${FRESH_SECS}s of"
    echo "VS Code Remote-SSH's ~${VSCODE_BUDGET_SECS}s connect budget."
    echo "dev itself is fine; this is your network. Remote-SSH may time out."
    echo "-> Switch networks if Remote-SSH won't connect. Nothing to run on dev."
    ACTION=1
fi

LOAD1_INT=${LOAD1%%.*}
if [ -z "$ACTION" ] && [ "${LOAD1_INT:-0}" -ge 8 ] 2>/dev/null; then
    echo "SIGNATURE: load average elevated with no other clear cause."
    echo "-> (cd ~/repos/debian-server-baselines && make postmortem) to capture what's running before it resolves itself."
    ACTION=1
fi

if [ -z "$ACTION" ]; then
    echo "Looks fine -- no action needed."
    exit 0
fi

exit 1
