# shellcheck shell=bash
# rig.sh — helper a test rig sources so a plain error ends it at once and never
# looks like a hang. A rig runs `. rig.sh` and routes every wait through it.
#
#   rig_fail <msg>                 print "rig: FAIL: <msg>" to stderr, kill the rig's
#                                  child processes (the whole tree below it), exit 1.
#   rig_wait <pid|cmd> <timeout>   wait for a process. A pid must be a child of the
#                                  rig (its output file is $RIG_LOG, if set); any
#                                  other word is a command, run with bash -c and
#                                  logged. Returns 0 when it exits 0, its exit code
#                                  the moment it exits non-zero (printing the last
#                                  $RIG_TAIL, default 10, lines of its output), and
#                                  124 when <timeout> seconds pass (the process is
#                                  killed). It never waits on after a failure. While it
#                                  waits it calls rig_progress every $RIG_PROGRESS (60) s.
#   rig_progress <msg>             print "rig: HH:MM:SS +<n>s <msg>" to stderr (n = seconds
#                                  since the rig sourced this file). Every wait loop of a
#                                  rig calls it at least every 60 s, so the rig never goes
#                                  silent longer than a watchdog allows.
#   rig_silence_limit [po.toml]    print the silence limit a watchdog applies, in seconds:
#                                  `[rig] silence` of po.toml (default 400, file default
#                                  ./po.toml). Exit 1 with one line when it is under
#                                  2 x the progress interval (120 s); exit 2 on a bad manifest.

RIG_TAIL=${RIG_TAIL:-10}
RIG_PROGRESS=${RIG_PROGRESS:-60}
RIG_LIB=$(dirname "${BASH_SOURCE[0]}")
RIG_T0=$SECONDS

# rig_now / rig_sleep: the clock and the pause of every wait loop (a test swaps them for a fake clock).
rig_now() { printf '%s' "$SECONDS"; }
rig_sleep() { sleep 0.05; }

rig_progress() {
	printf 'rig: %s +%ss %s\n' "$(date +%H:%M:%S)" "$(($(rig_now) - RIG_T0))" "$*" >&2
}

rig_silence_limit() {
	local file=${1:-po.toml} v
	v=$(
		# shellcheck source=/dev/null
		. "$RIG_LIB/manifest.sh" &&
			po_manifest_load "$file" &&
			po_get rig.silence
	) || return 2
	[[ $v =~ ^[0-9]+$ ]] || {
		printf 'rig: [rig] silence must be an integer, got %s\n' "$v" >&2
		return 1
	}
	v=$((10#$v))
	if ((v < 2 * RIG_PROGRESS)); then
		printf 'rig: [rig] silence %s is under %s s (2 x the %s s progress interval)\n' "$v" "$((2 * RIG_PROGRESS))" "$RIG_PROGRESS" >&2
		return 1
	fi
	printf '%s\n' "$v"
}

# rig_descendants <pid>: every process below <pid>, children first.
rig_descendants() {
	local c
	for c in $(pgrep -P "$1" 2>/dev/null); do
		rig_descendants "$c"
		printf '%s\n' "$c"
	done
}

# rig_kill_children [pid]: kill everything below <pid> (default: this shell).
rig_kill_children() {
	local p
	for p in $(rig_descendants "${1:-$$}"); do
		kill -KILL "$p" 2>/dev/null || true
	done
}

rig_fail() {
	printf 'rig: FAIL: %s\n' "$*" >&2
	rig_kill_children "$$"
	exit 1
}

# rig_alive <pid>: running (a zombie that was not yet reaped is not).
rig_alive() {
	local st
	st=$(sed -E 's/^[^)]*\) (.).*/\1/' "/proc/$1/stat" 2>/dev/null) || return 1
	[[ -n $st && $st != Z ]]
}

rig_wait() {
	local what=${1:?rig_wait: a pid or a command} limit=${2:?rig_wait: a timeout in seconds}
	local pid log start last rc=0 own=0
	if [[ $what =~ ^[0-9]+$ ]]; then
		pid=$what
		log=${RIG_LOG:-}
	else
		log=$(mktemp) || rig_fail "rig_wait: no temp file"
		bash -c "$what" >"$log" 2>&1 &
		pid=$!
		own=1
	fi
	start=$(rig_now)
	last=$((start - RIG_PROGRESS))
	while rig_alive "$pid"; do
		if (($(rig_now) - last >= RIG_PROGRESS)); then
			rig_progress "waiting for $what ($(($(rig_now) - start))s of ${limit}s)"
			last=$(rig_now)
		fi
		if (($(rig_now) - start >= limit)); then
			rig_kill_children "$pid"
			kill -KILL "$pid" 2>/dev/null || true
			wait "$pid" 2>/dev/null || true
			printf 'rig: timeout after %ss waiting for %s\n' "$limit" "$what" >&2
			((own == 0)) || rm -f "$log"
			return 124
		fi
		rig_sleep
	done
	wait "$pid" 2>/dev/null || rc=$?
	if ((rc != 0)); then
		printf 'rig: %s exited %s\n' "$what" "$rc" >&2
		[[ -z $log || ! -f $log ]] || tail -n "$RIG_TAIL" "$log" >&2
	fi
	((own == 0)) || rm -f "$log"
	return "$rc"
}
