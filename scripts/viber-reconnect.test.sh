#!/usr/bin/env bash
# Tests for viber-reconnect: which connections it closes, decided against a
# stub ss that serves a recorded listing and records every close, and a fake
# /proc whose exe links say which program each process runs.
#   bash scripts/viber-reconnect.test.sh
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/viber-reconnect.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/proc"
export PROC="$T/proc" CALLS="$T/calls" LISTING="$T/listing" VIBER_EXE=/opt/viber/Viber

# ss: a listing prints $LISTING (or fails when LIST_FAIL=1); ss -K records its
# filter and fails for a filter containing $KILL_FAIL.
cat > "$T/bin/ss" << 'EOF'
#!/bin/sh
case " $* " in
    *" -K "*)
        for a; do last=$a; done
        echo "$last" >> "$CALLS"
        [ -n "${KILL_FAIL:-}" ] && case $last in *"$KILL_FAIL"*) exit 1 ;; esac
        exit 0 ;;
esac
echo "$*" >> "$CALLS.list"
[ "${LIST_FAIL:-0}" = 1 ] && exit 1
cat "$LISTING"
EOF
# shellcheck disable=SC2016 # expands in the stub, not here
printf '#!/bin/sh\nexit "${NM_RC:-0}"\n' > "$T/bin/nm-online"
chmod +x "$T/bin/ss" "$T/bin/nm-online"
export PATH="$T/bin:$PATH"

proc() { mkdir -p "$PROC/$1"; ln -sfn "$2" "$PROC/$1/exe"; }
proc 100 /opt/viber/Viber
proc 200 /usr/lib/firefox-esr/firefox-esr
proc 300 /home/someone/bin/Viber          # named Viber, but not Viber
proc 400 /opt/viber/libexec/QtWebEngineProcess
proc 500 "/opt/viber/Viber (deleted)"    # Viber still running after a package upgrade
proc 600 "/opt/viber/Viber.bak (deleted)"

fails=0
check() {
    local desc=$1
    shift
    if "$@"; then
        printf 'ok    %s\n' "$desc"
    else
        printf 'FAIL  %s\n' "$desc"
        fails=$((fails + 1))
    fi
}
run() { : > "$CALLS"; : > "$CALLS.list"; OUT=$(sh "$SCRIPT" 2>&1); RC=$?; }
closed() { grep -qxF "$1" "$CALLS"; }
closes() { [ "$(wc -l < "$CALLS")" -eq "$1" ]; }

cat > "$LISTING" << 'EOF'
0      0      192.168.1.5:48192   203.0.113.7:443    users:(("Viber",pid=100,fd=80))
0      0      192.168.1.5:52434   203.0.113.9:443    users:(("Viber",pid=100,fd=86))
0      0      192.168.1.5:40000   198.51.100.1:443   users:(("firefox-esr",pid=200,fd=55))
0      0      192.168.1.5:40001   198.51.100.2:5242  users:(("Viber",pid=300,fd=3))
0      0      [2001:db8::5]:40002 [2001:db8::9]:443  users:(("Viber",pid=100,fd=90))
0      0      192.168.1.5:40003   198.51.100.3:443   users:(("Web Content",pid=200,fd=7),("Viber",pid=100,fd=91))
0      0      192.168.1.5:40004   198.51.100.4:443   users:(("QtWebEngineProc",pid=400,fd=12))
0      0      192.168.1.5:40005   198.51.100.5:443
0      0      192.168.1.5:40006   198.51.100.6:443   users:(("Viber",pid=500,fd=80))
0      0      192.168.1.5:40007   198.51.100.7:443   users:(("Viber",pid=600,fd=80))
EOF

run
check "exits 0" [ "$RC" -eq 0 ]
check "closes Viber's connection by its exact addresses" closed "src 192.168.1.5:48192 and dst 203.0.113.7:443"
check "and every other one it has" closed "src 192.168.1.5:52434 and dst 203.0.113.9:443"
check "IPv6 connections too" closed "src [2001:db8::5]:40002 and dst [2001:db8::9]:443"
check "a connection Viber shares with another process" closed "src 192.168.1.5:40003 and dst 198.51.100.3:443"
check "Viber still running after its package was upgraded" closed "src 192.168.1.5:40006 and dst 198.51.100.6:443"
check "and nothing else: not Firefox, not another program named Viber, not Viber's web helper, not an unowned one, not a deleted look-alike" closes 5
check "reports what it closed" grep -qx "viber-reconnect: closed 5 of Viber's connections" <<< "$OUT"
check "lists only established TCP connections, with their processes, as the parser expects" grep -qx -- "-tnpH state established" "$CALLS.list"

: > "$T/empty-listing"
LISTING="$T/empty-listing" run
check "no connections at all: exits 0" [ "$RC" -eq 0 ]
check "closes nothing" closes 0
check "and says there was nothing to do" grep -q "nothing to do" <<< "$OUT"

grep -v -e 'pid=100' -e 'pid=500' "$LISTING" > "$T/no-viber"
LISTING="$T/no-viber" run
check "Viber not running: closes nothing" closes 0
check "and exits 0" [ "$RC" -eq 0 ]

LIST_FAIL=1 run
check "ss cannot list: exits 0 rather than failing the unit" [ "$RC" -eq 0 ]
check "closes nothing" closes 0
check "and says so" grep -q "could not list connections" <<< "$OUT"

KILL_FAIL=52434 run
check "one close fails: exits 0" [ "$RC" -eq 0 ]
check "the rest are still closed" closes 5
check "and the failure is reported, not counted as closed" grep -qx "viber-reconnect: closed 4 of Viber's connections; 1 could not be closed" <<< "$OUT"

NM_RC=1 run
check "no network after the wait: still closes Viber's connections" closes 5
check "and says the network was not up" grep -q "no network connection" <<< "$OUT"

rm "$PROC/100/exe" "$PROC/500/exe"
run
check "Viber's process gone by the time it looks: closes nothing" closes 0

echo
if [ "$fails" -eq 0 ]; then echo "All tests passed."; else echo "$fails test(s) failed."; fi
[ "$fails" -eq 0 ]
