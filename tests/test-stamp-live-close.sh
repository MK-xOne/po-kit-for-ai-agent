# shellcheck shell=bash
# covers: lib/po/stamp.sh lib/po/close.sh lib/po/land.sh lib/po/prune.sh README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# tests/test-stamp-live-close.sh: sourced by tests/run.sh (it uses ok, bad, make_repo,
# stamp_manifest, wait_for, $HOLD, $PO and $TMP); never run on its own.
# v0.269: a stamp that runs, or waits for the lock, is visible (progress leg queued), and
# po close, po land and po prune never remove a worktree under it.
LC=$TMP/stamp-live
export PO_STAMP_LOCK=$TMP/lc.lock
unset PO_STAMP_LOCK_HELD PO_DISPLAY_LOCK_HELD
make_repo "$LC"
cp "$S/fake-test.sh" "$LC/fake-test.sh"
printf '## v1.0.5 — Fifth — DOING\n' >>"$LC/docs/backlog/v1.md"
git -C "$LC" add fake-test.sh docs && git -C "$LC" commit -qm fake
for lc_v in 1.0.3 1.0.5; do
	git -C "$LC" worktree add -q "$LC/.wt/item-v$lc_v" -b "item-v$lc_v"
	printf 'a\n' >"$LC/.wt/item-v$lc_v/new$lc_v.txt"
	git -C "$LC/.wt/item-v$lc_v" add . && git -C "$LC/.wt/item-v$lc_v" commit -qm "v$lc_v: Item"
done
LCA=$LC/.wt/item-v1.0.3 # runs the gate
LCB=$LC/.wt/item-v1.0.5 # queued behind it
stamp_manifest "test=sh $HOLD $LC/release; sh ./fake-test.sh"
sed 's|^tag = .*|&\nadmin_prefix = "admin:"\nitem_commit = "v{version}: {title}"|' "$TMP/s.toml" >"$LC/m.toml"
lc_stamp() { "$PO" -C "$1" --manifest "$LC/m.toml" stamp; }
lc_prog() { cat "$LC/.git/po-stamp-progress/$1" 2>/dev/null; }
lc_queued() { [[ $(lc_prog 1.0.5) == *' 1.0.5 queued '* ]]; }
lc_leg() { [[ $(lc_prog 1.0.3) == *' 1.0.3 test '* ]]; }
rm -f "$LC/release" "$PO_STAMP_LOCK"
lc_stamp "$LCA" >"$LC/a.out" 2>"$LC/a.err" &
lc_pa=$!
wait_for 100 lc_leg
lc_stamp "$LCB" >"$LC/b.out" 2>"$LC/b.err" &
lc_pb=$!
wait_for 100 lc_queued
lc_pbpid=$(lc_prog 1.0.5)
lc_pbpid=${lc_pbpid%% *}

# ts_queue_visible: the queued stamp writes its progress file before it waits for the lock.
if lc_queued && kill -0 "$lc_pbpid" 2>/dev/null && wait_for 50 grep -q 'queued behind' "$LC/b.err"; then
	ok "ts_queue_visible: a stamp waiting for the lock has a progress file, leg queued"
else
	bad "ts_queue_visible: $(lc_prog 1.0.5)" "$(<"$LC/b.err")"
fi

# ts_close_live: po close of the queued item refuses first, one line, nothing changed.
lc_head=$(git -C "$LC" rev-parse main)
lc_br=$(git -C "$LC" rev-parse item-v1.0.5)
lc_out=$("$PO" -C "$LC" --manifest "$LC/m.toml" close 1.0.5 --commit 2>&1)
lc_rc=$?
if ((lc_rc == 1)) && [[ $lc_out =~ ^stopped:\ a\ stamp\ \(pid\ [0-9]+,\ leg\ queued\)\ is\ still\ running\ in\ .*item-v1\.0\.5\;\ wait\ for\ it\ or\ stop\ it,\ then\ close\ again$ ]] &&
	[[ $(git -C "$LC" rev-parse main) == "$lc_head" && $(git -C "$LC" rev-parse item-v1.0.5) == "$lc_br" ]] &&
	[[ -d $LCB ]] && ! git -C "$LC" rev-parse -q --verify v1.0.5 >/dev/null; then
	ok "ts_close_live: po close refuses before writing while a stamp runs in the worktree"
else
	bad "ts_close_live (exit $lc_rc)" "$lc_out"
fi

# ts_close_stale: SIGKILL the queued stamp; its file is stale and does not block.
kill -9 "$lc_pbpid" 2>/dev/null
wait "$lc_pb" 2>/dev/null
lc_out=$("$PO" -C "$LC" --manifest "$LC/m.toml" close 1.0.5 2>&1)
lc_rc=$?
if [[ -f $LC/.git/po-stamp-progress/1.0.5 && $lc_out != *'is still running'* ]] && ((lc_rc != 1)); then
	ok "ts_close_stale: a stale progress file (killed stamp) does not block po close"
else
	bad "ts_close_stale" "$lc_out"
fi
# ts_prune_live: po prune keeps the worktree of a merged item whose stamp still runs, says why, exits 0.
lc_apid=$(lc_prog 1.0.3)
lc_apid=${lc_apid%% *}
git -C "$LC" merge -q --ff-only item-v1.0.3
sed -i 's/^## v1.0.3 — Third — DOING/## v1.0.3 — Third — DONE/' "$LC/docs/backlog/v1.md"
git -C "$LC" commit -qam "admin: v1.0.3 DONE"
lc_out=$("$PO" -C "$LC" --manifest "$LC/m.toml" prune 2>&1)
lc_rc=$?
if ((lc_rc == 0)) && grep -qE "item-v1\.0\.3.*— a stamp is running \(pid $lc_apid\)" <<<"$lc_out" &&
	[[ $lc_out != *"WORKTREES TO REMOVE (1)"* ]]; then
	ok "ts_prune_live: po prune lists the worktree under a stamp as kept"
else
	bad "ts_prune_live (exit $lc_rc)" "$lc_out"
fi
: >"$LC/release"
wait "$lc_pa" 2>/dev/null
rm -f "$LC/release"
