# shellcheck shell=bash
# shellcheck disable=SC2015 # ok/bad always return 0, so "A && ok || bad" is a true if/else here
# covers: lib/po/status.sh lib/po/stamp.sh lib/po/events.sh bin/po README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# test-status-stamp.sh: sourced by tests/run.sh, after the sections of tests/run.sh before it; it uses ok, bad, make_repo, stamp_manifest and ago from tests/lib.sh; $S, the stamp section's fixture repo, and $PO.
# Never run on its own.
# ---- v0.248: a running stamp in po status ----------------------------------
# po stamp names the leg it is in, in po-stamp-progress/<item> in the common
# git dir, as "<pid> <item> <leg> <leg start epoch> <stamp start epoch>"; po
# status prints it under the item while that pid lives, and the slowest leg of
# the item's newest stamp event. The legs here read the file themselves, so
# nothing sleeps but the SIGTERM case; the times come from the still clock.
# Since v0.251 the pid must also have started no later than the file's stamp
# start, so a hand-written file takes its stamp start from the real clock and
# the still clock is set ahead of it.
PG=$TMP/progress
make_repo "$PG"
printf '## v1.0.5 — Fifth — DOING\n' >>"$PG/docs/backlog/v1.md"
cp "$S/fake-test.sh" "$PG/fake-test.sh"
git -C "$PG" add -A && git -C "$PG" commit -qm "v1.0.5 DOING, fake"
git -C "$PG" worktree add -q "$PG/.wt/item-v1.0.3" -b item-v1.0.3
PGW=$PG/.wt/item-v1.0.3
printf 'a\n' >"$PGW/new.txt"
git -C "$PGW" add new.txt && git -C "$PGW" commit -qm "v1.0.3: Third"
PGF=$PG/.git/po-stamp-progress/1.0.3
PGEV=$PG/.git/po-events.jsonl
PGS=$TMP/pg-seen
PGM=$TMP/pg.toml
mkdir -p "$PGS"
pg_status() { PATH="$TMP/tclock-bin:$PATH" "$PO" -C "$PG" --manifest "$PGM" status "$@" 2>&1; }
# pg_write <pid> <leg seconds ago> <stamp seconds ago>: a progress file by hand.
# The stamp starts now by the real clock (a pid alive now started before it)
# and the still clock is set <stamp seconds ago> past it, so both times are exact.
pg_write() {
	local now
	now=$(date +%s)
	mkdir -p "${PGF%/*}"
	printf '%s 1.0.3 test %s %s\n' "$1" $((now + $3 - $2)) "$now" >"$PGF"
	echo $((now + $3)) >"$TMP/tclock-now"
}
PG_TIME='[0-9]+m[0-9]{2}s'

# Every leg, the prepare line and the count command save the file as they see it.
PREPARE="[\"cat $PGF >$PGS/prepare\"]" COUNT_CMD="cat $PGF >$PGS/count; sh ./fake-test.sh 2>&1" \
	stamp_manifest "lint=cat $PGF >$PGS/lint" "test=cat $PGF >$PGS/test; $PO -C $PG --manifest $PGM status >$PGS/status 2>&1; sh ./fake-test.sh"
cp "$TMP/s.toml" "$PGM"
"$PO" -C "$PGW" --manifest "$PGM" stamp >/dev/null 2>"$TMP/pg.err" &
pgp=$!
wait "$pgp"
rc=$?
pg_ok=1 pg_start=''
for leg in prepare lint test count; do
	p='' i='' l='' ls='' ss=''
	read -r p i l ls ss <"$PGS/$leg" 2>/dev/null || true
	[[ $p == "$pgp" && $i == 1.0.3 && $l == "$leg" && $ls =~ ^[0-9]+$ && $ss =~ ^[0-9]+$ ]] &&
		((ls >= ss)) && [[ ${pg_start:=$ss} == "$ss" ]] || pg_ok=0
done
if ((rc == 0 && pg_ok == 1)) && [[ ! -e $PGF && -z $(ls -A "${PGF%/*}" 2>/dev/null) ]]; then
	ok "v0.248 stamp: the progress file names the leg and is gone after a pass"
else
	bad "v0.248 stamp: the progress file names the leg and is gone after a pass (exit $rc, stamp pid $pgp)" "$(head "$PGS"/prepare "$PGS"/lint "$PGS"/test "$PGS"/count 2>&1; ls -A "${PGF%/*}" 2>&1; cat "$TMP/pg.err")"
fi
pg_after=$("$PO" -C "$PG" --manifest "$PGM" status 2>&1)
pg_real=$(<"$PGS/status")

rm -f "$PGW"/gate-*.txt "$PGS"/*
stamp_manifest "test=cat $PGF >$PGS/fail; false"
"$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>&1
rc_fail=$?
gone_fail=0
[[ -s $PGS/fail && ! -e $PGF ]] && gone_fail=1
stamp_manifest "test=cat $PGF >$PGS/term; sleep 3148.$SUITE_ID"
"$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>&1 &
pgp=$!
for _ in $(seq 1 100); do
	[[ -s $PGS/term ]] && break
	sleep 0.1
done
there=0
[[ -s $PGF ]] && there=1
kill -TERM "$pgp" 2>/dev/null
wait "$pgp" 2>/dev/null
rc_term=$?
pkill -f "sleep 3148.$SUITE_ID" 2>/dev/null
if ((rc_fail == 4 && gone_fail == 1 && there == 1 && rc_term == 143)) && [[ ! -e $PGF && -z $(ls -A "${PGF%/*}" 2>/dev/null) ]]; then
	ok "v0.248 stamp: the progress file is gone after a failed leg and after SIGTERM"
else
	bad "v0.248 stamp: the progress file is gone after a failed leg and after SIGTERM (fail: exit $rc_fail, gone $gone_fail; term: there $there, exit $rc_term)" "$(ls -A "${PGF%/*}" 2>&1)"
fi
rm -f "$PGW"/gate-*.txt "$PGEV"

# A live pid (this runner's): the line sits under the item's worktree line.
pg_write "$$" 75 200
out=$(pg_status)
rc=$?
if ((rc == 0)) && [[ $(grep -A3 '^  v1\.0\.3 ' <<<"$out" | tail -n 1) == '          stamp running: leg test 1m15s, total 3m20s' ]] &&
	[[ $(grep -c 'stamp running' <<<"$out") == 1 ]] &&
	grep -qE "^          stamp running: leg test $PG_TIME, total $PG_TIME\$" <<<"$pg_real"; then
	ok "v0.248 status: a running stamp prints leg and times"
else
	bad "v0.248 status: a running stamp prints leg and times (exit $rc)" "$out"$'\n--- from inside a running stamp\n'"$pg_real"
fi
out=$(pg_status --json)
want='[{"item":"1.0.3","idle_hours":0,"needs_rebase":false,"stamp":{"leg":"test","leg_seconds":75,"total_seconds":200}},{"item":"1.0.5","idle_hours":null,"needs_rebase":false}]'
[[ $out == "$want" ]] && ok "v0.248 status --json: stamp object only for the running item" ||
	bad "v0.248 status --json: stamp object only for the running item" "$out"$'\n--- want\n'"$want"

# A pid that ended, and a file that is not a progress line: no line, and status removes nothing.
sleep 0 &
pg_dead=$!
wait "$pg_dead"
pg_write "$pg_dead" 75 200
out=$(pg_status)
rc=$?
json=$(pg_status --json)
kept=0
[[ -s $PGF ]] && kept=1
printf 'not a progress line\n' >"$PGF"
out2=$(pg_status)
rc2=$?
if ((rc == 0 && rc2 == 0 && kept == 1)) && [[ $out$out2 != *'stamp running'* && $json != *'"stamp"'* && -s $PGF ]]; then
	ok "v0.248 status: a dead pid's progress file is ignored"
else
	bad "v0.248 status: a dead pid's progress file is ignored (exit $rc/$rc2, kept $kept)" "$out"$'\n'"$json"$'\n'"$out2"
fi
rm -f "$PGF"

# The newest stamp event of the item in this project, pass or fail; a leg not reached is not the slowest.
pg_t=$(date -u +%Y-%m-%dT%H:%M:%SZ)
pg_event() { # <kind> <item> <project> <result> <legs json> <rest, from the comma after legs>
	printf '{"time":"%s","kind":"%s","item":"%s","project":"%s","result":"%s","agent":"x","legs":[%s]%s}\n' "$pg_t" "$@" >>"$PGEV"
}
pg_event stamp 1.0.3 progress pass '{"name":"lint","result":"pass","seconds":400},{"name":"test","result":"pass","seconds":599}' ',"seconds":999,"tests":5,"detail":""'
pg_event stamp 1.0.3 progress pass '{"name":"lint","result":"pass","seconds":12},{"name":"test","result":"pass","seconds":190},{"name":"fmt","result":"pass","seconds":50}' ',"seconds":252,"tests":5,"tier":"fast","load1":0.52,"detail":""'
pg_event stamp 1.0.3 other pass '{"name":"lint","result":"pass","seconds":1}' ',"seconds":1,"tests":5,"detail":""'
pg_event stamp 1.0.5 progress fail '{"name":"lint","result":"pass","seconds":3},{"name":"test","result":"fail","seconds":61,"tail":"boom"},{"name":"fmt","result":"skip","seconds":0}' ',"seconds":64,"detail":"gate leg","log":null'
pg_event open 1.0.3 progress pass '' ',"detail":""'
out=$(pg_status)
rc=$?
json=$(pg_status --json)
if ((rc == 0)) && [[ $(grep -A3 '^  v1\.0\.3 ' <<<"$out" | tail -n 1) == '          last stamp: 4m12s (slowest leg test 3m10s)' ]] &&
	[[ $(grep -A3 '^  v1\.0\.5 ' <<<"$out" | tail -n 1) == '          last stamp: 1m04s (slowest leg test 1m01s)' ]] &&
	[[ $(grep -c 'last stamp:' <<<"$out") == 2 ]] &&
	[[ $json == *'"item":"1.0.3","idle_hours":0,"needs_rebase":false,"last_stamp":{"seconds":252,"leg":"test","leg_seconds":190}}'* ]] &&
	grep -qE "^          last stamp: $PG_TIME \(slowest leg (prepare|lint|test) $PG_TIME\)\$" <<<"$pg_after"; then
	ok "v0.248 status: last stamp shows the slowest leg"
else
	bad "v0.248 status: last stamp shows the slowest leg (exit $rc)" "$out"$'\n'"$json"$'\n--- after a real stamp\n'"$pg_after"
fi
# A running stamp and a finished one: both lines, running first.
pg_write "$$" 5 9
out=$(pg_status)
[[ $(grep -A4 '^  v1\.0\.3 ' <<<"$out" | tail -n 2) == '          stamp running: leg test 0m05s, total 0m09s'$'\n''          last stamp: 4m12s (slowest leg test 3m10s)' ]] &&
	ok "v0.248 status: a running stamp sits above the last stamp" || bad "v0.248 status: a running stamp sits above the last stamp" "$out"
rm -f "$PGF"

# An older event (no seconds anywhere) as the item's newest stamp: no line for it, never a 0; no log, no line.
pg_event stamp 1.0.3 progress pass '{"name":"lint","result":"pass"}' ',"detail":""'
out=$(pg_status)
rc=$?
json=$(pg_status --json)
rm -f "$PGEV"
out2=$(pg_status)
if ((rc == 0)) && [[ $(grep 'last stamp:' <<<"$out") == '          last stamp: 1m04s (slowest leg test 1m01s)' ]] &&
	[[ $json == '[{"item":"1.0.3","idle_hours":0,"needs_rebase":false},{"item":"1.0.5","idle_hours":null,"needs_rebase":false,"last_stamp":{"seconds":64,"leg":"test","leg_seconds":61}}]' ]] &&
	[[ $out2 != *'last stamp'* ]]; then
	ok "v0.248 status: an event without leg seconds prints no last-stamp line"
else
	bad "v0.248 status: an event without leg seconds prints no last-stamp line (exit $rc)" "$out"$'\n'"$json"$'\n--- no events file\n'"$out2"
fi

# ---- v0.251: a stale progress file ------------------------------------------
# A progress file counts only while the process it names started no later than
# the file's stamp start plus 2 s: a later start is another process that got a
# killed stamp's pid. The item's next stamp, once it holds the lock, removes a
# file whose process is dead or reused. The real clock here: a process's start
# cannot be set by hand.
pg_real_status() { "$PO" -C "$PG" --manifest "$PGM" status "$@" 2>&1; }
pg_before=$(date +%s)
sleep 3151 &
pg_live=$!
pg_born=$(date +%s)
mkdir -p "${PGF%/*}"
PG_RUN="^          stamp running: leg test $PG_TIME, total $PG_TIME\$"
PG_RUN_JSON='"item":"1\.0\.3","idle_hours":0,"needs_rebase":false,"stamp":\{"leg":"test","leg_seconds":[0-9]+,"total_seconds":[0-9]+\}\}'

# The stamp started 10 s before the process that has its pid was born.
printf '%s 1.0.3 test %s %s\n' "$pg_live" $((pg_before - 10)) $((pg_before - 10)) >"$PGF"
out=$(pg_real_status)
rc=$?
json=$(pg_real_status --json)
if ((rc == 0)) && kill -0 "$pg_live" 2>/dev/null && [[ $out != *'stamp running'* && $json != *'"stamp"'* && -s $PGF ]]; then
	ok "v0.251 status: a progress file whose pid was reused is ignored"
else
	bad "v0.251 status: a progress file whose pid was reused is ignored (exit $rc)" "$out"$'\n'"$json"$'\n'"$(cat "$PGF" 2>&1)"
fi

# The same pid with a stamp start after its birth, and one a second before it
# (inside the slack); a real stamp's own pid was read from inside its test leg.
printf '%s 1.0.3 test %s %s\n' "$pg_live" "$pg_born" "$pg_born" >"$PGF"
out=$(pg_real_status)
rc=$?
json=$(pg_real_status --json)
printf '%s 1.0.3 test %s %s\n' "$pg_live" "$pg_born" $((pg_born - 1)) >"$PGF"
out2=$(pg_real_status)
if ((rc == 0)) && [[ $(grep -c 'stamp running' <<<"$out") == 1 && $(grep -c 'stamp running' <<<"$out2") == 1 ]] &&
	grep -qE "$PG_RUN" <<<"$out" && grep -qE "$PG_RUN" <<<"$out2" && [[ $json =~ $PG_RUN_JSON ]] &&
	grep -qE "$PG_RUN" <<<"$pg_real"; then
	ok "v0.251 status: a live stamp with its own pid is still shown"
else
	bad "v0.251 status: a live stamp with its own pid is still shown (exit $rc)" "$out"$'\n'"$json"$'\n--- a second inside the slack\n'"$out2"$'\n--- from inside a running stamp\n'"$pg_real"
fi

# The item's next stamp finds a dead stamp's file, a reused pid's file, and the
# file of another item. It removes the item's as soon as it holds the lock: a
# stamp that queued and is then refused (its item was landed) never reaches a
# leg, and the file is gone all the same.
PGO=${PGF%/*}/1.0.5
PGL=$TMP/pg.lock
sleep 0 &
pg_dead=$!
wait "$pg_dead"
pg_dead_file() { printf '%s 1.0.3 test %s %s\n' "$pg_dead" "$pg_before" "$pg_before" >"$PGF"; }
printf '%s 1.0.5 test %s %s\n' "$pg_dead" "$pg_before" "$pg_before" >"$PGO"
cp "$PGO" "$TMP/pg-other"
stamp_manifest "test=cat $PGF >$PGS/sweep; sh ./fake-test.sh"
pg_dead_file
printf '1 holder - %s\n' "$pg_before" >"$PGL"
flock "$PGL" sh -c "while [ ! -e '$TMP/pg-release' ]; do sleep 0.1; done" &
pg_holder=$!
for _ in $(seq 1 100); do
	flock -n "$PGL" true 2>/dev/null || break
	sleep 0.1
done
# v0.253: it must queue, so it holds no display (run-scoped exports one).
env -u PO_DISPLAY_LOCK_HELD PO_STAMP_LOCK="$PGL" "$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>"$TMP/pg-queued.err" &
pgp=$!
for _ in $(seq 1 100); do
	grep -q 'queued behind' "$TMP/pg-queued.err" 2>/dev/null && break
	sleep 0.1
done
sed -i 's/^## v1.0.3 — Third — DOING/## v1.0.3 — Third — DONE/' "$PG/docs/backlog/v1.md"
git -C "$PG" commit -qam "v1.0.3: DONE"
# Not a sync: the stamp checks its item again only after a wait of a whole second
# or more (PO_STAMP_QUEUED, lib/po/stamp.sh); a shorter wait would skip the refusal.
sleep 1.1
: >"$TMP/pg-release"
wait "$pg_holder" 2>/dev/null
wait "$pgp"
rc_q=$?
gone_q=0
[[ ! -e $PGF ]] && gone_q=1
git -C "$PG" reset -q --hard HEAD~1
# A stamp that runs: its leg reads the stamp's own line, never the dead one.
pg_dead_file
"$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>"$TMP/pg-sweep.err" &
pgp=$!
wait "$pgp"
rc=$?
p=''
read -r p _ <"$PGS/sweep" 2>/dev/null || true
gone_dead=0
[[ $p == "$pgp" && ! -e $PGF ]] && gone_dead=1
# A reused pid's file goes the same way.
printf '%s 1.0.3 test %s %s\n' "$pg_live" $((pg_before - 10)) $((pg_before - 10)) >"$PGF"
"$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>>"$TMP/pg-sweep.err"
rc2=$?
if ((rc_q == 6 && gone_q == 1 && rc == 0 && gone_dead == 1 && rc2 == 0)) && [[ ! -e $PGF ]] &&
	grep -q 'while this stamp waited (status DONE)' "$TMP/pg-queued.err"; then
	ok "v0.251 stamp: a dead stamp's progress file is removed by the next stamp of the item"
else
	bad "v0.251 stamp: a dead stamp's progress file is removed by the next stamp of the item (refused: exit $rc_q, gone $gone_q; run: exit $rc, gone $gone_dead, leg saw pid '$p' of $pgp; reused: exit $rc2)" "$(ls -A "${PGF%/*}" 2>&1; cat "$TMP/pg-queued.err" "$TMP/pg-sweep.err" 2>&1)"
fi
if cmp -s "$PGO" "$TMP/pg-other" && [[ $(ls -A "${PGF%/*}") == 1.0.5 ]]; then
	ok "v0.251 stamp: another item's progress file is left alone"
else
	bad "v0.251 stamp: another item's progress file is left alone" "$(ls -A "${PGF%/*}" 2>&1; cat "$PGO" 2>&1)"
fi
kill "$pg_live" 2>/dev/null
wait "$pg_live" 2>/dev/null
rm -f "$PGO" "$PGW"/gate-*.txt "$PGEV"

# last_stamp's seconds are the run seconds of the item's newest stamp event, as
# po events --json prints it: an older event by hand, then a real stamp whose
# test leg moves the still clock 7 s.
pg_event stamp 1.0.3 progress pass '{"name":"test","result":"pass","seconds":599}' ',"seconds":999,"tests":5,"detail":""'
stamp_manifest "test=sh $TMP/tclock-tick 7; sh ./fake-test.sh"
PATH="$TMP/tclock-bin:$PATH" "$PO" -C "$PGW" --manifest "$TMP/s.toml" stamp >/dev/null 2>"$TMP/pg-last.err"
rc=$?
json=$(pg_status --json)
out=$("$PO" -C "$PG" --manifest "$PGM" events --all --json 2>&1)
pg_ev_secs=$(grep -F '"kind":"stamp","item":"1.0.3",' <<<"$out" | head -n 1 | sed -nE 's/.*\],"seconds":([0-9]+),.*/\1/p')
pg_file_secs=$(grep -F '"kind":"stamp","item":"1.0.3",' "$PGEV" | tail -n 1 | sed -nE 's/.*\],"seconds":([0-9]+),.*/\1/p')
pg_last_secs=$(sed -nE 's/.*"item":"1\.0\.3"[^}]*"last_stamp":\{"seconds":([0-9]+),.*/\1/p' <<<"$json")
if ((rc == 0)) && [[ $pg_ev_secs == 7 && $pg_file_secs == 7 && $pg_last_secs == "$pg_ev_secs" ]] &&
	[[ $(grep -cF '"kind":"stamp","item":"1.0.3",' "$PGEV") == 2 ]]; then
	ok "v0.251 status --json: last_stamp seconds equals the newest event's seconds"
else
	bad "v0.251 status --json: last_stamp seconds equals the newest event's seconds (exit $rc; events '$pg_ev_secs', file '$pg_file_secs', last_stamp '$pg_last_secs')" "$json"$'\n'"$out"$'\n'"$(<"$TMP/pg-last.err")"
fi
rm -f "$PGW"/gate-*.txt "$PGEV"
