# shellcheck shell=bash
# shellcheck disable=SC2015 # ok/bad always return 0, so "A && ok || bad" is a true if/else here
# covers: lib/po/stamp.sh lib/po/manifest.sh lib/po/events.sh lib/po/close.sh lib/po/land.sh lib/po/release.sh lib/po/status.sh bin/po po.toml README.md AGENTS.md tests/lib.sh
# needs: tests/lib.sh
# test-tiered-gate.sh: sourced by tests/run.sh, after the sections of tests/run.sh before it; it uses ok, bad, block, expect, table and adopter_block from tests/lib.sh; $KH, the fake home the adopter section of tests/run.sh builds, and $PO.
# Never run on its own.
# ---- tiered gate (v0.182): po stamp --tier fast|full, # covers: lines, full at close/land/release ----
# A fixture repo whose [stamp] test_files are t/suite.sh and the files of t/d/; the fake suite
# records the units it was given in $TG/args and passes one check per unit, so the count says how
# many units ran. Units: t/suite.sh covers lib/, a.sh covers lib/x.sh, b.sh covers lib/ (a // leader), c.sh has no covers
# line, d.sh covers etc/thing (a -- leader). The full suite is all five.
TG=$TMP/tier
mkdir -p "$TG"
# helper
cat >"$TG/suite.sh" <<EOF
printf '%s\n' "\$*" >"$TG/args"
echo "test result: ok. \$# passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s"
EOF
TG_FULL='t/suite.sh t/d/a.sh t/d/b.sh t/d/c.sh t/d/d.sh'
# tier_manifest <file> [tier=<v>] [fast=0] [always=<toml array>] [ignore=<toml array>] [command=<v>]
tier_manifest() {
	local f=$1 tier='' fast=1 always='["t/suite.sh"]' ignore='["CHANGELOG.md", "docs/"]' command="sh $TG/suite.sh {selected}" a
	shift
	for a; do
		case $a in
		tier=*) tier=${a#tier=} ;;
		fast=*) fast=${a#fast=} ;;
		always=*) always=${a#always=} ;;
		ignore=*) ignore=${a#ignore=} ;;
		command=*) command=${a#command=} ;;
		esac
	done
	{
		printf '[gate.legs]\nlint = "true"\ntest = "sh %s/suite.sh %s"\n\n' "$TG" "$TG_FULL"
		printf '[versioning]\ntag = "v{version}"\nitem_commit = "v{version}: {title}"\nadmin_prefix = "admin:"\ninsert_segment = 4\n\n'
		printf '[layout]\nbacklog = "docs/BACKLOG.md"\nspecs_dir = "docs/backlog"\nworktrees = ".wt"\nbranch = "item-v{version}"\n\n'
		printf '[close]\nmemory = true\n\n'
		printf '[stamp]\ntest_files = ["t/suite.sh", "t/d/"]\ntest_def = "^ok "\n'
		[[ -z $tier ]] || printf 'tier = "%s"\n' "$tier"
		if ((fast)); then
			printf '\n[stamp.fast]\ncommand = "%s"\n' "$command"
			[[ $always == none ]] || printf 'always = %s\n' "$always"
			[[ $ignore == none ]] || printf 'ignore = %s\n' "$ignore"
		fi
	} >"$f"
}
# make_trepo <dir>: main with the units, lib/ and etc/, tag v1.0.2, and the v1.0.3 branch one item
# commit that changes lib/x.sh, in .wt/item-v1.0.3; no stamp yet.
make_trepo() {
	local dir=$1
	git init -q -b main "$dir"
	git -C "$dir" config user.name "Boundary PO"
	git -C "$dir" config user.email po@example.invalid
	mkdir -p "$dir/docs/backlog" "$dir/t/d" "$dir/lib" "$dir/etc"
	printf '# Backlog\n\nEpic one — **v1.0.3 DOING; spec backlog/v1.md** · E0 — v1.0.2 DONE (tag v1.0.2).\n\n| Item | Title | Status |\n|---|---|---|\n| v1.0.1 | First | DONE |\n| v1.0.3 | Third | DOING |\n' >"$dir/docs/BACKLOG.md"
	printf '# v1 specs\n\n## v1.0.1 — First — DONE\n\n## v1.0.2 — Second — DONE (no bump)\n\n## v1.0.3 — Third — DOING\n\nBody of three.\n' >"$dir/docs/backlog/v1.md"
	printf '# Changelog\n\n## Unreleased\n\n## Release 1 (2026-01-01): first\n\n### First (v1.0.1)\n\n- the first thing.\n' >"$dir/CHANGELOG.md"
	printf '# the suite\n# covers: lib/\nok one\n' >"$dir/t/suite.sh"
	printf '# unit a\n# covers: lib/x.sh\nok a\n' >"$dir/t/d/a.sh"
	printf '# unit b\n  // covers: lib/\nok b\n' >"$dir/t/d/b.sh"
	printf '# unit c, no covers line\nok c\n' >"$dir/t/d/c.sh"
	printf -- '-- unit d\n-- covers: etc/thing\nok d\n' >"$dir/t/d/d.sh"
	echo x >"$dir/lib/x.sh"
	echo y >"$dir/lib/y.sh"
	echo thing >"$dir/etc/thing"
	git -C "$dir" add -A
	git -C "$dir" commit -qm init
	git -C "$dir" tag v1.0.2
	git -C "$dir" worktree add -q "$dir/.wt/item-v1.0.3" -b item-v1.0.3
	echo x2 >"$dir/.wt/item-v1.0.3/lib/x.sh"
	git -C "$dir/.wt/item-v1.0.3" commit -qam "v1.0.3: Third"
}
TR=$TMP/tier-1
TW=$TR/.wt/item-v1.0.3
make_trepo "$TR"
TM=$TG/tier.toml && tier_manifest "$TM" tier=fast
TM_PLAIN=$TG/plain.toml && tier_manifest "$TM_PLAIN"
tstamp() { "$PO" -C "$TW" --manifest "${TMF:-$TM}" stamp "$@" 2>/dev/null; }
tier_line() { grep '^tier:' <<<"$1"; }

# 1: the item changes only lib/x.sh: a.sh and b.sh cover it, c.sh has no line (runs always), the
# always unit; no full stamp on record yet, then the denominator is the newest full stamp's count.
out=$(tstamp)
[[ $(cat "$TG/args") == 't/suite.sh t/d/a.sh t/d/b.sh t/d/c.sh' && $(tier_line "$out") == 'tier: fast, 4 checks, no full count on record' ]] &&
	grep -q '^gate PASS: lint/test   tests 4 passed$' <<<"$out" &&
	ok "tier: a fast stamp runs the units that cover the changed file, the unmapped units and the always set, in test_files order" ||
	bad "tier fast selection" "$out"$'\n--- args\n'"$(cat "$TG/args")"
out=$(tstamp --tier full)
[[ $(cat "$TG/args") == "$TG_FULL" && $(tier_line "$out") == 'tier: full' ]] &&
	ok "tier: --tier full runs the manifest's own test command and names the tier" || bad "tier full" "$out"
out=$(tstamp)
[[ $(tier_line "$out") == 'tier: fast, 4 of 5 checks' ]] &&
	ok "tier: a fast stamp names its count of the newest full stamp's checks" || bad "tier denominator" "$out"
awk '/^diffstat vs/ { d = NR } /^tests vs/ { v = NR } /^flag:/ { f = NR } /^tier:/ { t = NR } END { exit !(d && v && f && t == f + 1 && t == NR) }' <<<"$out" &&
	ok "tier: the tier line follows the diffstat, tests-vs-merge-base and flag lines" || bad "tier line place" "$out"

# 2: a changed path no unit covers falls back to full and says which.
echo other >"$TW/etc/other"
out=$(tstamp)
[[ $(cat "$TG/args") == "$TG_FULL" && $(tier_line "$out") == 'tier: full (fast fell back: etc/other is covered by no test)' ]] &&
	ok "tier: an unmapped changed file (untracked too) makes the fast stamp run full and name the file" || bad "tier fallback" "$out"
rm -f "$TW/etc/other"

# 3: a changed test file is selected itself, whatever it covers.
echo 'ok d2' >>"$TW/t/d/d.sh"
out=$(tstamp)
[[ $(cat "$TG/args") == 't/suite.sh t/d/a.sh t/d/b.sh t/d/c.sh t/d/d.sh' ]] &&
	ok "tier: a changed test file is selected and runs whole" || bad "tier changed unit" "$out"$'\n--- args\n'"$(cat "$TG/args")"
git -C "$TW" checkout -q -- t/d/d.sh

# 4: an ignored path selects nothing and does not fall back; with no always set, nothing selected
# falls back.
git -C "$TW" reset -q --hard main
echo note >>"$TW/CHANGELOG.md"
echo note >"$TW/docs/notes.md"
out=$(tstamp)
[[ $(cat "$TG/args") == 't/suite.sh t/d/c.sh' && $(tier_line "$out") == 'tier: fast, 2 of 5 checks' ]] &&
	ok "tier: ignored paths (a file and a dir/ prefix) select nothing and do not fall back" || bad "tier ignore" "$out"$'\n--- args\n'"$(cat "$TG/args")"
git -C "$TW" checkout -q -- CHANGELOG.md && rm -f "$TW/docs/notes.md"
printf '# unit c, now mapped\n# covers: lib/y.sh\nok c\n' >"$TR/t/d/c.sh"
git -C "$TR" commit -qam "admin: c is mapped" && git -C "$TW" reset -q --hard main
echo note >>"$TW/CHANGELOG.md"
tier_manifest "$TG/noalways.toml" tier=fast always=none
out=$(TMF=$TG/noalways.toml tstamp)
[[ $(cat "$TG/args") == "$TG_FULL" && $(tier_line "$out") == 'tier: full (fast fell back: no test selected)' ]] &&
	ok "tier: an empty selection falls back to full" || bad "tier empty selection" "$out"
git -C "$TW" checkout -q -- CHANGELOG.md
echo x3 >"$TW/lib/x.sh" && git -C "$TW" commit -qam "v1.0.3: Third"

# 5: without the key and the flag the block has no tier line (the byte-identical pin of the stamp
# section above is the proof for a manifest without [stamp.fast]).
out=$(TMF=$TM_PLAIN tstamp)
[[ -z $(tier_line "$out") && $(cat "$TG/args") == "$TG_FULL" ]] &&
	ok "tier: no [stamp] tier and no --tier: a full run and no tier line" || bad "tier default" "$out"
out=$(TMF=$TM_PLAIN tstamp --tier fast)
[[ $(tier_line "$out") == 'tier: fast, 3 of 5 checks' ]] && ok "tier: --tier fast overrides a manifest without [stamp] tier" || bad "tier flag fast" "$out"

# 6: the fast stamp's event says so; po events marks it; --trend counts full stamps only.
ev=$(git -C "$TR" rev-parse --path-format=absolute --git-common-dir)/po-events.jsonl
grep '"kind":"stamp"' "$ev" | tail -n 1 | grep -qE '"tests":3,"tier":"fast",' &&
	ok "tier: a fast stamp's event carries \"tier\":\"fast\" after tests" || bad "tier event" "$(tail -n 2 "$ev")"
grep '"kind":"stamp"' "$ev" | sed -n 2p | grep -q '"tests":5,"load1":' &&
	ok "tier: a full stamp's event is unchanged (no tier key)" || bad "tier full event" "$(cat "$ev")"
out=$("$PO" -C "$TR" --manifest "$TM" events 2>&1)
grep -qE '^[0-9-]+ [0-9:]+ [A-Z+0-9-]+ +stamp +1\.0\.3 +tier-1 +pass +[^ ]+ +[0-9]+s fast ' <<<"$out" &&
	ok "tier: po events prints fast after a fast stamp's time" || bad "tier events table" "$out"
TE=$TMP/tier-ev && git init -q -b main "$TE"
{
	printf '{"time":"2026-11-10T10:00:00Z","kind":"stamp","item":"1.0","project":"tier-ev","result":"pass","agent":"a","legs":[{"name":"test","result":"pass","seconds":100}],"seconds":110,"tests":10,"load1":1.0,"detail":""}\n'
	printf '{"time":"2026-11-10T11:00:00Z","kind":"stamp","item":"1.1","project":"tier-ev","result":"pass","agent":"a","legs":[{"name":"test","result":"pass","seconds":10}],"seconds":12,"tests":3,"tier":"fast","load1":1.0,"detail":""}\n'
} >"$TE/.git/po-events.jsonl"
out=$(PO_EVENTS_NOW=$(date -u -d 2026-11-11 +%s) "$PO" -C "$TE" --manifest "$TM" events --trend --days 30 --json 2>&1)
grep -q '"day":"2026-11-10","stamps":1,"tests":10,"test_leg":100' <<<"$out" &&
	ok "tier: po events --trend skips fast stamps (one full stamp of 10, one fast of 3: 1 stamp, 10, its test leg)" || bad "tier trend" "$out"

# 7: po close wants a full stamp at the tip; a newer fast one beside it is fine.
rm -f "$TW"/gate-*.txt
tstamp >/dev/null
out=$("$PO" -C "$TR" --manifest "$TM" close 1.0.3 2>&1)
[[ $? == 6 && $out == *'gate-1.txt is a fast stamp; run po stamp --tier full in .wt/item-v1.0.3 (po land does this)'* ]] &&
	ok "tier: po close with only a fast stamp is refused (6) and names the command" || bad "tier close fast only" "$out"
tstamp --tier full >/dev/null && tstamp >/dev/null
out=$("$PO" -C "$TR" --manifest "$TM" close 1.0.3 2>&1)
[[ $? == 0 && -f $TW/gate-3.txt ]] && ok "tier: po close reuses a full stamp at the tip under a newer fast one" || bad "tier close reuse" "$out"
echo x4 >"$TW/lib/x.sh" && git -C "$TW" commit -q --amend -am "v1.0.3: Third"
tstamp >/dev/null
out=$("$PO" -C "$TR" --manifest "$TM" close 1.0.3 2>&1)
[[ $? == 6 && $out == *'gate-2.txt does not stamp the branch tip'* ]] &&
	ok "tier: po close refuses a stale full stamp with the usual message, a newer fast one notwithstanding" || bad "tier close stale full" "$out"

# 8: po land: the dev's fast stamp at the tip is evidence, the land stamps full.
"$PO" -C "$TR" --manifest "$TM" land record 1.0.3 --spec-met --by dante >/dev/null 2>&1
out=$("$PO" -C "$TR" --manifest "$TM" land 1.0.3 --dry-run 2>&1)
grep -q 'stamp *ok' <<<"$out" && grep -qE '9\. stamp: would run lint/test \(full\) in \.wt/item-v1\.0\.3$' <<<"$out" &&
	ok "tier: land --dry-run accepts a fast stamp at the tip and plans a full stamp" || bad "tier land dry fast" "$out"
tstamp --tier full >/dev/null && tstamp >/dev/null
out=$("$PO" -C "$TR" --manifest "$TM" land 1.0.3 --dry-run 2>&1)
grep -q '9\. stamp: not needed (gate-5\.txt names the tip)' <<<"$out" &&
	ok "tier: land --dry-run needs no stamp when a full stamp names the tip (a newer fast one notwithstanding)" || bad "tier land dry full" "$out"
rm -f "$TW/gate-5.txt" "$TW/gate-6.txt"
tstamp >/dev/null
: >"$TG/args"
printf 'Memory: nothing new learned\n' >"$TG/report.md"
"$PO" -C "$TR" --manifest "$TM" land record 1.0.3 --spec-met --by dante --report-file "$TG/report.md" >/dev/null 2>&1
out=$("$PO" -C "$TR" --manifest "$TM" land 1.0.3 2>&1)
code=$?
[[ $code == 0 && $(cat "$TG/args") == "$TG_FULL" ]] && git -C "$TR" rev-parse -q --verify refs/tags/v1.0.3 >/dev/null &&
	grep '"kind":"stamp"' "$ev" | tail -n 1 | grep -q '"agent":.*"tests":5,"load1"' &&
	ok "tier: po land runs the full tier (the manifest's default is fast) and closes on it" || bad "tier land (exit $code)" "$out"$'\n--- args\n'"$(cat "$TG/args")"

# 9: po release <N> --write wants a full stamp at main's tip in the main checkout.
out=$("$PO" -C "$TR" --manifest "$TM" release 1 --write 2>&1)
[[ $? == 6 && $out == *"release-1 needs a full stamp at $(git -C "$TR" rev-parse --short main): run po stamp --tier full in $TR"* ]] &&
	ok "tier: release --write refuses without a full stamp at main's tip" || bad "tier release refuse" "$out"
"$PO" -C "$TR" --manifest "$TM" stamp --tier full >/dev/null 2>&1
"$PO" -C "$TR" --manifest "$TM" stamp >/dev/null 2>&1
out=$("$PO" -C "$TR" --manifest "$TM" release 1 --write 2>&1)
code=$?
[[ $code == 0 ]] && grep -q '^### Setup after install' "$TR/CHANGELOG.md" &&
	ok "tier: release --write runs with a full stamp at main's tip (a newer fast one notwithstanding)" || bad "tier release ok" "$out"
git -C "$TR" checkout -q -- CHANGELOG.md
git -C "$TR" commit -q --allow-empty -m "admin: main moves on"
out=$("$PO" -C "$TR" --manifest "$TM" release 1 --write 2>&1)
[[ $? == 6 && $out == *'needs a full stamp at'* ]] && ok "tier: release --write refuses a full stamp of an older main tip" || bad "tier release stale" "$out"

# 10: the keys are checked: --tier fast needs [stamp.fast] command; tier is fast or full; the
# command names {selected}; po doctor offers the keys.
tier_manifest "$TG/nofast.toml" fast=0
out=$("$PO" -C "$TR" --manifest "$TG/nofast.toml" stamp --tier fast 2>&1)
[[ $? == 2 && $out == *'[stamp.fast] command is needed for the fast tier'* ]] && ok "tier: --tier fast without [stamp.fast] command is exit 2" || bad "tier no command" "$out"
out=$("$PO" -C "$TR" --manifest "$TG/nofast.toml" release 1 --write 2>&1)
[[ $out != *'needs a full stamp'* ]] && ok "tier: a project without [stamp] tier or [stamp.fast] releases as before" || bad "tier release not opted in" "$out"
tier_manifest "$TG/badtier.toml" tier=medium
expect "tier: [stamp] tier other than fast or full is exit 2" 2 'tier must be "fast" or "full"' -- -C "$TR" --manifest "$TG/badtier.toml" status
tier_manifest "$TG/nosel.toml" command="sh $TG/suite.sh"
expect "tier: [stamp.fast] command without {selected} is exit 2" 2 'command must contain \{selected\}' -- -C "$TR" --manifest "$TG/nosel.toml" status
expect "tier: --tier takes fast or full" 1 "stamp: --tier must be fast or full" -- -C "$TR" --manifest "$TM" stamp --tier half
out=$(HOME=$KH "$PO" doctor 2>&1)
adopter_block "$KH/ad1" | grep -q '^  adopt  *\[stamp\] tier$' && adopter_block "$KH/ad1" | grep -q '^  adopt  *\[stamp.fast\] command$' &&
	ok "tier: doctor offers [stamp] tier and [stamp.fast] command" || bad "tier doctor" "$out"
