#!/bin/sh
# viber-reconnect: after the system wakes, close Viber's TCP connections so
# it opens fresh ones at once.
#
# Viber keeps a long-lived connection to its servers. During a sleep the
# server side drops it, but Viber is frozen and is never told: on waking it
# still believes it is online and only learns otherwise when TCP keepalive
# gives up, which with the kernel defaults takes many minutes. Messages sent
# in that window fail. Closing the connections from outside (ss -K, which
# needs root) makes Viber see a reset now and reconnect, without restarting
# it; tested 2026-12-04 by closing its live connection and watching the same
# process open a new one.
#
# Run as root after a wake: viber-reconnect.service starts it as its own
# transient unit when sleep.target stops, so its wait never holds up a sleep.
# Waits up to WAIT seconds for a network connection first, so Viber's
# immediate reconnect attempt has a network to use. Never fails its unit:
# a problem is reported and the script exits 0.

VIBER_EXE=${VIBER_EXE:-/opt/viber/Viber}
PROC=${PROC:-/proc}
WAIT=${WAIT:-30}

nm-online -q -t "$WAIT" 2> /dev/null ||
    echo "viber-reconnect: no network connection (waited up to ${WAIT}s); closing Viber's connections anyway"

if ! listing=$(ss -tnpH state established 2> /dev/null); then
    echo "viber-reconnect: could not list connections (ss failed); nothing closed"
    exit 0
fi

# Each line: Recv-Q Send-Q Local Peer Process, the last like
# users:(("Viber",pid=123,fd=80)) and possibly naming several processes.
# A connection counts as Viber's when one of its processes runs VIBER_EXE:
# the name alone could be any program's. A package upgrade while Viber runs
# leaves its link reading "VIBER_EXE (deleted)", and that is still Viber.
closed=0
failed=0
while read -r _ _ local peer users; do
    [ -n "$users" ] || continue
    ours=no
    for pid in $(printf '%s\n' "$users" | grep -o 'pid=[0-9]*' | cut -d= -f2); do
        exe=$(readlink "$PROC/$pid/exe" 2> /dev/null)
        if [ "${exe% (deleted)}" = "$VIBER_EXE" ]; then
            ours=yes
            break
        fi
    done
    [ "$ours" = yes ] || continue
    if ss -K -tnH state established "src $local and dst $peer" > /dev/null 2>&1; then
        closed=$((closed + 1))
    else
        failed=$((failed + 1))
    fi
done << EOF
$listing
EOF

if [ "$failed" -gt 0 ]; then
    echo "viber-reconnect: closed $closed of Viber's connections; $failed could not be closed"
elif [ "$closed" -gt 0 ]; then
    echo "viber-reconnect: closed $closed of Viber's connections"
else
    echo "viber-reconnect: Viber has no open connections; nothing to do"
fi
exit 0
