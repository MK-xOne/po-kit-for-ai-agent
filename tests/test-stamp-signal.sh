# shellcheck shell=bash
# shellcheck disable=SC2015 # ok/bad always return 0, so "A && ok || bad" is a true if/else here
# covers: lib/po/stamp.sh bin/po README.md AGENTS.md CHANGELOG.md tests/lib.sh
# needs: tests/lib.sh
# tests/test-stamp-signal.sh: sourced by tests/run.sh (it uses ok, bad, make_repo,
# stamp_manifest, $PO, $S and $TMP); never run on its own.
# v0.254: a po stamp killed by SIGTERM, SIGINT or SIGHUP stops the scope its leg runs in,
# says so and exits 128 plus the signal; the next stamp sweeps the scopes (po-stamp-<pid>-*)
# of stamps that are gone, and leaves a live stamp's alone. Legs here only sleep; each case
# has a lock file of its own and a sleep length no other test uses (v0.262: and no other
# suite run, with SUITE_ID in it).
if systemd-run --user --scope --quiet true >/dev/null 2>&1 && command -v pgrep >/dev/null; then
	SG=$TMP/stamp-signal
	export PO_STAMP_LOCK=$TMP/sg.lock
	unset PO_STAMP_LOCK_HELD PO_DISPLAY_LOCK_HELD
	make_repo "$SG"
	cp "$S/fake-test.sh" "$SG/fake-test.sh"
	git -C "$SG" add fake-test.sh && git -C "$SG" commit -qm fake
	git -C "$SG" worktree add -q "$SG/.wt/item-v1.0.3" -b item-v1.0.3
	printf 'a\n' >"$SG/.wt/item-v1.0.3/new.txt"
	git -C "$SG/.wt/item-v1.0.3" add new.txt && git -C "$SG/.wt/item-v1.0.3" commit -qm "v1.0.3: Third"
	SGW=$SG/.wt/item-v1.0.3
	stamp_manifest "test=sleep 3161.$SUITE_ID; sh ./fake-test.sh"
	cp "$TMP/s.toml" "$SG/sg.toml"
	sg_units() { systemctl --user list-units --all --plain --no-legend "po-stamp-$1-*" 2>/dev/null | awk '$3 == "active" {print $1}'; }
	# The suite may itself run in a background leg, where SIGINT is ignored and every child
	# inherits that; the stamp is started with SIGINT at its default, as a terminal's job has it.
	sg_stamp() {
		python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
			"$PO" -C "$SGW" --manifest "$SG/sg.toml" stamp >/dev/null 2>"$SG/sig.err" &
	}
	# sg_signal <name>: stamp, wait for its leg's scope, send the signal; SG_RC is the exit
	# status, SG_BEFORE the scope's unit, SG_LEFT what is still there afterwards.
	sg_signal() {
		local pid
		sg_stamp
		pid=$!
		for _ in $(seq 1 100); do
			SG_BEFORE=$(sg_units "$pid")
			[[ -n $SG_BEFORE ]] && break
			sleep 0.1
		done
		SG_SIGS=$(grep -E '^Sig(Ign|Cgt|Blk)' "/proc/$pid/status" 2>/dev/null | tr -s '\t\n' '  ')
		kill "-$1" "$pid" 2>/dev/null
		for _ in $(seq 1 100); do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.1
		done
		kill -KILL "$pid" 2>/dev/null # a stamp that ignored the signal
		wait "$pid" 2>/dev/null
		SG_RC=$?
		SG_LEFT=$(sg_units "$pid")$(pgrep -f "sleep 3161.$SUITE_ID")
		pkill -f "sleep 3161.$SUITE_ID" 2>/dev/null
	}
	sg_signal TERM
	if ((SG_RC == 143)) && [[ -n $SG_BEFORE && -z $SG_LEFT ]] &&
		grep -qx 'po stamp: terminated by TERM; leg test stopped' "$SG/sig.err"; then
		ok "v0.254 stamp: SIGTERM stops the leg and its scope"
	else
		bad "v0.254 stamp: SIGTERM stops the leg and its scope (exit $SG_RC, scope before '$SG_BEFORE', left '$SG_LEFT')" "$(<"$SG/sig.err")"
	fi
	sg_both=1 sg_detail=''
	for sg_sig in INT HUP; do
		sg_signal "$sg_sig"
		if [[ -n $SG_BEFORE && -z $SG_LEFT ]] && grep -qx "po stamp: terminated by $sg_sig; leg test stopped" "$SG/sig.err"; then :; else
			sg_both=0 sg_detail+="$sg_sig: exit $SG_RC, signals $SG_SIGS, scope before '$SG_BEFORE', left '$SG_LEFT'"$'\n'"$(<"$SG/sig.err")"$'\n'
		fi
	done
	((sg_both)) && ok "v0.254 stamp: SIGINT and SIGHUP do the same" || bad "v0.254 stamp: SIGINT and SIGHUP do the same" "$sg_detail"
	sg_rcs=''
	for sg_sig in INT HUP TERM; do
		sg_signal "$sg_sig"
		sg_rcs+=" $sg_sig=$SG_RC"
		[[ $SG_RC == 128 || $SG_RC == 129 || $SG_RC == 130 || $SG_RC == 143 ]] || sg_rcs+=" [$SG_SIGS]"
	done
	[[ $sg_rcs == ' INT=130 HUP=129 TERM=143' ]] && ok "v0.254 stamp: exit status is 128 plus the signal" ||
		bad "v0.254 stamp: exit status is 128 plus the signal (got:$sg_rcs)"
	[[ ! -e $SG/.git/po-stamp-progress/1.0.3 ]] || bad "v0.254 stamp: a signalled stamp leaves its progress file" "$(ls -A "$SG/.git/po-stamp-progress")"

	# sg_scope <pid> <sleep>: a scope named po-stamp-<pid>-<n> around a sleep, as a stamp's leg has.
	sg_scope() {
		systemd-run --user --scope --quiet "--unit=po-stamp-$1-1797000000000000001" sleep "$2" </dev/null >/dev/null 2>&1 &
		for _ in $(seq 1 100); do
			[[ -n $(sg_units "$1") ]] && return 0
			sleep 0.1
		done
		return 1
	}
	# shellcheck disable=SC2069 # stderr to the caller, stdout dropped
	sg_quick() {
		stamp_manifest "test=sh ./fake-test.sh"
		cp "$TMP/s.toml" "$SG/sg.toml"
		"$PO" -C "$SGW" --manifest "$SG/sg.toml" stamp 2>&1 >/dev/null # stderr only
	}
	sleep 0 &
	sg_dead=$!
	wait "$sg_dead"
	sg_scope "$sg_dead" "3162.$SUITE_ID"
	sg_out=$(sg_quick)
	sg_rc=$?
	sleep 0.5
	if ((sg_rc == 0)) && [[ -z $(sg_units "$sg_dead") ]] && ! pgrep -f "sleep 3162.$SUITE_ID" >/dev/null &&
		[[ $(grep -c "po-stamp-$sg_dead-1797000000000000001" <<<"$sg_out") == 1 ]]; then
		ok "v0.254 stamp: a scope of a dead stamp is swept by the next stamp"
	else
		bad "v0.254 stamp: a scope of a dead stamp is swept by the next stamp (exit $sg_rc)" "$sg_out"
	fi
	pkill -f "sleep 3162.$SUITE_ID" 2>/dev/null
	sleep "3163.$SUITE_ID" &
	sg_live=$!
	sg_scope "$sg_live" "3164.$SUITE_ID"
	sg_out=$(sg_quick)
	sg_rc=$?
	if ((sg_rc == 0)) && [[ -n $(sg_units "$sg_live") ]] && pgrep -f "sleep 3164.$SUITE_ID" >/dev/null &&
		! grep -q "po-stamp-$sg_live-" <<<"$sg_out"; then
		ok "v0.254 stamp: a scope of a live stamp is left alone"
	else
		bad "v0.254 stamp: a scope of a live stamp is left alone (exit $sg_rc)" "$sg_out"
	fi
	pkill -f "sleep 3164.$SUITE_ID" 2>/dev/null
	kill "$sg_live" 2>/dev/null
	wait "$sg_live" 2>/dev/null
fi
