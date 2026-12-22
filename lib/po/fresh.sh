# shellcheck shell=bash
# po fresh — read-only. Is an item branch based at the tip of main?
#
# Lists every commit on main since the branch point, oldest first, each
# classed by its subject (the manifest's admin prefix, its item-commit
# form) and marked when it changes the decisions or rules file. Judged
# against the local main only: fresh never fetches, rebases or writes.
#
# Exit 0 when main is an ancestor of the branch, 5 (REBASE REQUIRED) when
# it is not, 1 on usage, 2 when the branch or main does not exist.

# po_fresh_item_version <subject>: the version an item commit's subject
# names, when it has the manifest's item_commit form; non-zero otherwise.
po_fresh_item_version() {
	local tpl pre mid rest v
	[[ -n ${PO_MANIFEST[versioning.item_commit]+x} ]] || return 1
	tpl=${PO_MANIFEST[versioning.item_commit]}
	pre=${tpl%%\{version\}*}
	mid=${tpl#*\{version\}}
	mid=${mid%%\{title\}*}
	[[ $1 == "$pre"* ]] || return 1
	rest=${1#"$pre"}
	[[ -n $mid && $rest == *"$mid"* ]] || return 1
	v=${rest%%"$mid"*}
	[[ $v =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1
	printf '%s' "$v"
}

# po_fresh_marks <commit>: " RULING" when it changes [docs] decisions,
# " RULES" when it changes [docs] rules (against its first parent).
po_fresh_marks() {
	local key mark path
	git rev-parse -q --verify "$1^1" >/dev/null || return 0
	for key in docs.decisions:RULING docs.rules:RULES; do
		[[ -n ${PO_MANIFEST[${key%%:*}]+x} ]] || continue
		path=${PO_MANIFEST[${key%%:*}]}
		mark=${key#*:}
		[[ -n $(git diff --name-only "$1^1" "$1" -- ":(literal)$path") ]] && printf ' %s' "$mark"
	done
	return 0
}

# po_commit_class <commit> <subject>: its class — ADMIN (admin_prefix),
# ITEM <tag> (item_commit form) or OTHER — and its marks. po kickoff
# classes commits with this too, so the two always agree.
po_commit_class() {
	local v
	if [[ -n ${PO_MANIFEST[versioning.admin_prefix]+x} && $2 == "${PO_MANIFEST[versioning.admin_prefix]}"* ]]; then
		printf 'ADMIN'
	elif v=$(po_fresh_item_version "$2"); then
		printf 'ITEM %s' "$(po_fill "$(po_get versioning.tag)" "$v")"
	else
		printf 'OTHER'
	fi
	po_fresh_marks "$1"
}

# po_commit_line <commit> <subject> [<class>]: one listed commit.
po_commit_line() {
	printf '  %s  %-13s %s\n' "$(po_short "$1")" "${3:-$(po_commit_class "$1" "$2")}" "$2"
}

# ---- a stamp kept across an admin-only advance of main (v0.247) ----
# po land's rule, beside the class it is built on. A passing stamp of a commit
# stays the evidence for the same change rebased over what main gained, when
# every commit main gained is ADMIN and changes neither a path the item
# changes nor a path the gate reads: the gate would see the same files.

# po_fresh_gate_path <path>: success when a change to the repository-relative
# <path> may change what the gate runs or reads. The manifest file always
# may. A manifest with [stamp.fast] ignore names the paths no test reads, so
# every other path may. One without it cannot say: po.toml and anything under
# lib/, bin/, tests/ or private/ may, and its [stamp] test_files.
po_fresh_gate_path() {
	local e
	[[ $PO_MANIFEST_FILE != "${PO_MAIN_WT%/}/$1" ]] || return 0
	if [[ -n ${PO_MANIFEST[stamp.fast.ignore]+x} ]]; then
		! po_stamp_listed "$1" "${PO_MANIFEST[stamp.fast.ignore]}"
		return
	fi
	case $1 in
	po.toml | lib/* | bin/* | tests/* | private/*) return 0 ;;
	esac
	while IFS= read -r e; do
		e=${e#./}
		[[ -n ${e//[[:blank:]]/} ]] || continue
		[[ $1 == "$e" || $1 == "${e%/}/"* ]] && return 0
	done <<<"${PO_MANIFEST[stamp.test_files]:-}"
	return 1
}

# po_fresh_admin_only <base> <main tip> <item base> <item tip>: success when
# <base> is an ancestor of <main tip> and every commit between them is ADMIN
# class (by a non-empty admin_prefix), or starts with one of the [land]
# keep_prefixes (v0.276), and changes neither a path <item base>..<item tip> changes nor a gate
# path. Sets PO_FRESH_ADV_N (how many commits) and PO_FRESH_ADV_SHORT (their
# short hashes, oldest first) and PO_FRESH_ADV_KEPT (1 when a commit passed by
# a kept prefix only); on failure PO_FRESH_ADV_WHY names the commit that breaks
# the rule. Call it in the shell that reads them.
PO_FRESH_ADV_N=0 PO_FRESH_ADV_SHORT='' PO_FRESH_ADV_WHY='' PO_FRESH_ADV_KEPT=0
# shellcheck disable=SC2034 # read by land.sh
po_fresh_admin_only() {
	local c s p q k
	local -a ipaths=() cpaths=()
	PO_FRESH_ADV_N=0 PO_FRESH_ADV_SHORT='' PO_FRESH_ADV_WHY='' PO_FRESH_ADV_KEPT=0
	# An empty prefix would class every commit ADMIN.
	if [[ -z ${PO_MANIFEST[versioning.admin_prefix]:-} ]]; then
		PO_FRESH_ADV_WHY='the manifest names no [versioning] admin_prefix'
		return 1
	fi
	if ! po_merged "$1" "$2"; then
		PO_FRESH_ADV_WHY="$(po_short "$1") is not an ancestor of $(po_short "$2")"
		return 1
	fi
	mapfile -d '' -t ipaths < <(git diff -z --name-only --no-renames "$3" "$4" --)
	while IFS=' ' read -r c s; do
		[[ -n $c ]] || continue
		if [[ $(po_commit_class "$c" "$s") != ADMIN* ]]; then
			k=0
			while IFS= read -r q; do
				[[ -z $q || $s != "$q"* ]] || k=1
			done <<<"${PO_MANIFEST[land.keep_prefixes]:-}"
			if ((k == 0)); then
				PO_FRESH_ADV_WHY="$(po_short "$c") is not an admin commit ($s)"
				return 1
			fi
			PO_FRESH_ADV_KEPT=1
		fi
		mapfile -d '' -t cpaths < <(git diff-tree -z -r -m --root --no-commit-id --name-only --no-renames "$c")
		for p in "${cpaths[@]}"; do
			for q in "${ipaths[@]}"; do
				[[ $p != "$q" ]] || {
					PO_FRESH_ADV_WHY="admin commit $(po_short "$c") changes $p, which the item changes too"
					return 1
				}
			done
			! po_fresh_gate_path "$p" || {
				PO_FRESH_ADV_WHY="admin commit $(po_short "$c") changes $p, which the gate reads"
				return 1
			}
		done
		PO_FRESH_ADV_N=$((PO_FRESH_ADV_N + 1))
		PO_FRESH_ADV_SHORT+="${PO_FRESH_ADV_SHORT:+ }$(po_short "$c")"
	done < <(git log --reverse --topo-order --format='%H %s' "$1..$2")
	return 0
}

# po_fresh_patch_id <base> <tip>: git's stable patch-id of the change between
# them; empty when they hold the same tree.
po_fresh_patch_id() {
	git diff-tree -p --no-color --no-ext-diff --no-textconv --no-renames --binary "$1" "$2" |
		git patch-id --stable | cut -d ' ' -f 1
}

# po_fresh_stamp_carried <stamped> <tip> <main tip>: success when <tip> is the
# commit <stamped> rebased over an admin-only advance of main, so a stamp that
# names <stamped> is <tip>'s evidence: the two carry the same change (the same
# stable patch-id over their own bases, and since a patch-id is blind to white
# space, every path of the change holds the same bytes in both), and every
# commit between the two bases passes po_fresh_admin_only.
po_fresh_stamp_carried() {
	local stamped=$1 tip=$2 tb sb p
	local -a paths=() specs=()
	[[ $stamped =~ ^[0-9a-f]{40,64}$ && $stamped != "$tip" ]] || return 1
	git cat-file -e "$stamped^{commit}" 2>/dev/null || return 1
	tb=$(git merge-base "$3" "$tip") || return 1
	sb=$(git merge-base "$stamped" "$tb") || return 1
	[[ $sb != "$tb" ]] || return 1
	[[ $(po_fresh_patch_id "$sb" "$stamped") == "$(po_fresh_patch_id "$tb" "$tip")" ]] || return 1
	mapfile -d '' -t paths < <(
		git diff -z --name-only --no-renames "$sb" "$stamped" --
		git diff -z --name-only --no-renames "$tb" "$tip" --
	)
	for p in "${paths[@]}"; do
		specs+=(":(literal)$p")
	done
	((${#specs[@]} == 0)) || git diff --quiet --no-ext-diff --no-renames "$stamped" "$tip" -- "${specs[@]}" || return 1
	po_fresh_admin_only "$sb" "$tb" "$sb" "$stamped"
}

po_cmd_fresh() {
	(($# == 1)) || po_usage_die "fresh needs exactly one <version>"
	[[ $1 != -* ]] || po_usage_die "fresh: unknown argument '$1'"
	local version main branch tip mtip base ab ahead behind
	version=$(po_version_arg fresh "$1")
	main=$(po_get layout.main)
	branch=$(po_fill "$(po_get layout.branch)" "$version")
	mtip=$(git rev-parse -q --verify "refs/heads/$main^{commit}") ||
		po_die "no branch '$main' (manifest [layout] main)"
	tip=$(git rev-parse -q --verify "refs/heads/$branch^{commit}") ||
		po_die "no branch '$branch' for version $version"
	base=$(git merge-base "$mtip" "$tip") || po_die "$branch shares no history with $main"
	ab=$(po_ahead_behind "$tip" "$mtip")
	ahead=${ab% *} behind=${ab#* }

	printf 'branch    %s  %s  ahead %s  behind %s\n' "$branch" "$(po_short "$tip")" "$ahead" "$behind"
	printf 'main      %s  %s (local; po never fetches)\n' "$main" "$(po_short "$mtip")"
	printf 'base      %s  (merge-base)\n' "$(po_short "$base")"

	local i
	for i in "${!PO_WT_PATH[@]}"; do
		[[ $(po_wt_rebasing_branch "${PO_WT_PATH[i]}") == "$branch" ]] &&
			printf 'note      a rebase of %s is stopped part-way in %s; the branch ref is still the old tip\n' \
				"$branch" "${PO_WT_PATH[i]}"
	done
	local ref
	while IFS= read -r ref; do
		[[ -n $ref ]] || continue
		[[ $(git rev-parse "$ref") == "$mtip" ]] ||
			printf 'note      %s is at %s (as of the last fetch); fresh judges against local %s\n' \
				"${ref#refs/remotes/}" "$(po_short "$ref")" "$main"
	done < <(git for-each-ref --format='%(refname)' "refs/remotes/*/$main")

	printf '\nMAIN SINCE BRANCH POINT (%s)\n' "$behind"
	local c s
	while IFS=' ' read -r c s; do
		po_commit_line "$c" "$s"
	done < <(git log --reverse --topo-order --format='%H %s' "$tip..$mtip")

	printf '\n'
	if ((behind == 0)); then
		printf 'FRESH: %s is based at %s tip %s\n' "$branch" "$main" "$(po_short "$mtip")"
		return 0
	fi
	printf 'REBASE REQUIRED: %s is %s behind %s (tip %s); rebase it onto %s and re-run the gate\n' \
		"$branch" "$behind" "$main" "$(po_short "$mtip")" "$main"
	exit 5
}
