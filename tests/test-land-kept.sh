# shellcheck shell=bash
# shellcheck disable=SC2015 # ok/bad always return 0, so "A && ok || bad" is a true if/else here
# covers: lib/po/land.sh lib/po/stamp.sh lib/po/close.sh bin/po README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# test-land-kept.sh: sourced by tests/run.sh, after the sections of tests/run.sh before it; it uses ok, bad, expect and make_lrepo from tests/lib.sh; $LD, $LM and $PO (the land section of tests/run.sh builds $LD and $LM).
# Never run on its own.
# ---- po land keeps its stamp across an admin-only advance of main (v0.247) ----
# While the land's stamp runs (step 9) main gains a commit: the stub gate's
# gate.hook makes it, once, in the fixture's main checkout. The fixtures are
# `behind` ones, so the land rebases (step 8) and stamps before the advance.
# land_hook <repo> <subject> <path>: the next stamp's gate commits <path> to <repo>'s main as <subject>.
land_hook() {
	rm -f "$LD/gate.hook.ran"
	# helper
	cat >"$LD/gate.hook" <<EOF
if [ ! -e "$LD/gate.hook.ran" ]; then
	: >"$LD/gate.hook.ran"
	mkdir -p "\$(dirname "$1/$3")"
	echo more >>"$1/$3"
	git -C "$1" add -- "$3"
	git -C "$1" commit -qm "$2" -- "$3"
fi
EOF
}
# land_kept <dir> <manifest>: a behind fixture with its record, ready to land.
land_kept() {
	make_lrepo "$1" behind
	"$PO" -C "$1" --manifest "$2" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
	: >"$LD/order"
}

# An admin commit that touches neither the item's paths nor the gate's: the stamp is kept.
LK1=$TMP/land-k1
land_kept "$LK1" "$LM"
land_hook "$LK1" "admin: v1.0.9 DOING for nobody" docs/notes.md
out=$("$PO" -C "$LK1" --manifest "$LM" land 1.0.3 2>"$LD/land-k1.err")
code=$?
mapfile -t order <"$LD/order"
stamped=${order[0]#stamp } && stamped=${stamped% tag=0}
landed=$(git -C "$LK1" rev-parse -q --verify 'v1.0.3^{commit}')
adv=$(git -C "$LK1" rev-parse --short main~2)
kept_line="land: main advanced by 1 admin commit(s) during the stamp ($adv); rebased $(git -C "$LK1" rev-parse --short "$stamped") to $(git -C "$LK1" rev-parse --short "${landed:-HEAD}"), stamp kept"
[[ $code == 0 && $out == "land: OK v1.0.3 admin $(git -C "$LK1" rev-parse --short main) push ok" && ${#order[@]} == 2 && ${order[1]} == push* ]] &&
	[[ $(git -C "$LK1" log -4 --format=%s main | paste -sd '|' -) == 'admin: v1.0.3 DONE (tag v1.0.3)|v1.0.3: Third|admin: v1.0.9 DOING for nobody|admin: main moves on' ]] &&
	[[ $landed != "$stamped" && $(git -C "$LK1" rev-parse "$landed^") == "$(git -C "$LK1" rev-parse main~2)" ]] && grep -qxF "$kept_line" "$LD/land-k1.err" &&
	ok "v0.247 land: an admin commit landing on main during the stamp keeps the stamp and closes" || bad "v0.247 stamp kept (exit $code)" "$out
want on stderr: $kept_line
$(cat "$LD/land-k1.err")
$(git -C "$LK1" log --oneline -5 main)
$(cat "$LD/order")"
printf '     note: %s\n     note: %s\n' "$(grep '^land: main advanced' "$LD/land-k1.err")" "$out"
git -C "$LK1" log --oneline -4 main | sed 's/^/     note: /'
msg=$(git -C "$LK1" log -1 --format=%B main)
grep -qxF "Stamp kept: stamp names $(git -C "$LK1" rev-parse --short "$stamped"), rebased onto admin commits to $(git -C "$LK1" rev-parse --short "${landed:-HEAD}")" <<<"$msg" &&
	grep -q "^Stamp: gate PASS, 1 tests, HEAD $(git -C "$LK1" rev-parse --short "$stamped") (item-v1.0.3), gate-2.txt, rebased onto main" <<<"$msg" &&
	grep -qxF "HEAD $stamped (item-v1.0.3)  dirty 0" <<<"$msg" &&
	ok "v0.247 land: the close body names the stamped and the rebased tip" || bad "v0.247 close body" "$msg"
grep -q "^carried   the stamp names $(git -C "$LK1" rev-parse --short "$stamped"); $(git -C "$LK1" rev-parse --short "${landed:-HEAD}") is that commit rebased over admin commits by po land$" "$LD/land-k1.err" && ! grep -q '^kept ' "$LD/land-k1.err" &&
	ok "v0.247 land: the close's plan says the stamp was carried, on a line that is not a kept worktree's" || bad "v0.247 close plan line" "$(cat "$LD/land-k1.err")"
grep -E '^(Stamp|Stamp kept|HEAD|gate PASS)' <<<"$msg" | sed 's/^/     note: /'

# Today's refusal stays for every other advance: po close says REBASE REQUIRED
# (exit 5), nothing is written, the worktree stays at the stamped tip.
# kept_refused <name> <dir> <stderr file>: the land that just ran (out, code) was refused as before v0.247.
kept_refused() {
	[[ $code == 5 && $out == 'land: CLOSE FAILED (exit 5) REBASE REQUIRED: item-v1.0.3 is 1 behind main'* ]] &&
		! git -C "$2" show-ref -q refs/tags/v1.0.3 && [[ $(git -C "$2" log -1 --format=%s main) != 'admin: v1.0.3 DONE'* ]] &&
		[[ $(git -C "$2" rev-parse item-v1.0.3) == "$(sed -n '1s/^stamp \([0-9a-f]*\) .*/\1/p' "$LD/order")" && $(wc -l <"$LD/order") == 1 ]] &&
		! grep -q 'stamp kept' "$3" &&
		ok "$1" || bad "$1 (exit $code)" "$out
$(cat "$3")"
}
LK2=$TMP/land-k2
land_kept "$LK2" "$LM"
land_hook "$LK2" "v1.0.9: Ninth" nine.txt
out=$("$PO" -C "$LK2" --manifest "$LM" land 1.0.3 2>"$LD/land-k2.err")
code=$?
kept_refused "v0.247 land: an item commit landing on main during the stamp keeps today's refusal" "$LK2" "$LD/land-k2.err"
grep -qE "^land: main advanced during the stamp; the stamp is not kept: [0-9a-f]+ is not an admin commit \(v1\.0\.9: Ninth\)$" "$LD/land-k2.err" &&
	ok "v0.247 land: a refused advance says on stderr which commit is not an admin commit" || bad "v0.247 not-admin reason" "$(cat "$LD/land-k2.err")"
LK3=$TMP/land-k3
land_kept "$LK3" "$LM"
land_hook "$LK3" "admin: the suite changes" tests/suite.sh
out=$("$PO" -C "$LK3" --manifest "$LM" land 1.0.3 2>"$LD/land-k3.err")
code=$?
kept_refused "v0.247 land: an admin commit that touches a gate path keeps today's refusal" "$LK3" "$LD/land-k3.err"
grep -qE "^land: main advanced during the stamp; the stamp is not kept: admin commit [0-9a-f]+ changes tests/suite\.sh, which the gate reads$" "$LD/land-k3.err" &&
	ok "v0.247 land: a refused advance says on stderr which gate path the admin commit changes" || bad "v0.247 gate path reason" "$(cat "$LD/land-k3.err")"
# An admin commit that changes a file the item changes: no rebase is tried.
LK4=$TMP/land-k4
land_kept "$LK4" "$LM"
land_hook "$LK4" "admin: main writes three.txt too" three.txt
out=$("$PO" -C "$LK4" --manifest "$LM" land 1.0.3 2>"$LD/land-k4.err")
code=$?
kept_refused "v0.247 land: an admin commit that changes a path of the item keeps today's refusal" "$LK4" "$LD/land-k4.err"
# An empty admin prefix would class every commit ADMIN: no advance is admin-only then.
LM_NOPFX=$LD/noprefix.toml
sed 's/^admin_prefix = .*/admin_prefix = ""/' "$LM" >"$LM_NOPFX"
LK13=$TMP/land-k13
land_kept "$LK13" "$LM"
land_hook "$LK13" "v1.0.9: Ninth" nine.txt
out=$("$PO" -C "$LK13" --manifest "$LM_NOPFX" land 1.0.3 2>"$LD/land-k13.err")
code=$?
kept_refused "v0.247 land: with an empty admin_prefix no advance keeps the stamp" "$LK13" "$LD/land-k13.err"
# A manifest that says what its gate does not read ([stamp.fast] ignore): every other path is the gate's.
LM_IGN=$LD/ignore.toml
{
	cat "$LM"
	printf '\n[stamp.fast]\nignore = ["docs/"]\n'
} >"$LM_IGN"
LK5=$TMP/land-k5
land_kept "$LK5" "$LM_IGN"
land_hook "$LK5" "admin: a note at the root" NOTES.md
out=$("$PO" -C "$LK5" --manifest "$LM_IGN" land 1.0.3 2>"$LD/land-k5.err")
code=$?
kept_refused "v0.247 land: with [stamp.fast] ignore, an admin commit outside the ignored paths keeps today's refusal" "$LK5" "$LD/land-k5.err"
LK6=$TMP/land-k6
land_kept "$LK6" "$LM_IGN"
land_hook "$LK6" "admin: a note under docs" docs/notes.md
out=$("$PO" -C "$LK6" --manifest "$LM_IGN" land 1.0.3 2>"$LD/land-k6.err")
code=$?
[[ $code == 0 && $out == 'land: OK v1.0.3 '* && $(wc -l <"$LD/order") == 2 ]] && grep -q 'stamp kept$' "$LD/land-k6.err" &&
	ok "v0.247 land: with [stamp.fast] ignore, an admin commit under an ignored path keeps the stamp" || bad "v0.247 ignore keeps (exit $code)" "$out
$(cat "$LD/land-k6.err")"

# The admin commit puts a directory where the item adds a file: no path in
# common, and the rebase conflicts. Step 8's own handling: abort, exit 5.
LK7=$TMP/land-k7
land_kept "$LK7" "$LM"
land_hook "$LK7" "admin: a directory in the way" three.txt/in-the-way
out=$("$PO" -C "$LK7" --manifest "$LM" land 1.0.3 2>"$LD/land-k7.err")
code=$?
stamped=$(sed -n '1s/^stamp \([0-9a-f]*\) .*/\1/p' "$LD/order")
[[ $code == 5 && $out == 'land: CONFLICT '* ]] && [[ $(git -C "$LK7/.wt/item-v1.0.3" rev-parse HEAD) == "$stamped" && $(git -C "$LK7" rev-parse item-v1.0.3) == "$stamped" ]] &&
	! git -C "$LK7/.wt/item-v1.0.3" status --porcelain | grep -qv 'gate-[0-9]*\.txt$' && [[ -f $LK7/.wt/item-v1.0.3/gate-2.txt && $(cat "$LK7/.wt/item-v1.0.3/three.txt") == three ]] &&
	[[ ! -e $(git -C "$LK7/.wt/item-v1.0.3" rev-parse --path-format=absolute --git-path rebase-merge) ]] &&
	! git -C "$LK7" show-ref -q refs/tags/v1.0.3 && [[ $(git -C "$LK7" log -1 --format=%s main) == 'admin: a directory in the way' ]] &&
	ok "v0.247 land: an admin commit that conflicts with the item aborts the rebase and exits 5 with the worktree as before" || bad "v0.247 conflict (exit $code)" "$out
$(cat "$LD/land-k7.err")
$(git -C "$LK7/.wt/item-v1.0.3" status --porcelain)"

# Two advances: the second lands while the land rebases over the first (a
# pre-rebase hook the gate arms). The land stops; it closes nothing.
LK8=$TMP/land-k8
land_kept "$LK8" "$LM"
land_hook "$LK8" "admin: v1.0.9 DOING for nobody" docs/notes.md
printf ': >"%s/second.arm"\n' "$LD" >>"$LD/gate.hook"
rm -f "$LD/second.arm"
# helper
cat >"$LK8/.git/hooks/pre-rebase" <<EOF
#!/bin/sh
[ -e "$LD/second.arm" ] || exit 0
rm -f "$LD/second.arm"
unset \$(git rev-parse --local-env-vars)
echo again >>"$LK8/docs/notes.md"
git -C "$LK8" commit -qm "admin: v1.0.9 PAUSED" -- docs/notes.md
EOF
chmod +x "$LK8/.git/hooks/pre-rebase"
out=$("$PO" -C "$LK8" --manifest "$LM" land 1.0.3 2>"$LD/land-k8.err")
code=$?
[[ $code == 6 && $out == 'land: REFUSED main moved twice during the stamp; run po land again' ]] &&
	! git -C "$LK8" show-ref -q refs/tags/v1.0.3 && [[ $(git -C "$LK8" log -3 --format=%s main | paste -sd '|' -) == 'admin: v1.0.9 PAUSED|admin: v1.0.9 DOING for nobody|admin: main moves on' ]] &&
	grep -qxF '| v1.0.3 | Third | DOING |' "$LK8/docs/BACKLOG.md" && git -C "$LK8" diff --quiet HEAD && [[ -f $LK8/.git/po-land/1.0.3/spec-met ]] &&
	[[ $(git -C "$LK8/.wt/item-v1.0.3" log -2 --format=%s | paste -sd '|' -) == 'v1.0.3: Third|admin: v1.0.9 DOING for nobody' && $(wc -l <"$LD/order") == 1 ]] &&
	ok "v0.247 land: two advances during the stamp stop with exit 6 and write nothing" || bad "v0.247 two advances (exit $code)" "$out
$(cat "$LD/land-k8.err")
$(git -C "$LK8" log --oneline -4 main)"
# The land run again: the stamp of the tip before the rebase is still this
# tip's evidence (pre-flight 6), main is one admin commit ahead, so it rebases and stamps as any land.
out=$("$PO" -C "$LK8" --manifest "$LM" land 1.0.3 2>"$LD/land-k8b.err")
code=$?
[[ $code == 0 && $out == 'land: OK v1.0.3 '* ]] && ok "v0.247 land: run again after two advances, the land closes with no dev in between" || bad "v0.247 land again (exit $code)" "$out
$(cat "$LD/land-k8b.err")"

# A no-change item (no commit; the stamp names main's commit): the branch moves up to the new main.
LK12=$TMP/land-k12
make_lrepo "$LK12"
git -C "$LK12/.wt/item-v1.0.3" reset -q --hard main
"$PO" -C "$LK12/.wt/item-v1.0.3" --manifest "$LM" stamp >/dev/null 2>&1
"$PO" -C "$LK12" --manifest "$LM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
: >"$LD/order"
mkdir -p "$LK12/docs" && echo more >"$LK12/docs/notes.md" && git -C "$LK12" add docs/notes.md && git -C "$LK12" commit -qm "admin: v1.0.9 DOING for nobody"
land_hook "$LK12" "admin: v1.0.9 PAUSED" docs/notes.md
out=$("$PO" -C "$LK12" --manifest "$LM" land 1.0.3 2>"$LD/land-k12.err")
code=$?
[[ $code == 0 && $out == 'land: OK v1.0.3 '* && $(grep -c '^stamp' "$LD/order") == 1 ]] && grep -q 'main advanced by 1 admin commit(s) during the stamp .*stamp kept$' "$LD/land-k12.err" &&
	[[ $(git -C "$LK12" rev-parse 'v1.0.3^{commit}') == "$(git -C "$LK12" rev-parse main)" && $(git -C "$LK12" log -2 --format=%s main | paste -sd '|' -) == 'admin: v1.0.3 DONE (tag v1.0.3)|admin: v1.0.9 PAUSED' ]] &&
	ok "v0.247 land: a no-change item keeps its stamp across an admin commit too" || bad "v0.247 no-change kept (exit $code)" "$out
$(cat "$LD/land-k12.err")"

expect "v0.247 land --dry-run names the rule" 0 '^     main advance during the stamp: admin-only advances keep the stamp$' -- -C "$L9" --manifest "$LM" land 1.0.3 --dry-run

# By hand nothing changes: po close refuses a branch behind main, and a stamp
# of the tip before a rebase is no evidence for it.
LK9=$TMP/land-k9
make_lrepo "$LK9"
mkdir -p "$LK9/docs" && echo more >"$LK9/docs/notes.md" && git -C "$LK9" add docs/notes.md && git -C "$LK9" commit -qm "admin: v1.0.9 DOING for nobody"
expect "v0.247 close by hand still refuses a branch behind main by an admin commit" 5 'REBASE REQUIRED: item-v1\.0\.3 is 1 behind main' -- -C "$LK9" --manifest "$LM" close 1.0.3 --commit
stamped=$(git -C "$LK9" rev-parse item-v1.0.3)
git -C "$LK9/.wt/item-v1.0.3" rebase -q main
expect "v0.247 close by hand refuses the stamp of the tip before the rebase" 6 'gate-1\.txt does not stamp the branch tip' -- -C "$LK9" --manifest "$LM" close 1.0.3 --commit
# po land takes that state as it is: the stamp names the commit this tip was rebased from, over admin commits only.
"$PO" -C "$LK9" --manifest "$LM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
: >"$LD/order"
expect "v0.247 land --dry-run accepts a stamp of the tip before a rebase over admin commits" 0 "stamp +ok: gate-1\.txt names $(git -C "$LK9" rev-parse --short "$stamped"), the tip before its rebase over admin commits, gate PASS" -- -C "$LK9" --manifest "$LM" land 1.0.3 --dry-run
out=$("$PO" -C "$LK9" --manifest "$LM" land 1.0.3 2>"$LD/land-k9.err")
code=$?
[[ $code == 0 && $out == 'land: OK v1.0.3 '* && $(grep -c '^stamp' "$LD/order") == 0 ]] &&
	git -C "$LK9" log -1 --format=%B main | grep -qxF "Stamp kept: stamp names $(git -C "$LK9" rev-parse --short "$stamped"), rebased onto admin commits to $(git -C "$LK9" rev-parse --short 'v1.0.3^{commit}')" &&
	ok "v0.247 land: a tip already rebased over admin commits lands on the stamp of the tip before, with no new stamp" || bad "v0.247 carried at pre-flight (exit $code)" "$out
$(cat "$LD/land-k9.err")"
# The same state, but the commit was also amended by white space alone (git patch-id does not see it): not the stamped change.
LK10=$TMP/land-k10
make_lrepo "$LK10"
mkdir -p "$LK10/docs" && echo more >"$LK10/docs/notes.md" && git -C "$LK10" add docs/notes.md && git -C "$LK10" commit -qm "admin: v1.0.9 DOING for nobody"
git -C "$LK10/.wt/item-v1.0.3" rebase -q main
printf '  three\n' >"$LK10/.wt/item-v1.0.3/three.txt"
git -C "$LK10/.wt/item-v1.0.3" commit -qa --amend --no-edit
"$PO" -C "$LK10" --manifest "$LM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
expect "v0.247 land: a tip that differs from the stamped commit by white space is not the stamped change" 6 '^land: REFUSED gate-1\.txt does not stamp the branch tip' -- -C "$LK10" --manifest "$LM" land 1.0.3
# The same state, but the commit also takes back what the admin commit added: every path holds the stamped bytes, the change is another.
LK14=$TMP/land-k14
make_lrepo "$LK14"
mkdir -p "$LK14/docs" && echo more >"$LK14/docs/notes.md" && git -C "$LK14" add docs/notes.md && git -C "$LK14" commit -qm "admin: v1.0.9 DOING for nobody"
git -C "$LK14/.wt/item-v1.0.3" rebase -q main
git -C "$LK14/.wt/item-v1.0.3" rm -q docs/notes.md
git -C "$LK14/.wt/item-v1.0.3" commit -q --amend --no-edit
"$PO" -C "$LK14" --manifest "$LM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
expect "v0.247 land: a tip that also undoes the admin commit is not the stamped change" 6 '^land: REFUSED gate-1\.txt does not stamp the branch tip' -- -C "$LK14" --manifest "$LM" land 1.0.3
# The same state with an item commit under the tip: not an admin-only advance.
LK11=$TMP/land-k11
make_lrepo "$LK11"
echo nine >"$LK11/nine.txt" && git -C "$LK11" add nine.txt && git -C "$LK11" commit -qm "v1.0.9: Ninth"
git -C "$LK11/.wt/item-v1.0.3" rebase -q main
"$PO" -C "$LK11" --manifest "$LM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
expect "v0.247 land: a tip rebased over an item commit needs its own stamp" 6 '^land: REFUSED gate-1\.txt does not stamp the branch tip' -- -C "$LK11" --manifest "$LM" land 1.0.3

# ---- keep_prefixes: spec commits count as admin for that rule (v0.276) ----
# [land] keep_prefixes names subject prefixes whose commits count as admin for
# the rule above; the two path rules stay. Same fixtures, same stub gate.
LM_KEEP=$LD/keep.toml
sed '/^push = /a keep_prefixes = ["spec:"]' "$LM" >"$LM_KEEP"
LK20=$TMP/land-k20
land_kept "$LK20" "$LM_KEEP"
land_hook "$LK20" "spec: v1.0.9 a new row" docs/notes.md
out=$("$PO" -C "$LK20" --manifest "$LM_KEEP" land 1.0.3 2>"$LD/land-k20.err")
code=$?
mapfile -t order <"$LD/order"
stamped=${order[0]#stamp } && stamped=${stamped% tag=0}
landed=$(git -C "$LK20" rev-parse -q --verify 'v1.0.3^{commit}')
adv=$(git -C "$LK20" rev-parse --short main~2)
kept_line="land: main advanced by 1 admin or spec commit(s) during the stamp ($adv); rebased $(git -C "$LK20" rev-parse --short "$stamped") to $(git -C "$LK20" rev-parse --short "${landed:-HEAD}"), stamp kept"
[[ $code == 0 && $out == "land: OK v1.0.3 admin $(git -C "$LK20" rev-parse --short main) push ok" && ${#order[@]} == 2 && ${order[1]} == push* ]] &&
	[[ $(git -C "$LK20" log -3 --format=%s main | paste -sd '|' -) == 'admin: v1.0.3 DONE (tag v1.0.3)|v1.0.3: Third|spec: v1.0.9 a new row' ]] &&
	grep -qxF "$kept_line" "$LD/land-k20.err" && [[ $(grep -c '^land: OK' <<<"$out") == 1 ]] &&
	ok "v0.276 land: a spec commit landing during the stamp keeps the stamp and closes when keep_prefixes names spec:" || bad "v0.276 spec kept (exit $code)" "$out
want on stderr: $kept_line
$(cat "$LD/land-k20.err")
$(git -C "$LK20" log --oneline -5 main)"
printf '     note: %s\n     note: %s\n' "$(grep '^land: main advanced' "$LD/land-k20.err")" "$out"
git -C "$LK20" log --oneline -4 main | sed 's/^/     note: /'

LK21=$TMP/land-k21
land_kept "$LK21" "$LM"
land_hook "$LK21" "spec: v1.0.9 a new row" docs/notes.md
out=$("$PO" -C "$LK21" --manifest "$LM" land 1.0.3 2>"$LD/land-k21.err")
code=$?
kept_refused "v0.276 land: the same spec commit without keep_prefixes keeps today's refusal" "$LK21" "$LD/land-k21.err"

LK22=$TMP/land-k22
land_kept "$LK22" "$LM_KEEP"
land_hook "$LK22" "spec: the suite changes" tests/suite.sh
out=$("$PO" -C "$LK22" --manifest "$LM_KEEP" land 1.0.3 2>"$LD/land-k22.err")
code=$?
kept_refused "v0.276 land: a spec commit that touches a gate path keeps today's refusal" "$LK22" "$LD/land-k22.err"
grep -qE "the stamp is not kept: admin commit [0-9a-f]+ changes tests/suite\.sh, which the gate reads$" "$LD/land-k22.err" || bad "v0.276 gate path reason" "$(cat "$LD/land-k22.err")"

LK23=$TMP/land-k23
land_kept "$LK23" "$LM_KEEP"
land_hook "$LK23" "spec: main writes three.txt too" three.txt
out=$("$PO" -C "$LK23" --manifest "$LM_KEEP" land 1.0.3 2>"$LD/land-k23.err")
code=$?
kept_refused "v0.276 land: a spec commit that touches a path the item changes keeps today's refusal" "$LK23" "$LD/land-k23.err"

# A spec commit and then an item commit: the item commit breaks the rule.
LK24=$TMP/land-k24
land_kept "$LK24" "$LM_KEEP"
rm -f "$LD/gate.hook.ran"
cat >"$LD/gate.hook" <<EOF
if [ ! -e "$LD/gate.hook.ran" ]; then
	: >"$LD/gate.hook.ran"
	echo more >>"$LK24/docs/notes.md"
	git -C "$LK24" add -- docs/notes.md
	git -C "$LK24" commit -qm "spec: v1.0.9 a new row" -- docs/notes.md
	echo nine >"$LK24/nine.txt"
	git -C "$LK24" add -- nine.txt
	git -C "$LK24" commit -qm "v1.0.9: Ninth" -- nine.txt
fi
EOF
out=$("$PO" -C "$LK24" --manifest "$LM_KEEP" land 1.0.3 2>"$LD/land-k24.err")
code=$?
[[ $code == 5 && $out == 'land: CLOSE FAILED (exit 5) REBASE REQUIRED: item-v1.0.3 is 2 behind main'* ]] &&
	! git -C "$LK24" show-ref -q refs/tags/v1.0.3 && ! grep -q 'stamp kept' "$LD/land-k24.err" &&
	grep -qE "the stamp is not kept: [0-9a-f]+ is not an admin commit \(v1\.0\.9: Ninth\)$" "$LD/land-k24.err" &&
	ok "v0.276 land: an item commit among spec commits keeps today's refusal" || bad "v0.276 item among spec (exit $code)" "$out
$(cat "$LD/land-k24.err")"

LM_KBAD=$LD/keep-bad.toml
sed '/^push = /a keep_prefixes = "spec:"' "$LM" >"$LM_KBAD"
expect "v0.276 lint: a non-list keep_prefixes is refused" 2 'value must be an array' -- -C "$L9" --manifest "$LM_KBAD" land 1.0.3 --dry-run
LM_KEMPTY=$LD/keep-empty.toml
sed '/^push = /a keep_prefixes = ["spec:", ""]' "$LM" >"$LM_KEMPTY"
expect "v0.276 lint: an empty keep_prefixes entry is refused" 2 '\[land\] keep_prefixes: an entry must not be empty' -- -C "$L9" --manifest "$LM_KEMPTY" land 1.0.3 --dry-run

expect "v0.276 land --dry-run names the kept prefixes" 0 '^     main advance during the stamp: commits starting with spec: count as admin commits$' -- -C "$L9" --manifest "$LM_KEEP" land 1.0.3 --dry-run
