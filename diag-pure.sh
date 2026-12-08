#!/bin/sh
# diag-pure.sh <files-folder>: verify the libweston DRM backend assertion on a PURE oe-core image (core-image-weston,
# Weston as built by oe-core, no AGL layer), and find out which condition is needed for it.
#
#   <files-folder>/usr/lib/delay-ready.so   the helper (LD_PRELOAD), built against the Weston of this image
#
# Cases, each run 3 times for 15 s with the image's own weston (no weston.ini, run as root on the free VT):
#   plain      weston --backend=drm                         control: what a Weston developer runs without the helper
#   delay3000  LD_PRELOAD=delay-ready.so (second output 3 s late)
#   never      LD_PRELOAD=delay-ready.so DELAY_MS=-1 (second output never ready)
# for the shells desktop and kiosk. Before the cases the script prints how many DRM connectors are connected
# (the second head only counts when the guest forces it on), so the same script serves a one-head and a two-head job.
#
# Flow, in the order it runs:
#   1. stop the image's own weston, install the helper, print versions and connector states
#   2. run the cases; per run print "RESULT <shell> <case> alive|ABORT <assertion line>" and the outputs weston enabled
#   3. summary per shell and case
# Information only: always exits 0 (LAVA runs the steps with set -e).
set +e
files=${1:?folder with usr/lib/delay-ready.so}

# 1. session, helper, facts
systemctl stop weston.service weston.socket 2>/dev/null
systemctl reset-failed
cp "$files/usr/lib/delay-ready.so" /usr/lib/delay-ready.so || echo "WARNING: no helper"
mkdir -p /run/wtest && chmod 700 /run/wtest
echo "kernel: $(uname -r)"
echo "weston: $(weston --version 2>&1 | head -n 1)"
echo "libweston: $(find /usr/lib -maxdepth 1 -name 'libweston-*' | tr '\n' ' ')"
connected=0
for c in /sys/class/drm/card*-*; do
	[ -e "$c/status" ] || continue
	st=$(cat "$c/status")
	echo "connector ${c##*/}: $st, enabled=$(cat "$c/enabled" 2>/dev/null)"
	[ "$st" = connected ] && connected=$((connected + 1))
done
echo "CONNECTED-HEADS $connected"
: > /tmp/pure.lines

# run_one <shell> <case> <delay or "none"> <preload yes|no>: one start of weston
run_one() {
	shell=$1; case_=$2; delay=$3; pre=$4
	if [ "$pre" = yes ]; then
		env XDG_RUNTIME_DIR=/run/wtest LIBSEAT_BACKEND=builtin LD_PRELOAD=/usr/lib/delay-ready.so \
			${delay:+DELAY_MS=$delay} weston --backend=drm --shell="$shell" > /tmp/w.out 2>&1 &
	else
		env XDG_RUNTIME_DIR=/run/wtest LIBSEAT_BACKEND=builtin weston --backend=drm --shell="$shell" > /tmp/w.out 2>&1 &
	fi
	pid=$!
	sleep 15
	if kill -0 "$pid" 2>/dev/null; then res=alive; else res=ABORT; fi
	kill "$pid" 2>/dev/null; sleep 2; kill -9 "$pid" 2>/dev/null; sleep 1
	ass=$(grep -h -o 'kms.c:[0-9]*: atomic_flip_handler: Assertion[^'"'"']*' /tmp/w.out | head -n 1)
	outs=$(grep -h -o "Output '[^']*' enabled" /tmp/w.out | sed "s/Output '//; s/' enabled//" | tr '\n' ',')
	echo "RESULT $shell $case_ $res $ass | outputs: $outs"
	echo "RESULT $shell $case_ $res" >> /tmp/pure.lines
	# an abort without the known assertion is something else: show the end of the output once
	if [ "$res" = ABORT ] && [ -z "$ass" ] && [ ! -e /tmp/shown ]; then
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

# 3. summary
echo "----- summary (heads connected: $connected) -----"
awk '/^RESULT/ { k = $2 " " $3; n[k]++; if ($4 == "ABORT") a[k]++ } END { for (k in n) print k ": " a[k] + 0 "/" n[k] " aborted" }' /tmp/pure.lines | sort
echo "----- end of pure oe-core test -----"
