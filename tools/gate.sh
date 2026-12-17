#!/bin/sh
# The whole gate, as fast as it goes: the host tests once, both
# architectures' drills side by side, the msh tools' tests, the Pi's
# image. `zig build check` then `zig build -Darch=x86_64 check` ran the
# host tests twice (forty seconds each) and the drills one port after
# the other: eight minutes, and three and a half this way.
#
#   tools/gate.sh            # prints a summary; logs in zig-out/gate/
#
# The x86_64 drills run in a lane of their own (zig-out/soak/lane1,
# where its failure logs are) with ports of their own. Each lane is
# given forty minutes, four times what it takes: a runner asleep on a
# halted guest once held the gate for five hours.
cd "$(dirname "$0")/.." || exit 2
out=zig-out/gate
mkdir -p "$out"
t0=$(date +%s)
# How many drills at once, a port: half the cores idle now, 3 to 8,
# read here and handed to both runs. The runner reads the load itself
# when it is not told, but by the time it starts the gate's own two
# builds have every core busy: nine gates on a quiet machine (load 0.6)
# ran three at a time (2026-12-17).
jobs=$(awk -v n="$(nproc 2>/dev/null || echo 4)" '{ l = ($1 > $2) ? $1 : $2; j = int((n - l) / 2); if (j < 3) j = 3; if (j > 8) j = 8; print j }' /proc/loadavg 2>/dev/null || echo 3)
(timeout 2400 zig build check -Djobs="$jobs" > "$out/aarch64.log" 2>&1; echo $? > "$out/aarch64.rc") &
(timeout 2400 zig build -Darch=x86_64 check -Dlane=1 -Dhost-tests=false -Djobs="$jobs" > "$out/x86_64.log" 2>&1; echo $? > "$out/x86_64.rc") &
wait
zig build fmt-test lint-test ls-test > "$out/msh.log" 2>&1; echo $? > "$out/msh.rc"
zig build -Dboard=rpi5 rpi5-boot > "$out/rpi5.log" 2>&1; echo $? > "$out/rpi5.rc"
bad=0
for part in aarch64 x86_64 msh rpi5; do
    rc=$(cat "$out/$part.rc")
    line=$(grep -E '^check:' "$out/$part.log" | tail -1)
    echo "$part: ${line:-exit $rc}"
    if [ "$rc" != 0 ]; then
        bad=1
        grep -E '^\[FAIL\]|KERNEL PANIC|^lane|error:' "$out/$part.log" | cut -c1-240 | head -12
    fi
done
echo "gate: $(($(date +%s) - t0))s"
exit $bad
