# shellcheck shell=bash
# covers: lib/po/stamp.sh bin/po lib/po/manifest.sh README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# tests/test-stamp-landed.sh: sourced by tests/run.sh (it uses ok, bad, make_repo,
# stamp_manifest, $PO and $TMP); never run on its own.
# v0.241: a stamp whose item was landed under it (worktree removed, or marked
# DONE, while it waited for the lock) refuses with exit 6 and writes nothing.
# Every case uses a lock file of its own under $TMP and gates that only sleep; a
# holder's gate runs until the case writes $SD/release (v0.262: no guessed sleeps).
SD=$TMP/stamp-landed
export PO_STAMP_LOCK=$TMP/sd.lock
unset PO_STAMP_LOCK_HELD PO_DISPLAY_LOCK_HELD
make_repo "$SD"
cp "$S/fake-test.sh" "$SD/fake-test.sh"
git -C "$SD" add fake-test.sh && git -C "$SD" commit -qm fake
sd_manifest() {
	stamp_manifest "test=${SD_LEG:-true}; sh ./fake-test.sh"
	cp "$TMP/s.toml" "$1"
}
# sd_item <name>: a worktree on item-v1.0.3 named <name>. Idempotent (v0.244): it first
# removes every worktree on that branch and the branch itself, so a case needs no cleanup.
sd_item() {
	local wt
	while read -r wt; do
		git -C "$SD" worktree remove --force "$wt" 2>/dev/null
	done < <(git -C "$SD" worktree list --porcelain | awk '/^worktree /{p=substr($0,10)} /^branch refs\/heads\/item-v1.0.3$/{print p}')
	rm -rf "${SD:?}/.wt/$1"
	git -C "$SD" worktree prune
	git -C "$SD" branch -D item-v1.0.3 >/dev/null 2>&1
	git -C "$SD" worktree add -q "$SD/.wt/$1" -b item-v1.0.3
	printf 'a\n' >"$SD/.wt/$1/new.txt"
	git -C "$SD/.wt/$1" add new.txt && git -C "$SD/.wt/$1" commit -qm "v1.0.3: Third"
	SDW=$SD/.wt/$1
}
# v0.244: sd_item is idempotent: a second call on the repo succeeds whatever the
# first one left behind (a worktree this shell lost track of, or the same name again).
unset SDW
sd_item idem1 2>"$SD/idem.err" && unset SDW && sd_item idem2 2>>"$SD/idem.err" && sd_item idem2 2>>"$SD/idem.err"
rc=$?
if ((rc == 0)) && [[ ! -d $SD/.wt/idem1 && -d $SD/.wt/idem2 ]] &&
	[[ $(git -C "$SD" worktree list --porcelain | grep -c '^branch refs/heads/item-v1.0.3$') == 1 ]]; then
	ok "fixture: sd_item called twice on one repo succeeds both times"
else
	bad "fixture: sd_item called twice on one repo succeeds both times (exit $rc)" "$(<"$SD/idem.err")"
fi
git -C "$SD" worktree remove --force "$SD/.wt/idem2" 2>/dev/null
unset SDW
sd_held() { ! flock -n "$PO_STAMP_LOCK" true 2>/dev/null; }
# sd_wait_held: the holder's line is in the lock file (removed before each case). Not
# probed with flock (v0.262): a stamp starting during the probe would queue behind it.
sd_wait_held() { wait_for 100 test -s "$PO_STAMP_LOCK"; }
sd_gates() { find "$SDW" -maxdepth 1 -name 'gate-*.txt' 2>/dev/null | wc -l; }
sd_manifest "$SD/fast.toml"
SD_LEG="sh $HOLD $SD/release" sd_manifest "$SD/hold.toml"
sd_queued() { grep -q 'queued behind' "$1"; }
# The stamp checks its item again only after a wait of a whole second or more
# (PO_STAMP_QUEUED, lib/po/stamp.sh), so a holder is released at least 1 s after
# the change; the second stamp is already queued by then.

# A holder takes the lock, a second stamp queues, the worktree is removed, the holder ends.
rm -f "$PO_STAMP_LOCK"
sd_item a
rm -f "$SD/release"
"$PO" -C "$SDW" --manifest "$SD/hold.toml" stamp >/dev/null 2>&1 &
ph=$!
sd_wait_held
"$PO" -C "$SDW" --manifest "$SD/fast.toml" stamp >"$SD/b.out" 2>"$SD/b.err" &
pb=$!
wait_for 300 sd_queued "$SD/b.err"
git -C "$SD" worktree remove --force "$SDW"
sleep 1
: >"$SD/release"
wait "$ph" 2>/dev/null
wait "$pb"
rb=$?
if ((rb == 6)) && [[ ! -d $SDW ]] && [[ ! -s $SD/b.out ]] &&
	grep -qxF 'po stamp: 1.0.3 was landed or removed while this stamp waited (worktree gone); nothing to stamp' "$SD/b.err"; then
	ok "stamp landed: a worktree removed while the stamp waits exits 6 with the message and no gate file"
else
	bad "stamp landed: a worktree removed while the stamp waits exits 6 with the message and no gate file (exit $rb)" "$(<"$SD/b.err")"
fi

# The lock is released after the refusal: a third stamp runs.
sd_item c
t0=$(date +%s)
timeout 30 "$PO" -C "$SDW" --manifest "$SD/fast.toml" stamp 2>"$SD/c.err" >/dev/null
rc=$?
if ((rc == 0)) && (($(date +%s) - t0 < 20)) && ! sd_held && [[ $(sd_gates) == 1 ]] && ! grep -q 'queued' "$SD/c.err"; then
	ok "stamp landed: the lock is released after the refusal"
else
	bad "stamp landed: the lock is released after the refusal (exit $rc)" "$(<"$SD/c.err")"
fi

# The item marked DONE on main while the stamp waits.
rm -f "$PO_STAMP_LOCK"
sd_item d
rm -f "$SD/release"
"$PO" -C "$SDW" --manifest "$SD/hold.toml" stamp >/dev/null 2>&1 &
ph=$!
sd_wait_held
"$PO" -C "$SDW" --manifest "$SD/fast.toml" stamp >"$SD/d.out" 2>"$SD/d.err" &
pb=$!
wait_for 300 sd_queued "$SD/d.err"
sed -i 's/^## v1.0.3 — Third — DOING/## v1.0.3 — Third — DONE/' "$SD/docs/backlog/v1.md"
git -C "$SD" commit -qam "v1.0.3: DONE"
sleep 1
: >"$SD/release"
wait "$ph" 2>/dev/null
wait "$pb"
rb=$?
if ((rb == 6)) && [[ $(sd_gates) == 1 ]] && [[ ! -s $SD/d.out ]] &&
	grep -qxF 'po stamp: 1.0.3 was landed or removed while this stamp waited (status DONE); nothing to stamp' "$SD/d.err"; then
	ok "stamp landed: an item marked DONE while the stamp waits exits 6"
else
	bad "stamp landed: an item marked DONE while the stamp waits exits 6 (exit $rb, gate files $(sd_gates))" "$(<"$SD/d.err")"
fi
# Already DONE when the stamp starts: refused before the lock, nothing queued.
rm -f "$SDW"/gate-*.txt
"$PO" -C "$SDW" --manifest "$SD/fast.toml" stamp 2>"$SD/e.err" >/dev/null
rc=$?
if ((rc == 6)) && [[ $(sd_gates) == 0 ]] && grep -q 'before this stamp started (status DONE)' "$SD/e.err"; then
	ok "stamp landed: an item already DONE at the start exits 6"
else
	bad "stamp landed: an item already DONE at the start exits 6 (exit $rc)" "$(<"$SD/e.err")"
fi
git -C "$SD" reset -q --hard HEAD~1

# A stamp started in an already-removed cwd exits 6, not 2.
sd_item f
gone=$SDW
(
	cd "$gone" || exit 99
	git -C "$SD" worktree remove --force "$gone"
	"$PO" --manifest "$SD/fast.toml" stamp
) >"$SD/f.out" 2>"$SD/f.err"
rc=$?
if ((rc == 6)) && grep -qxF "po: $gone no longer exists (the item may have been landed); nothing to stamp" "$SD/f.err"; then
	ok "stamp landed: a stamp started in an already-removed cwd exits 6, not 2"
else
	bad "stamp landed: a stamp started in an already-removed cwd exits 6, not 2 (exit $rc)" "$(<"$SD/f.err")"
fi
"$PO" -C "$gone" --manifest "$SD/fast.toml" stamp 2>"$SD/g.err" >/dev/null
rc=$?
"$PO" -C "$gone" --manifest "$SD/fast.toml" status 2>"$SD/h.err" >/dev/null
rs=$?
if ((rc == 6 && rs == 2)) && grep -q 'cannot enter' "$SD/h.err"; then
	ok "stamp landed: -C on a removed path refuses for stamp only"
else
	bad "stamp landed: -C on a removed path refuses for stamp only (stamp $rc, status $rs)" "$(<"$SD/g.err")"
fi

# A live DOING worktree stamps as before.
rm -f "$PO_STAMP_LOCK"
sd_item g
"$PO" -C "$SDW" --manifest "$SD/fast.toml" stamp >/dev/null 2>"$SD/i.err"
rc=$?
if ((rc == 0)) && [[ $(sd_gates) == 1 ]] && ! grep -q 'was landed' "$SD/i.err"; then
	ok "stamp landed: a live DOING worktree stamps as before"
else
	bad "stamp landed: a live DOING worktree stamps as before (exit $rc)" "$(<"$SD/i.err")"
fi
