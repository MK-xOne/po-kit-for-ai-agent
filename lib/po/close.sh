# shellcheck shell=bash
# po close <version> [--commit] — the closing boundary of an item.
#
# Pre-flight, read-only, every check before any write:
#   - every backlog source on main says the item is DOING, and no item's
#     sources disagree (exit 3);
#   - its branch is exactly one item-format commit on top of main, or no
#     commit at all (a no-change item: its worktree clean too) (6);
#   - main is an ancestor of the branch, i.e. po fresh passes (5);
#   - the highest gate-<n>.txt in its worktree names the branch tip, clean
#     (dirty 0), gate PASS (6); from po land only (v0.247), it may name the
#     commit the tip was rebased from over admin commits (fresh.sh's rule);
#   - its tag, and the --next item's branch, tag and worktree, are free (6).
# Then, with --commit, in order: fast-forward main to the branch; tag the
# tip (by default a bare lightweight tag — written with update-ref, so tag.gpgSign
# and the like never turn it into a signed or annotated one; with [versioning]
# tag_style = "annotated", `git tag -a`, signing as git's config says); the backlog
# edits; the admin commit, its author from git's own config; the --next
# item's branch and worktree at the admin commit; the closed item's stamp
# files, worktree (`git worktree remove`, never --force) and branch.
# A no-change item (no commit on the branch, the stamp naming main's tip)
# skips the fast-forward: the admin commit comes first and the tag goes on it
# (annotated: "<tag>: <title> (no change needed)").
# A [hooks] on_close command then runs (exit 7 when it fails; the boundary
# stands). An optional [close] checklist = ["line", ...] is printed after a
# complete --commit boundary (before the hook); with --run-checklist each
# non-blank line also runs, one `sh -c` each, and a failure is exit 7 once all
# have run. Without --commit the whole plan is printed, admin message included, and
# nothing changes. Never pushes.
# With [close] require_setup = true the item's spec must hold a "Setup after
# install" section (setup.sh; exit 6 without it, unless the item was founded
# before the key was on); --commit records its steps as open (exit 7, the
# boundary standing, when they cannot be written).
# --changelog-file <f> (v0.181): the file's text becomes one more planned edit
# of the same admin commit, inserted into [close] changelog right under the
# line [close] changelog_heading (default "## Unreleased"; the heading and the
# block go before the file's first "## " heading when it is missing), one blank
# line each side. Refused (6) without the key, when the file does not exist at
# the tip, or when the changelog already has the block's first line verbatim.
# Without the flag the close behaves exactly as before.

po_close_usage() {
	po_usage_die "usage: po close <version> [--next <version> [--next-title <title>] [--for <name>]] [--also-done <version>]... [--body-file <file>] [--changelog-file <file>] [--run-checklist] [--commit]"
}

po_cmd_close() {
	local commit=0 runlist=0 version='' next='' next_title='' for_name='' body_file='' changelog_file='' x
	local -a also=()
	while (($# > 0)); do
		case $1 in
		--commit) commit=1 ;;
		--run-checklist) runlist=1 ;;
		--next | --next-title | --also-done | --for | --body-file | --changelog-file)
			(($# >= 2)) || po_usage_die "close: $1 needs a value"
			case $1 in
			--next) next=$(po_version_arg close "$2") ;;
			--next-title) next_title=$2 ;;
			--also-done) also+=("$(po_version_arg close "$2")") ;;
			--for) for_name=$2 ;;
			--body-file) body_file=$2 ;;
			--changelog-file) changelog_file=$2 ;;
			esac
			shift
			;;
		-*) po_usage_die "close: unknown argument '$1'" ;;
		*)
			[[ -z $version ]] || po_close_usage
			version=$(po_version_arg close "$1")
			;;
		esac
		shift
	done
	[[ -n $version ]] || po_close_usage
	[[ -z $next_title || -n $next ]] || po_usage_die "close: --next-title needs --next"
	[[ -z $for_name || -n $next ]] || po_usage_die "close: --for names who the --next item is for; it needs --next"
	[[ -z $for_name || $for_name != *[$'\t\n\r']* ]] || po_usage_die "close: --for must be one line"
	[[ -z $next_title ]] || po_check_title "$next_title"
	((runlist == 0)) || [[ -n ${PO_MANIFEST[close.checklist]:-} ]] || po_usage_die "close: --run-checklist needs a [close] checklist in the manifest"
	[[ -z $body_file || -f $body_file ]] || po_usage_die "close: --body-file $body_file is not a file"
	[[ -z $body_file ]] || body_file=$(readlink -f -- "$body_file")
	[[ -z $changelog_file || -f $changelog_file ]] || po_usage_die "close: --changelog-file $changelog_file is not a file"
	[[ -z $changelog_file ]] || changelog_file=$(readlink -f -- "$changelog_file")
	[[ -z $changelog_file || -n ${PO_MANIFEST[close.changelog]+x} ]] ||
		po_refuse "--changelog-file needs [close] changelog (the changelog's path) in the manifest"

	local main ttpl btpl tag branch mtip tip
	main=$(po_get layout.main)
	ttpl=$(po_get versioning.tag)
	btpl=$(po_get layout.branch)
	tag=$(po_fill "$ttpl" "$version")
	branch=$(po_fill "$btpl" "$version")
	mtip=$(git rev-parse -q --verify "refs/heads/$main^{commit}") ||
		po_die "no branch '$main' (manifest [layout] main)"
	po_backlog_load

	# The backlog: consistent, and the item DOING.
	local conflicts
	conflicts=$(po_backlog_conflicts)
	[[ -z $conflicts ]] || po_conflict "the backlog disagrees with itself (run po status): ${conflicts//$'\t'/ }"
	po_item_is "$version" DOING ||
		po_refuse "$tag is ${PO_ITEM_SAYS:-recorded by no backlog source}, not DOING"
	local title
	title=$(po_item_title "$version")

	# The branch: one item commit on main, or none (a no-change item: the
	# stamp then says the change was not needed, and the tag goes on the
	# admin commit).
	tip=$(git rev-parse -q --verify "refs/heads/$branch^{commit}") || po_refuse "no branch $branch"
	local n subject parents nochange=0
	n=$(git rev-list --count "$mtip..$tip")
	if ((n == 0)); then
		nochange=1
		subject='(no commit: no change needed)'
	else
		((n == 1)) || po_refuse "$branch has $n commits main lacks; one item = one commit"
		subject=$(git log -1 --format=%s "$tip")
		parents=$(git log -1 --format=%P "$tip")
		[[ $parents != *' '* ]] || po_refuse "$branch's commit is a merge"
		[[ $(po_fresh_item_version "$subject") == "$version" ]] ||
			po_refuse "$branch's commit is not in item form ($(po_get versioning.item_commit) for $version): $subject"
	fi

	# Fresh: main is an ancestor of the branch.
	local fresh_out fresh_code=0
	fresh_out=$(po_cmd_fresh "$version" 2>&1) || fresh_code=$?
	if ((fresh_code != 0)); then
		printf '%s\n' "$fresh_out"
		((fresh_code == 5)) && exit 5
		po_die "po fresh $version failed (exit $fresh_code)"
	fi

	# The evidence: the newest full stamp in the item's worktree names the
	# tip; a fast stamp (v0.182) is never evidence for the boundary.
	local i wt='' f stamp='' newest block
	for i in "${!PO_WT_PATH[@]}"; do
		[[ ${PO_WT_BRANCH[i]} == "$branch" && " ${PO_WT_FLAGS[i]} " != *' prunable '* ]] && wt=${PO_WT_PATH[i]}
	done
	[[ -n $wt ]] || po_refuse "$branch has no worktree, so no po stamp evidence"
	po_stamp_live_refuse "$wt" "$version"
	newest=$(po_stamp_newest "$wt")
	[[ -n $newest ]] || po_refuse "no po stamp evidence (gate-<n>.txt) in $(po_rel "$wt")"
	stamp=$(po_stamp_newest "$wt" full)
	[[ -n $stamp ]] ||
		po_refuse "${newest##*/} is a fast stamp; run po stamp --tier full in $(po_rel "$wt") (po land does this)"
	block=$(<"$stamp")
	local first=${block%%$'\n'*} second=${block#*$'\n'}
	second=${second%%$'\n'*}
	# v0.247: po land names (PO_LAND_STAMPED_TIP) the commit its stamp names
	# when it rebased the stamped tip over admin commits; that stamp stands
	# when the check here agrees. By hand the stamp names the tip, or nothing.
	local carried=''
	if [[ $first != "HEAD $tip ($branch)  dirty 0" ]]; then
		carried=${PO_LAND_STAMPED_TIP:-}
		if [[ -z $carried || $first != "HEAD $carried ($branch)  dirty 0" ]] || ! po_fresh_stamp_carried "$carried" "$tip" "$mtip"; then
			po_refuse "$(po_rel "$stamp") does not stamp the branch tip $tip clean: $first"
		fi
	fi
	[[ $second == 'gate PASS: '* ]] || po_refuse "$(po_rel "$stamp") is not a passing gate: $second"
	if ((nochange)); then
		x=$(po_stamp_porcelain "$wt" | wc -l)
		((x == 0)) || po_refuse "$branch has no commit but $(po_rel "$wt") has uncommitted changes ($x); commit them as the item, or discard them"
	fi

	git show-ref --verify --quiet "refs/tags/$tag" && po_refuse "tag $tag already exists"

	# Setup after install: the spec's section, under [close] require_setup.
	po_setup_check "$version" "$tag" "$mtip" "$tip" "$mtip"

	# Memory write-back: with [close] memory = true, a --commit needs a
	# "Memory:" line in the body: a proposal id, a "proposed" note, or
	# "nothing new learned".
	if [[ ${PO_MANIFEST[close.memory]:-false} == true && $commit == 1 ]]; then
		if [[ -z $body_file ]] || ! grep -qiE '^Memory:[[:space:]]*(.*nothing new learned|.*proposed|[0-9]{8}-[0-9]{6}-[0-9a-f]{4})' "$body_file"; then
			po_refuse "the close body (--body-file) needs a line 'Memory: <proposal id | proposed: ...>' or 'Memory: nothing new learned'"
		fi
	fi

	# --also-done: investigations that close with no merge and no tag.
	local a ab
	for a in "${also[@]}"; do
		[[ $a != "$version" ]] || po_usage_die "close: --also-done $a is the item being closed"
		po_item_is "$a" DOING ||
			po_refuse "--also-done $(po_fill "$ttpl" "$a") is ${PO_ITEM_SAYS:-recorded by no backlog source}, not DOING"
		ab=$(po_fill "$btpl" "$a")
		if git show-ref --verify --quiet "refs/heads/$ab"; then
			n=$(git rev-list --count "$mtip..refs/heads/$ab")
			((n == 0)) || po_refuse "--also-done $(po_fill "$ttpl" "$a"): $ab has $n commits main lacks; close it with po close"
		fi
	done

	# --next: an item founded TODO goes DOING, or a new one is founded.
	local next_mode=''
	if [[ -n $next ]]; then
		[[ $next != "$version" ]] || po_usage_die "close: --next $next is the item being closed"
		if [[ -n $(po_item_statuses "$next") ]]; then
			po_item_is "$next" TODO ||
				po_refuse "--next $(po_fill "$ttpl" "$next") is $PO_ITEM_SAYS; only a TODO item can go DOING"
			[[ -z $next_title || $next_title == "$(po_item_title "$next")" ]] ||
				po_conflict "--next-title differs from the backlog's title for $next: $(po_item_title "$next")"
			for_name=$(po_resolve_owner "$next" "$for_name") || exit $?
			next_mode=flip
		else
			[[ -n $next_title ]] || po_usage_die "close: --next $next is not in the backlog; found it with --next-title <title>"
			po_check_number "$next" 0
			next_mode=found
		fi
		po_check_free "$next"
	fi

	# The edits, planned against the tip main will fast-forward to.
	po_edit_init "$tip"
	po_edit_status "$version" DOING DONE "DONE (tag $tag)"
	local -a verify=("$version:DONE")
	for a in "${also[@]}"; do
		po_edit_status "$a" DOING DONE
		verify+=("$a:DONE")
	done
	if [[ $next_mode == flip ]]; then
		po_edit_status "$next" TODO DOING
	elif [[ $next_mode == found ]]; then
		po_edit_found "$next" "$next_title"
		PO_EDIT_NOTES+=("$(po_fill "$ttpl" "$next"): founded by its heading; a $(po_get layout.backlog) mention is the PO's prose")
	fi
	[[ -z $next ]] || verify+=("$next:DOING")
	po_edit_verify "${verify[@]}"
	[[ -z $changelog_file ]] || po_close_changelog "$changelog_file"

	# The admin commit.
	local subj
	subj="$(po_get versioning.admin_prefix) $tag DONE (tag $tag)"
	for a in "${also[@]}"; do subj+=" + $(po_fill "$ttpl" "$a") DONE"; done
	if [[ $next_mode == flip ]]; then
		subj+="; $(po_fill "$ttpl" "$next") DOING"
	elif [[ $next_mode == found ]]; then
		subj+="; $(po_fill "$ttpl" "$next") $next_title founded DOING"
	fi
	[[ -z $for_name ]] || subj+=" for $for_name"
	# shellcheck disable=SC2034 # read by po_admin_message
	PO_EVIDENCE_HEAD="Evidence ($tag, po stamp ${stamp##*/}):"
	# shellcheck disable=SC2034 # read by po_admin_message
	PO_EVIDENCE=$block
	local msg=$PO_EDIT_DIR/message
	po_admin_message "$msg" "$subj" "$body_file"

	po_main_checkout
	((commit == 0)) || po_commit_ready

	# The plan.
	if ((commit)); then
		printf 'po close --commit: carrying out the plan below\n'
	else
		printf 'po close: DRY RUN — nothing changes without --commit\n'
	fi
	printf 'item      %s  %s\n' "$tag" "$title"
	printf 'branch    %s  %s  %s\n' "$branch" "$(po_short "$tip")" "$subject"
	printf 'main      %s  %s (local; po never fetches or pushes)\n' "$main" "$(po_short "$mtip")"
	printf 'fresh     %s\n' "$(grep '^FRESH' <<<"$fresh_out")"
	printf 'evidence  %s\n' "$(po_rel "$stamp")"
	[[ -z $carried ]] ||
		printf 'carried   the stamp names %s; %s is that commit rebased over admin commits by po land\n' "$(po_short "$carried")" "$(po_short "$tip")"
	printf '%s\n' "$block" | sed 's/^/          /'
	po_setup_plan_line
	[[ ${PO_MANIFEST[close.memory]:-false} != true ]] ||
		printf "memory    file a proposal or record 'nothing new learned' with the close body\\n"
	po_close_budget_flag "$version" "$tag"
	printf '\nSTEPS\n'
	local s=1 tagmsg="$tag: $title" tagat
	tagat=$(po_short "$tip")
	if ((nochange)); then
		tagmsg+=' (no change needed)'
		tagat='the admin commit'
		printf '  %s. no change: no fast-forward; backlog edits below, committed on %s as the admin commit\n' $((s++)) "$main"
		printf '     no change: the tag goes on the admin commit\n'
	else
		printf '  %s. fast-forward %s %s -> %s\n' $((s++)) "$main" "$(po_short "$mtip")" "$(po_short "$tip")"
	fi
	if [[ $(po_get versioning.tag_style) == annotated ]]; then
		printf '  %s. tag %s at %s (annotated, message "%s"; signing follows git config)\n' $((s++)) "$tag" "$tagat" "$tagmsg"
	else
		printf '  %s. tag %s at %s (lightweight; never signed or annotated)\n' $((s++)) "$tag" "$tagat"
	fi
	((nochange)) || printf '  %s. backlog edits below, committed on %s as the admin commit\n' $((s++)) "$main"
	[[ -z $changelog_file ]] ||
		printf '     the changelog block (%s) goes into %s under "%s", in the same admin commit\n' \
			"$(po_rel "$changelog_file")" "${PO_MANIFEST[close.changelog]}" "$(po_get close.changelog_heading)"
	[[ -z $next ]] ||
		printf '  %s. branch %s + worktree %s at the admin commit\n' $((s++)) \
			"$(po_fill "$btpl" "$next")" "$(po_rel "$(po_new_worktree_path "$next")")"
	printf '  %s. remove %s (its stamp files, then git worktree remove) and branch %s\n' $((s++)) \
		"$(po_rel "$wt")" "$branch"
	for a in "${also[@]}"; do
		printf '     (%s closes with no merge and no tag; its branch, if any, is left to po prune)\n' "$(po_fill "$ttpl" "$a")"
	done
	po_setup_plan_block
	local hook=''
	[[ -z ${PO_MANIFEST[hooks.on_close]+x} ]] || hook=${PO_MANIFEST[hooks.on_close]}
	if [[ -n $hook ]]; then
		printf '  %s. then run the on_close hook (sh -c in %s, stdin /dev/null, output to stderr); a non-zero exit is a warning and exit 7, the boundary stands\n' $((s++)) "$PO_MAIN_WT"
		x=$tip
		((nochange == 0)) || x='(the admin commit, once made: no change)'
		po_close_hook_plan "$hook" "$version" "$tag" "$title" "$x" "$body_file" "$next"
	fi
	[[ -z ${PO_MANIFEST[close.checklist]:-} ]] || po_close_checklist_plan "$runlist"
	po_print_plan_tail "$msg"
	if ((commit == 0)); then
		po_readiness
		return 0
	fi

	# --commit. Each step re-checks what it relies on.
	printf '\n'
	[[ $(git rev-parse "refs/heads/$main") == "$mtip" ]] || po_die "stopped before any write: $main moved since the plan"
	[[ $(git rev-parse "refs/heads/$branch") == "$tip" ]] || po_die "stopped before any write: $branch moved since the plan"
	local item_commit=$tip
	if ((nochange)); then
		# No change: the admin commit first, then the tag on it.
		po_write_admin "$msg" " before any tag (no change: the admin commit and the tag $tag are owed)"
		item_commit=$(git rev-parse "refs/heads/$main")
		po_close_tag "$tag" "$tagmsg" "$item_commit" "after the admin commit" "the tag is owed"
	else
		git -C "$PO_MAIN_CO" merge -q --ff-only "$branch" || po_die "stopped: the fast-forward of $main failed; nothing written"
		[[ $(git rev-parse "refs/heads/$main") == "$tip" ]] || po_die "stopped: $main is not at $tip after the fast-forward"
		printf 'fast-forwarded %s to %s\n' "$main" "$(po_short "$tip")"
		po_close_tag "$tag" "$tagmsg" "$tip" "after the fast-forward" "the tag and the admin commit are owed"
		po_write_admin "$msg" " after fast-forwarding $main to $(po_short "$tip") and tagging $tag (the admin commit is owed)"
	fi
	[[ -z $next ]] || po_make_worktree "$next"

	# The closed item's worktree and branch. The boundary is complete
	# already; what cannot be removed is reported and left to po prune.
	local kept=''
	for f in "$wt"/gate-*.txt; do
		[[ ${f##*/} =~ $PO_STAMP_NAME_RE ]] && rm -f -- "$f"
	done
	if [[ -n $(po_wt_busy "$wt") ]]; then
		kept="an operation is in progress there"
	elif x=$(po_wt_ignored "$wt") && ((x > 0)); then
		kept="it holds ignored files ($x)"
	elif ! git worktree remove "$wt" 2>/dev/null; then
		kept="git worktree remove refused (dirty?)"
	fi
	if [[ -n $kept ]]; then
		printf 'kept %s and branch %s: %s — po prune lists it\n' "$(po_rel "$wt")" "$branch" "$kept"
	else
		printf 'removed worktree %s\n' "$(po_rel "$wt")"
		if git update-ref -d "refs/heads/$branch" "$tip"; then
			printf 'deleted branch %s (was %s)\n' "$branch" "$(po_short "$tip")"
		else
			printf 'kept branch %s: it moved since the plan\n' "$branch"
		fi
	fi
	po_event_log close "$version" pass '' "$title"
	local setupcode=0
	if [[ $PO_SETUP_MODE != off && $PO_SETUP_KIND == steps ]]; then
		if po_setup_record_steps "$version"; then
			printf 'recorded %s setup step(s) for %s, open until po setup confirm\n' "$(po_setup_count)" "$tag"
		else
			printf 'po: warning: could not record the setup steps of %s; po setup record %s --commit writes them\n' "$tag" "$version" >&2
			setupcode=1
		fi
	fi
	local ckcode=0
	[[ -z ${PO_MANIFEST[close.checklist]:-} ]] || po_close_checklist "$runlist" "$version" "$tag" "$title" || ckcode=$?
	[[ -z $hook ]] || po_close_hook "$hook" "$version" "$tag" "$title" "$item_commit" "$body_file" "$next" "$block"
	if ((ckcode != 0)); then
		printf 'po: warning: %s checklist line(s) failed; the boundary stands, nothing is rolled back\n' "$ckcode" >&2
		exit 7
	fi
	((setupcode == 0)) || exit 7
}

# po_close_changelog <file>: plan the changelog block in <file> as one more
# edit of the admin commit (edit.sh): into [close] changelog, right under the
# first line equal to [close] changelog_heading, one blank line on each side;
# when the heading is missing, the heading and the block go before the file's
# first "## " heading (at the end when there is none). Leading and trailing
# blank lines of the block are dropped. Refused when the file does not exist
# at the plan's rev, the block is empty, or the changelog already holds the
# block's first line verbatim (the entry would land twice).
po_close_changelog() {
	local path heading first i j h=-1 at n
	local -a block=()
	path=${PO_MANIFEST[close.changelog]}
	heading=$(po_get close.changelog_heading)
	git cat-file -e "$PO_EDIT_REV:$path" 2>/dev/null ||
		po_refuse "--changelog-file: $path does not exist at $(po_short "$PO_EDIT_REV")"
	mapfile -t block <"$1"
	while ((${#block[@]} > 0)) && [[ -z ${block[-1]//[[:blank:]]/} ]]; do unset 'block[-1]'; done
	while ((${#block[@]} > 0)) && [[ -z ${block[0]//[[:blank:]]/} ]]; do block=("${block[@]:1}"); done
	((${#block[@]} > 0)) || po_refuse "--changelog-file $(po_rel "$1") is empty"
	first=${block[0]}
	po_edit_read "$path"
	n=${#PO_LINES[@]}
	for i in "${!PO_LINES[@]}"; do
		[[ ${PO_LINES[i]} != "$first" ]] || po_refuse "changelog already has $first ($path:$((i + 1)))"
		((h >= 0)) || [[ ${PO_LINES[i]} != "$heading" ]] || h=$i
	done
	if ((h >= 0)); then
		j=$((h + 1))
		while ((j < n)) && [[ -z ${PO_LINES[j]//[[:blank:]]/} ]]; do j=$((j + 1)); done
		if ((j < n)); then
			PO_LINES=("${PO_LINES[@]:0:h+1}" "" "${block[@]}" "" "${PO_LINES[@]:j}")
		else
			PO_LINES=("${PO_LINES[@]:0:h+1}" "" "${block[@]}")
			# shellcheck disable=SC2034 # read by po_edit_write
			PO_LINES_NL=1
		fi
	else
		at=$n
		for i in "${!PO_LINES[@]}"; do
			if [[ ${PO_LINES[i]} == '## '* ]]; then
				at=$i
				break
			fi
		done
		if ((at < n)); then
			PO_LINES=("${PO_LINES[@]:0:at}" "$heading" "" "${block[@]}" "" "${PO_LINES[@]:at}")
		else
			((n == 0)) || [[ -z ${PO_LINES[-1]//[[:blank:]]/} ]] || PO_LINES+=("")
			PO_LINES+=("$heading" "" "${block[@]}")
			# shellcheck disable=SC2034 # read by po_edit_write
			PO_LINES_NL=1
		fi
	fi
	po_edit_write "$path"
}

# po_close_budget_flag <version> <tag>: a flag line when the item's newest
# passing stamp event took longer than [stamp] slow_after (default 300), the
# PO's cue to ask for a trimmed or tiered gate. No event, or one without the
# run's seconds (unknown, never 0), prints nothing. Information only.
po_close_budget_flag() {
	local file line re='"legs":\[.*\],"seconds":([0-9]+),"(tests|load1|detail)"' s budget
	file=$(po_events_file) && [[ -s $file ]] || return 0
	line=$(grep -F "\"kind\":\"stamp\",\"item\":$(po_json_str "$1")," -- "$file" |
		grep -F '"result":"pass","agent":' | grep -vF ',"tier":"fast",' | tail -n 1) || return 0
	[[ $line =~ $re ]] || return 0
	s=$((10#${BASH_REMATCH[1]}))
	budget=$((10#${PO_MANIFEST[stamp.slow_after]:-300}))
	((s > budget)) || return 0
	printf 'flag: item %s gate took %s, over budget %s\n' "$2" "$(po_event_secs "$s")" "$(po_event_secs "$budget")"
}

# po_close_tag <tag> <message> <commit> <where> <owed>: tag <commit> as
# [versioning] tag_style says (annotated with <message>, or a bare lightweight
# tag written with update-ref); a failure stops, naming <where> and <owed>.
po_close_tag() {
	if [[ $(po_get versioning.tag_style) == annotated ]]; then
		git tag -a -m "$2" "$1" "$3" ||
			po_die "stopped $4: could not create tag $1 (annotated; $5)"
	else
		git update-ref -m "po close: tag $1" "refs/tags/$1" "$3" "" ||
			po_die "stopped $4: could not create tag $1 ($5)"
	fi
	printf 'tagged %s at %s\n' "$1" "$(po_short "$3")"
}

# po_close_checklist_plan <run>: the dry run's listing of the [close] checklist.
po_close_checklist_plan() {
	local line
	if (($1)); then
		printf '\nCHECKLIST (printed, then each non-blank line run with sh -c in %s, after a complete --commit boundary)\n' "$PO_MAIN_WT"
	else
		printf '\nCHECKLIST (printed after a complete --commit boundary; --run-checklist would also run it)\n'
	fi
	while IFS= read -r line; do
		printf '  %s\n' "$line"
	done <<<"${PO_MANIFEST[close.checklist]}"
}

# po_close_checklist <run> <version> <tag> <title>: print the [close] checklist;
# with <run>, run every non-blank line (sh -c in the main worktree, stdin
# /dev/null, output to stderr, PO_VERSION/PO_TAG/PO_TITLE/PO_REPO set). A failing
# line does not stop the rest. Returns the number of lines that failed.
po_close_checklist() {
	local run=$1 line failed=0 code
	printf '\nCHECKLIST\n'
	while IFS= read -r line; do
		printf '  %s\n' "$line"
	done <<<"${PO_MANIFEST[close.checklist]}"
	((run)) || return 0
	while IFS= read -r line; do
		[[ -n ${line//[[:space:]]/} ]] || continue
		printf 'running checklist: %s\n' "$line"
		code=0
		(
			cd "$PO_MAIN_WT" || exit 2
			exec env PO_VERSION="$2" PO_TAG="$3" PO_TITLE="$4" PO_REPO="$PO_MAIN_WT" sh -c "$line" </dev/null >&2
		) || code=$?
		((code == 0)) || {
			printf 'po: warning: checklist line exited %s: %s\n' "$code" "$line" >&2
			failed=$((failed + 1))
		}
	done <<<"${PO_MANIFEST[close.checklist]}"
	return "$failed"
}

# po_close_hook_plan <cmd> <version> <tag> <title> <item-commit> <body-file> <next>:
# the dry run's listing of the hook and the environment it would get.
po_close_hook_plan() {
	local k
	printf '\nHOOK on_close (runs only after a complete --commit boundary; a dry run runs nothing)\n'
	printf '  command  %s\n' "$1"
	printf '  in       %s\n' "$PO_MAIN_WT"
	printf '  env      PO_HOOK=on_close\n'
	for k in "PO_VERSION=$2" "PO_TAG=$3" "PO_TITLE=$4" "PO_ITEM_COMMIT=$5" \
		'PO_ADMIN_COMMIT=(the admin commit, once made)' 'PO_DATE=(its author date, ISO 8601)' \
		'PO_EVIDENCE=(a temporary file holding the stamp block quoted above)' \
		"PO_BODY_FILE=$6" "PO_NEXT=$7" "PO_REPO=$PO_MAIN_WT"; do
		printf '           %s\n' "$k"
	done
}

# po_close_hook <cmd> <version> <tag> <title> <item-commit> <body-file> <next> <block>:
# run the [hooks] on_close command once the boundary is complete. A failure
# warns and exits 7; nothing is rolled back.
po_close_hook() {
	local cmd=$1 ev code=0 admin date
	admin=$(git rev-parse "refs/heads/$(po_get layout.main)")
	date=$(git log -1 --format=%aI "$admin")
	ev=$(mktemp "${TMPDIR:-/tmp}/po-evidence.XXXXXX") || po_die "the boundary is complete, but the on_close hook did not run: no temporary file"
	printf '%s\n' "$8" >"$ev"
	printf 'running hook on_close: %s\n' "$cmd"
	(
		cd "$PO_MAIN_WT" || exit 2
		exec env PO_HOOK=on_close PO_VERSION="$2" PO_TAG="$3" PO_TITLE="$4" PO_ITEM_COMMIT="$5" \
			PO_ADMIN_COMMIT="$admin" PO_DATE="$date" PO_EVIDENCE="$ev" PO_BODY_FILE="$6" \
			PO_NEXT="$7" PO_REPO="$PO_MAIN_WT" sh -c "$cmd" </dev/null >&2
	) || code=$?
	rm -f -- "$ev"
	if ((code != 0)); then
		printf 'po: warning: hook on_close exited %s; the boundary stands, nothing is rolled back\n' "$code" >&2
		exit 7
	fi
}
