# shellcheck shell=bash
# covers: lib/po/stamp.sh lib/po/manifest.sh README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# tests/test-stamp-lock.sh: sourced by tests/run.sh (it uses ok, bad, make_repo,
# stamp_manifest, jfield, $PO and $TMP); never run on its own.
# v0.239: one `po stamp` per host and user runs its gate at a time. A second one
# waits on a flock and names the holder. Every case uses a lock file of its own
# under $TMP (PO_STAMP_LOCK), a throwaway repo and gates that only sleep.
SL=$TMP/stamp-lock
export PO_STAMP_LOCK=$TMP/sl.lock
unset PO_STAMP_LOCK_HELD PO_DISPLAY_LOCK_HELD
make_repo "$SL"
cp "$S/fake-test.sh" "$SL/fake-test.sh"
git -C "$SL" add fake-test.sh && git -C "$SL" commit -qm fake
git -C "$SL" worktree add -q "$SL/.wt/item-v1.0.3" -b item-v1.0.3
SLW=$SL/.wt/item-v1.0.3
printf 'a\n' >"$SLW/new.txt"
git -C "$SLW" add new.txt && git -C "$SLW" commit -qm "v1.0.3: Third"
SLEV=$SL/.git/po-events.jsonl
# sl_manifest <file> [extra toml]: a gate whose test leg sleeps SL_SLEEP seconds.
sl_manifest() {
	stamp_manifest "test=${SL_LEG:-sleep ${SL_SLEEP:-2}}; sh ./fake-test.sh"
	{ cat "$TMP/s.toml"; printf '%s' "${2:-}"; } >"$1"
}
# sl_held: true while a stamp holds the lock (it cannot be taken without waiting).
sl_held() { ! flock -n "$PO_STAMP_LOCK" true 2>/dev/null; }
# sl_wait_held: wait up to 10 s for a holder's line in the lock file (sl_reset removed
# it; a stamp writes it once it holds the lock). v0.262: never probed with flock: a
# probe holds the lock for an instant, and a stamp starting then queues behind it.
sl_wait_held() { wait_for 100 test -s "$PO_STAMP_LOCK"; }
sl_reset() { rm -f "$SLW"/gate-*.txt "$PO_STAMP_LOCK" "$SLEV" "$SL/release"; }
sl_stamp() { "$PO" -C "$SLW" --manifest "$1" stamp; }
# v0.262: a holder's gate runs until the case writes $SL/release; a second stamp is
# waited for by its queued line, never by a sleep.
SL_LEG="sh $HOLD $SL/release" sl_manifest "$SL/hold.toml"
sl_release() { : >"$SL/release"; }
sl_queued() { grep -q 'queued behind' "$1"; }

sl_reset
sl_manifest "$SL/m.toml"
out=$(sl_stamp "$SL/m.toml" 2>"$SL/err")
lone_rc=$?
holder=$(<"$PO_STAMP_LOCK")
if ((lone_rc == 0)) && ! sl_held && [[ $holder =~ ^[0-9]+\ stamp-lock\ 1\.0\.3\ [0-9]+$ ]] && ! grep -q 'queued' "$SL/err"; then
	ok "stamp lock: a lone stamp takes and releases the lock"
else
	bad "stamp lock: a lone stamp takes and releases the lock" "holder '$holder'; $(<"$SL/err")"
fi
lone_block=$out

# The holder is released 4 s after the second stamp queued: that wait is what is measured.
sl_reset
SL_SLEEP=1 sl_manifest "$SL/m1.toml"
sl_stamp "$SL/hold.toml" >"$SL/a.out" 2>"$SL/a.err" &
pa=$!
sl_wait_held
t0=$(date +%s)
sl_stamp "$SL/m1.toml" >"$SL/b.out" 2>"$SL/b.err" &
pb=$!
wait_for 300 sl_queued "$SL/b.err"
sleep 4
sl_release
wait "$pa"
ra=$?
wait "$pb"
rb=$?
total=$(($(date +%s) - t0))
if ((ra == 0 && rb == 0)) &&
	grep -qE '^po stamp: queued behind stamp-lock 1\.0\.3 \(pid [0-9]+, running [0-9]+ s\)$' "$SL/b.err" &&
	! grep -q 'queued' "$SL/a.err"; then
	ok "stamp lock: the second stamp prints queued behind and waits"
else
	bad "stamp lock: the second stamp prints queued behind and waits (exit $ra/$rb)" "$(<"$SL/a.err")"$'\n---\n'"$(<"$SL/b.err")"
fi
# The second ran after the first: its legs are timed from the lock, not from its start.
# Timed from its start, its run would last at least the queued seconds (4 or more); from
# the lock, it lasts its 1 s leg and the stamp's own work.
evb=$(tail -1 "$SLEV")
secs=$(jfield "$evb" seconds)
legsecs=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["legs"][-1]["seconds"])' "$evb")
queued=$(sed -n 's/^queued \([0-9]*\)s$/\1/p' "$SL/b.out")
if [[ $queued =~ ^[0-9]+$ ]] && ((queued >= 4 && legsecs >= 1 && secs < queued && secs <= total - queued + 1)) &&
	[[ $(jfield "$(tail -2 "$SLEV" | head -1)" result) == pass && $(jfield "$evb" result) == pass ]]; then
	ok "stamp lock: the second runs after the first ends and its legs time from then"
else
	bad "stamp lock: the second runs after the first ends and its legs time from then (queued '$queued', leg ${legsecs}s, run ${secs}s, total ${total}s)" "$evb"
fi
if grep -qE '^queued [1-9][0-9]*s$' "$SL/b.out" && ! grep -q '^queued' "$SL/a.out" && ! grep -q '^queued' <<<"$lone_block"; then
	ok "stamp lock: queued seconds appear in the block only when waited"
else
	bad "stamp lock: queued seconds appear in the block only when waited" "a: $(<"$SL/a.out")"$'\n--- b\n'"$(<"$SL/b.out")"
fi

# A holder killed with SIGKILL, its gate child still running, frees the lock.
sl_reset
SL_SLEEP=3137.$SUITE_ID sl_manifest "$SL/k.toml"
sl_stamp "$SL/k.toml" >/dev/null 2>&1 &
pk=$!
sl_wait_held
hp=$(cut -d' ' -f1 "$PO_STAMP_LOCK")
kill -9 "$hp" 2>/dev/null
wait "$pk" 2>/dev/null
sl_manifest "$SL/m.toml"
t0=$(date +%s)
out=$(timeout 20 "$PO" -C "$SLW" --manifest "$SL/m.toml" stamp 2>"$SL/k.err")
rc=$?
pkill -f "sleep 3137.$SUITE_ID" 2>/dev/null
if ((rc == 0)) && (($(date +%s) - t0 < 10)) && ! grep -q 'queued' "$SL/k.err"; then
	ok "stamp lock: a killed holder frees the lock"
else
	bad "stamp lock: a killed holder frees the lock (exit $rc)" "$(<"$SL/k.err")"
fi

# The wait has a limit: exit 75, no gate file.
sl_reset
sl_manifest "$SL/w.toml" $'[stamp]\nlock_wait_secs = 1\n'
sl_stamp "$SL/hold.toml" >/dev/null 2>&1 &
pa=$!
sl_wait_held
sl_stamp "$SL/w.toml" >"$SL/w.out" 2>"$SL/w.err"
rw=$?
n_at_timeout=$(find "$SLW" -maxdepth 1 -name 'gate-*.txt' | wc -l)
sl_release
wait "$pa"
n_end=$(find "$SLW" -maxdepth 1 -name 'gate-*.txt' | wc -l)
if ((rw == 75 && n_at_timeout == 0 && n_end == 1)) && grep -qE '^po stamp: lock busy for [0-9]+ s, giving up$' "$SL/w.err" && [[ ! -s $SL/w.out ]]; then
	ok "stamp lock: lock_wait_secs timeout exits 75 and writes no gate file"
else
	bad "stamp lock: lock_wait_secs timeout exits 75 and writes no gate file (exit $rw, gate files $n_at_timeout/$n_end)" "$(<"$SL/w.err")"
fi

# PO_STAMP_LOCK_HELD=1 skips the lock: it runs while another stamp holds it.
sl_reset
sl_stamp "$SL/hold.toml" >/dev/null 2>&1 &
pa=$!
sl_wait_held
SL_SLEEP=0 sl_manifest "$SL/h.toml"
PO_STAMP_LOCK_HELD=1 sl_stamp "$SL/h.toml" >"$SL/h.out" 2>"$SL/h.err"
rh=$?
still=0
kill -0 "$pa" 2>/dev/null && still=1
sl_release
wait "$pa"
if ((rh == 0 && still == 1)) && ! grep -q 'queued' "$SL/h.err" "$SL/h.out"; then
	ok "stamp lock: PO_STAMP_LOCK_HELD skips it"
else
	bad "stamp lock: PO_STAMP_LOCK_HELD skips it (exit $rh, holder still running: $still)" "$(<"$SL/h.err")"
fi
rm -f "$PO_STAMP_LOCK"

# v0.240: the default lock path is one the stamp can open; a lock it cannot open
# warns and the stamp goes on. Each case drops PO_STAMP_LOCK to test the default.
sl_default() { env -u PO_STAMP_LOCK "$@" "$PO" -C "$SLW" --manifest "$SL/m.toml" stamp; }
SL_SLEEP=0 sl_manifest "$SL/m.toml"
SLT=$TMP/sl-tmpdir
SLX=$TMP/sl-xdg-ro
mkdir -p "$SLT" "$SLX"
chmod 555 "$SLX"

sl_reset
if [[ -w $SLX ]]; then
	# root writes a mode-555 directory: the fallback cannot be shown here.
	ok "SKIPPED: stamp lock: an unwritable XDG_RUNTIME_DIR falls back to TMPDIR (a mode-555 directory is writable to uid $(id -u))"
else
	out=$(sl_default XDG_RUNTIME_DIR="$SLX" TMPDIR="$SLT" 2>"$SL/x.err")
	rc=$?
	gates=$(find "$SLW" -maxdepth 1 -name 'gate-*.txt' | wc -l)
	if ((rc == 0 && gates == 1)) && [[ -e $SLT/po-stamp.lock && ! -e $SLX/po-stamp.lock ]] &&
		! grep -q 'cannot open' "$SL/x.err" && ! grep -q '^queued' <<<"$out"; then
		ok "stamp lock: an unwritable XDG_RUNTIME_DIR falls back to TMPDIR"
	else
		bad "stamp lock: an unwritable XDG_RUNTIME_DIR falls back to TMPDIR (exit $rc, gate files $gates)" "$(<"$SL/x.err")"
	fi
fi

SLW2=$TMP/sl-xdg-rw
mkdir -p "$SLW2"
sl_reset
rm -f "$SLT/po-stamp.lock"
out=$(sl_default XDG_RUNTIME_DIR="$SLW2" TMPDIR="$SLT" 2>"$SL/y.err")
rc=$?
if ((rc == 0)) && [[ -e $SLW2/po-stamp.lock && ! -e $SLT/po-stamp.lock ]]; then
	ok "stamp lock: a writable XDG_RUNTIME_DIR is still used"
else
	bad "stamp lock: a writable XDG_RUNTIME_DIR is still used (exit $rc)" "$(<"$SL/y.err")"
fi

sl_reset
out=$(env PO_STAMP_LOCK=/proc/x/lock "$PO" -C "$SLW" --manifest "$SL/m.toml" stamp 2>"$SL/z.err")
rc=$?
gates=$(find "$SLW" -maxdepth 1 -name 'gate-*.txt' | wc -l)
if ((rc == 0 && gates == 1)) && grep -qxF 'po stamp: cannot open the stamp lock /proc/x/lock; stamps are not serialised' "$SL/z.err" &&
	! grep -q '^queued' <<<"$out"; then
	ok "stamp lock: an unopenable lock warns and the stamp still runs"
else
	bad "stamp lock: an unopenable lock warns and the stamp still runs (exit $rc, gate files $gates)" "$(<"$SL/z.err")"
fi
chmod 755 "$SLX"
