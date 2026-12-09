#!/bin/sh
# diag-hotplug.sh <files-folder>: does a RUNTIME hotplug of a second monitor hurt stock Weston (as on a normal Linux desktop)?
#
# Setup of the job: virtio-vga with max_outputs=2 and NO video=...e on the kernel line, so the second connector
# (card0-Virtual-2) is "disconnected" at boot. The test "plugs the monitor in" by forcing the connector on through sysfs
# (status = on) and "unplugs" it with status = off; the kernel then sends the normal DRM hotplug event (HOTPLUG=1) that
# Weston listens for. The udev events are recorded, so a plug that never reached Weston is visible.
#
# Cases (3 runs each, desktop and kiosk shell):
#   plain      stock weston, the second output is created and readied by the shell like on any desktop
#   delay3000  LD_PRELOAD=delay-ready.so: the first output ready at once, every later one (the hotplugged one) 3 s late
#   never      same, the hotplugged output is never ready (what agl-compositor does for a curtain-only output)
# Per run: start weston with one output, wait 8 s, plug (10 s), unplug (5 s), plug again (8 s); after each step record
# alive/ABORT, the outputs weston enabled and the assertion line.
#
# Flow, in the order it runs:
#   1. stop the image's weston, install the helper, start a udev monitor, print the connector states
#   2. the cases; per run one RESULT line plus the udev lines with HOTPLUG
#   3. summary per shell and case
# Information only: always exits 0 (LAVA runs the steps with set -e).
set +e
files=${1:?folder with usr/lib/delay-ready.so}
C=/sys/class/drm/card0-Virtual-2

# 1. session, helper, facts
systemctl stop weston.service weston.socket 2>/dev/null
systemctl reset-failed
cp "$files/usr/lib/delay-ready.so" /usr/lib/delay-ready.so || echo "WARNING: no helper"
mkdir -p /run/wtest && chmod 700 /run/wtest
echo "kernel: $(uname -r)"
echo "weston: $(weston --version 2>&1 | head -n 1)"
for c in /sys/class/drm/card*-*; do [ -e "$c/status" ] && echo "connector ${c##*/}: $(cat "$c/status") enabled=$(cat "$c/enabled" 2>/dev/null)"; done
[ -e "$C/status" ] || { echo "no $C: wrong setup"; exit 0; }
# The kernel sends no HOTPLUG=1 event for a connector forced through sysfs, and weston only reacts to HOTPLUG=1. So a udev rule
# adds that property to a "change" event of card0, and the test triggers such an event after every plug and unplug: for weston
# this is the event a real monitor would produce.
mkdir -p /etc/udev/rules.d
echo 'ACTION=="change", SUBSYSTEM=="drm", KERNEL=="card0", ENV{HOTPLUG}="1"' > /etc/udev/rules.d/99-hotplug-test.rules
udevadm control --reload
udevadm monitor --udev --subsystem-match=drm --property > /tmp/udev.out 2>&1 &
: > /tmp/hot.lines

# plugstate <on|off>: force the connector, send the change event, give udev a moment
plugstate() {
	echo "$1" > $C/status
	udevadm trigger --action=change --subsystem-match=drm --sysname-match=card0
	udevadm settle
}

# step <label>: record alive/ABORT of the weston started by run_one and the outputs enabled so far
alive() { if kill -0 "$pid" 2>/dev/null; then echo alive; else echo ABORT; fi; }
outs() { grep -h -o "Output '[^']*' enabled" /tmp/w.out | sed "s/Output '//; s/' enabled//" | sort -u | tr '\n' ','; }

# run_one <shell> <case> <delay or ""> <preload yes|no>
run_one() {
	shell=$1; case_=$2; delay=$3; pre=$4
	echo detect > $C/status; sleep 1
	: > /tmp/udev.out
	if [ "$pre" = yes ]; then
		env XDG_RUNTIME_DIR=/run/wtest LIBSEAT_BACKEND=builtin LD_PRELOAD=/usr/lib/delay-ready.so \
			${delay:+DELAY_MS=$delay} weston --backend=drm --shell="$shell" > /tmp/w.out 2>&1 &
	else
		env XDG_RUNTIME_DIR=/run/wtest LIBSEAT_BACKEND=builtin weston --backend=drm --shell="$shell" > /tmp/w.out 2>&1 &
	fi
	pid=$!
	sleep 8;  s0=$(alive); o0=$(outs)
	plugstate on;  sleep 10; st1=$(cat $C/status); s1=$(alive); o1=$(outs)
	plugstate off; sleep 5;  st2=$(cat $C/status);  s2=$(alive)
	plugstate on;  sleep 8;  st3=$(cat $C/status);  s3=$(alive); o3=$(outs)
	kill "$pid" 2>/dev/null; sleep 2; kill -9 "$pid" 2>/dev/null; sleep 1
	ass=$(grep -h -o 'kms.c:[0-9]*: atomic_flip_handler: Assertion[^'"'"']*' /tmp/w.out | head -n 1)
	hp=$(grep -c 'HOTPLUG=1' /tmp/udev.out)
	echo "RESULT $shell $case_ start=${s0} (${o0}) plug=${s1} (${o1}) unplug=${s2} replug=${s3} (${o3}) hotplug-events=$hp connector: ${st1}/${st2}/${st3} $ass"
	echo "RESULT $shell $case_ $( [ "$s0$s1$s2$s3" = alivealivealivealive ] && echo alive || echo ABORT )" >> /tmp/hot.lines
	if echo "$s0$s1$s2$s3" | grep -q ABORT && [ -z "$ass" ] && [ ! -e /tmp/shown ]; then
		touch /tmp/shown
		echo "----- weston output (last 25 lines) of an abort without the assertion -----"
		tail -n 25 /tmp/w.out | cut -c1-200
		echo "-----"
	fi
}

# 2. the cases
for sh_ in desktop kiosk; do
	for _ in 1 2 3; do run_one "$sh_" plain "" no; done
	for _ in 1 2 3; do run_one "$sh_" delay3000 "" yes; done
	for _ in 1 2 3; do run_one "$sh_" never -1 yes; done
done
echo detect > $C/status

# 3. summary
echo "----- summary of the hotplug test -----"
awk '/^RESULT/ { k = $2 " " $3; n[k]++; if ($4 == "ABORT") a[k]++ } END { for (k in n) print k ": " a[k] + 0 "/" n[k] " aborted" }' /tmp/hot.lines | sort
echo "----- end of hotplug test -----"
