# shellcheck shell=bash
# shellcheck disable=SC2015 # ok/bad always return 0, so "A && ok || bad" is a true if/else here
# shellcheck disable=SC2034 # RUN_DONE is read by the EXIT trap; the fixtures' variables by the sections
# shellcheck disable=SC2154 # _want, ONLY_SET and KITROOT are set by tests/run.sh before any helper runs
# covers: tests/lib.sh
# tests/lib.sh (v0.250): the harness and the fixture functions that more than one part of the
# suite uses, sourced by tests/run.sh before anything else (a section file lists it in its
# "# needs:" line and never sources it itself); never run on its own. Moved here from
# tests/run.sh without a change of behaviour: the hermetic setup, the verdict helpers (ok,
# bad, block, expect), the good manifest, make_repo, and the helpers the section files use.
# Hermetic: no inherited GIT_* variable (an exported GIT_DIR — a git hook
# sets one — would point every `git -C <fixture>` below at that repository,
# making fixture branches and commits there), and no user or system git
# config (signing, hooks, default branch).
for v in $(compgen -e | grep '^GIT_'); do unset "$v"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

TMP=$(mktemp -d)
RUN_DONE=0
# v0.262: SUITE_ID tells this run's processes from those of another suite running at once
# (the zero-padded PID of this shell): a fixture that pgreps or pkills a sleep names it
# `sleep <n>.$SUITE_ID`, a duration no other run uses.
SUITE_ID=$(printf '%07d' $$)
trap 'rc=$?; rm -rf "$TMP"; if ((RUN_DONE == 0)); then printf "RUN-ABORTED\n"; exit "$((rc == 0 ? 1 : rc))"; fi' EXIT
# v0.239: no run here touches the host's stamp lock (a run inside a stamp has
# PO_STAMP_LOCK_HELD=1 from it; the lock's own cases set theirs).
# v0.253: PO_DISPLAY_LOCK_HELD stays set: a nested run-scoped needs it to know
# the display is already its own. The stamp-lock fixtures unset it themselves.
export PO_STAMP_LOCK=$TMP/po-stamp.lock
unset PO_STAMP_LOCK_HELD
export PROJECTS_FEED_CACHE_DIR="$TMP/pf-cache" # projects-feed state never lands in a real cache dir
export SNAPSHOT_DIR="$TMP/status-snap" SNAPSHOT_TTL=0 # v0.151: the producers never read a real snapshot, and none is reused unless a test sets a TTL
pass=0 fail=0 nblocks=0
# v0.250: every ok name is also appended, with the file the check lives in, to $OK_LOG; the file is
# a section file or private test file while it is sourced (section_begin), tests/run.sh otherwise.
# LOADED_UNITS lists the files section_begin sourced. A check in a subshell still reaches the log.
OK_LOG=${PO_TESTS_OK_LOG:-$TMP/ok-names.tsv} # PO_TESTS_OK_LOG keeps the log (how the ok-names fixture is made)
OK_UNIT=tests/run.sh
LOADED_UNITS=()
unset PO_TESTS_OK_LOG # a nested runner (the crash copies below) keeps its own log
: >"$OK_LOG"

ok() {
	pass=$((pass + 1))
	printf 'ok   %s\n' "$1"
	printf '%s\t%s\n' "$OK_UNIT" "$1" >>"$OK_LOG"
}
bad() {
	fail=$((fail + 1))
	printf 'FAIL %s\n' "$1"
	[[ -n ${2:-} ]] && printf '%s\n' "$2" | sed 's/^/     /'
}

# block <name> <cmd...>: run a multi-check block, feeding its verdict lines to
# ok/bad; a non-zero exit or a last line other than "BLOCK-END <name>" is bad.
block() {
	local name=$1 out code status label detail
	shift
	nblocks=$((nblocks + 1))
	# a block that outlives BLOCK_LIMIT seconds (default 600) is killed and reported as aborted (exit 143), never a hang
	out=$(
		"$@" 2>&1 <&0 &
		bp=$!
		sleep "${BLOCK_LIMIT:-600}" >/dev/null 2>&1 &
		sp=$!
		wait -n "$bp" "$sp"
		if kill -0 "$bp" 2>/dev/null; then # the limit passed first
			pkill -TERM -P "$bp"
			kill -TERM "$bp"
		fi
		wait "$bp"
		rc=$?
		kill "$sp" 2>/dev/null
		exit "$rc"
	)
	code=$?
	while IFS=$'\t' read -r status label detail; do
		case $status in
		ok) ok "$label" ;;
		FAIL) bad "$label" "$detail" ;;
		esac
	done <<<"$out"
	if ((code != 0)); then
		bad "$name aborted (exit $code)" "$(tail -n 5 <<<"$out")"
	elif [[ ${out##*$'\n'} != "BLOCK-END $name" ]]; then
		bad "$name aborted (no BLOCK-END marker)" "$(tail -n 5 <<<"$out")"
	fi
}

# expect <name> <exit> <stdout+stderr pattern> -- <po args...>
expect() {
	local name=$1 want=$2 pattern=$3 out code
	shift 4
	out=$("$PO" "$@" 2>&1)
	code=$?
	if [[ $code == "$want" ]] && grep -qE -- "$pattern" <<<"$out"; then
		ok "$name"
	else
		bad "$name (exit $code, want $want; pattern '$pattern')" "$out"
	fi
}

GOOD_MANIFEST='[versioning]
tag = "v{version}"   # comment after a string

[layout]
backlog = "docs/BACKLOG.md"
specs_dir = "docs/backlog"
worktrees = ".wt"
branch = "item-v{version}"
'

# A repo with a backlog table and spec headings, on main.
#
# The fixture's items are a contract; about 20 checks read these four words:
#   v1.0.1  DONE    tagged v1.0.2 with v1.0.2. Its item branch and worktree are what
#                   prune removes as merged (the "prune plans merged, clean,
#                   unprotected work only" and "prune --commit removed ..." checks).
#   v1.0.2  DONE    "status reads DOING and held items from headings" (no DOING on
#                   v1.0.2, tag v1.0.2); the dirty item-v1.0.2 worktree prune keeps;
#                   the near-miss, ignored-file and rebase cases of the prune block.
#   v1.0.3  DOING   the one open item: "good manifest parses" (DOING (1)), the status
#                   and prune "open item (DOING v1.0.3)" checks, and every case that
#                   opens a worktree on item-v1.0.3 and stamps, reports or closes it
#                   (stamp, report, evidence, idle, landed and lock blocks).
#   v1.0.4  PAUSED  the held item: "status reads DOING and held items ..." (line
#                   `v1.0.4    PAUSED  Fourth`), "prune keeps open items ..." and
#                   "prune --commit kept everything ..." (its branch survives).
# The check "fixture: make_repo holds v1.0.1 DONE, ..." fails when any status here
# changes. Rule: a new check that needs another status builds its own repo (or
# appends to a copy, as the near-miss and idle blocks do); it never edits make_repo.
make_repo() {
	local dir=$1
	git init -q -b main "$dir"
	git -C "$dir" config user.name t
	git -C "$dir" config user.email t@example.invalid
	mkdir -p "$dir/docs/backlog"
	cat >"$dir/docs/BACKLOG.md" <<'EOF'
# Backlog

| Item | Title | Status | Spec |
|---|---|---|---|
| v1.0.1 | First | DONE | backlog/v1.md |
| v1.0.2 | Second | DONE | backlog/v1.md |
EOF
	cat >"$dir/docs/backlog/v1.md" <<'EOF'
## v1.0.1 — First — DONE
## v1.0.2 — Second — DONE (investigation — see notes)
## v1.0.3 — Third — DOING
## v1.0.4 — Fourth — PAUSED
EOF
	printf '%s' "$GOOD_MANIFEST" >"$dir/po.toml"
	git -C "$dir" add -A
	git -C "$dir" commit -qm init
	git -C "$dir" tag v1.0.2
}


# stamp_manifest <leg>...: the good manifest plus a gate, each leg as
# "name=command"; COUNT_CMD overrides the test count command, PREPARE is
# the raw value of [stamp] prepare, TEST_FILES and TEST_DEF those of
# [stamp] test_files and test_def, EVIDENCE the raw value of [stamp] evidence.
stamp_manifest() {
	local leg
	{
		printf '%s' "$GOOD_MANIFEST"
		[[ -z ${PREPARE:-}${SLOW_AFTER:-}${TEST_FILES:-}${TEST_DEF:-}${EVIDENCE:-} ]] || printf '[stamp]\n'
		[[ -z ${EVIDENCE:-} ]] || printf 'evidence = %s\n' "$EVIDENCE"
		[[ -z ${PREPARE:-} ]] || printf 'prepare = %s\n' "$PREPARE"
		[[ -z ${SLOW_AFTER:-} ]] || printf 'slow_after = %s\n' "$SLOW_AFTER"
		[[ -z ${TEST_FILES:-} ]] || printf 'test_files = %s\n' "$TEST_FILES"
		[[ -z ${TEST_DEF:-} ]] || printf 'test_def = %s\n' "$TEST_DEF"
		printf '[gate]\ntest_count_cmd = "%s"\n' "${COUNT_CMD:-sh ./fake-test.sh 2>&1}"
		[[ -z ${SENTINEL:-} ]] || printf 'run_sentinel = "required"\n'
		[[ -z ${TEST_FORMAT:-} ]] || printf 'test_format = "%s"\n' "$TEST_FORMAT"
		[[ -z ${DRAIN:-} ]] || printf 'drain_secs = %s\n' "$DRAIN"
		[[ -z ${SCOPE:-} ]] || printf 'scope = %s\n' "$SCOPE"
		printf '[gate.legs]\n'
		for leg; do printf '%s = "%s"\n' "${leg%%=*}" "${leg#*=}"; done
	} >"$TMP/s.toml"
}
state() {
	git -C "$1" status --porcelain --untracked-files=all
	git -C "$S" for-each-ref
	git -C "$S" worktree list --porcelain
}

# make_lrepo <dir> [behind]: make_brepo's backlog plus a CHANGELOG.md, the
# v1.0.3 branch one item commit with a passing stamp; with `behind`, main
# then moves on by one commit (the branch needs a rebase).
make_lrepo() {
	local dir=$1
	git init -q -b main "$dir"
	git -C "$dir" config user.name "Boundary PO"
	git -C "$dir" config user.email po@example.invalid
	mkdir -p "$dir/docs/backlog"
	cat >"$dir/docs/BACKLOG.md" <<'EOF'
# Backlog

Epic one — **v1.0.3 DOING; spec backlog/v1.md** · E0 — v1.0.2 DONE (tag v1.0.2).

| Item | Title | Status |
|---|---|---|
| v1.0.1 | First | DONE |
| v1.0.3 | Third | DOING |
EOF
	cat >"$dir/docs/backlog/v1.md" <<'EOF'
# v1 specs

## v1.0.1 — First — DONE

## v1.0.2 — Second — DONE (no bump)

## v1.0.3 — Third — DOING

Body of three.
EOF
	printf '# Changelog\n\n## Unreleased\n\n### An older entry (v1.0.2)\n\n- the second thing.\n\n## Release 1 (2026-01-01): first\n\n- the first thing.\n' >"$dir/CHANGELOG.md"
	git -C "$dir" add -A
	git -C "$dir" commit -qm init
	git -C "$dir" tag v1.0.2
	git -C "$dir" worktree add -q "$dir/.wt/item-v1.0.3" -b item-v1.0.3
	echo three >"$dir/.wt/item-v1.0.3/three.txt"
	git -C "$dir/.wt/item-v1.0.3" add three.txt
	git -C "$dir/.wt/item-v1.0.3" commit -qm "v1.0.3: Third"
	"$PO" -C "$dir/.wt/item-v1.0.3" --manifest "$LM" stamp >/dev/null 2>&1
	if [[ ${2:-} == behind ]]; then
		echo other >"$dir/other.txt"
		git -C "$dir" add other.txt
		git -C "$dir" commit -qm "admin: main moves on"
	fi
	: >"$LD/order"
	rm -f "$LD/gate.fail" "$LD/gate.hook" "$LD/push.fail" "$LD/push.say"
}

# wait_for <tries> <command...>: run the command every 0.1 s until it succeeds (0), or
# give up after <tries> tries (1). A fixture syncs on what it waits for, never on a sleep.
wait_for() {
	local n=$1 _
	shift
	for _ in $(seq 1 "$n"); do
		"$@" && return 0
		sleep 0.1
	done
	return 1
}
# $HOLD <file>: a gate leg that runs until <file> exists (60 s at most), so a fixture ends
# a holder's stamp when it is ready, not after a guessed number of seconds. Its own name,
# not $TMP/...: a fixture rerun with a TMP of its own (99-v0.253) still finds it.
HOLD=$TMP/hold.sh
# shellcheck disable=SC2016 # the expansions are the script's own
printf '%s\n' 'i=0' 'while [ ! -e "$1" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done' >"$HOLD"
ago() { printf '@%s' $(($(date +%s) - $1)); } # a touch -d / git date, <seconds> ago
# The table ends at the first blank line; failed stamps' tails follow it.
# It reads all its input, so the writer never sees a closed pipe.
table() { awk 'done { next } /^$/ { done = 1; next } { print }'; }
adopter_block() { awk -v p="$1" '$1 == "adopter" { on = ($2 == p) } on' <<<"$out"; }

# v0.250: section files. A section file (tests/test-*.sh) or a private test file is sourced by
# tests/run.sh between section_begin and section_end; with --only it is sourced only when it is
# named or a named file's "# needs:" line names it (only_wanted). The smoke set, the blocks of
# tests/run.sh itself, is never gated.
#
# only_wanted <file>...: with --only, every file named and, in turn, every file a wanted
# section or private file's "# needs:" lines name, one repo-relative path per line.
only_wanted() {
	local -A seen=()
	local -a todo=("$@")
	local f n
	while ((${#todo[@]} > 0)); do
		f=${todo[0]}
		todo=("${todo[@]:1}")
		[[ -z ${seen[$f]:-} ]] || continue
		seen[$f]=1
		printf '%s\n' "$f"
		[[ $f == private/tests.d/* || $f == tests/test-*.sh ]] && [[ -f $KITROOT/$f ]] || continue
		for n in $(head -n 30 "$KITROOT/$f" | sed -n 's/^# needs: //p'); do todo+=("$n"); done
	done
}
# section_wanted <file>: true without --only, or when the file is in the wanted set.
section_wanted() {
	((ONLY_SET == 0)) || grep -qxF "$1" <<<"$_want"
}
# section_begin <file>: true when the file is to be sourced, now attributed its checks.
section_begin() {
	section_wanted "$1" || return 1
	OK_UNIT=$1
	LOADED_UNITS+=("$1")
}
section_end() { OK_UNIT=tests/run.sh; }
# sections_audit [<kit root>]: one line for each section file (tests/test-*.sh) that lacks a
# "# covers:" line (the fast tier would run it in every stamp) or a "# needs: tests/lib.sh"
# line (what it relies on is not declared); exit 1 when there is any.
sections_audit() {
	local kit=${1:-$KITROOT} f rel bad=0 head
	for f in "$kit"/tests/test-*.sh; do
		[[ -f $f ]] || continue
		rel=tests/${f##*/}
		head=$(head -n 30 "$f")
		grep -qE '^[[:space:]]*(#|//|--)[[:space:]]*covers:[[:space:]]*[^[:space:]]' <<<"$head" || { printf '%s: no "# covers:" line\n' "$rel"; bad=1; }
		grep -qE '^# needs:.*(^|[[:space:]])tests/lib\.sh([[:space:]]|$)' <<<"$head" || { printf '%s: no "# needs: tests/lib.sh" line\n' "$rel"; bad=1; }
	done
	((bad == 0))
}
