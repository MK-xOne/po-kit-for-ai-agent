# shellcheck shell=bash
# po status — read-only. What is in flight, as the repository has it.
#
# Exit 0, or 3 when the backlog's sources disagree about an item's status
# (the report is printed in full either way). With --idle <minutes>, 8 when
# a DOING item has been idle longer; 3 outranks 8.

po_rel() {
	if po_under "$1" "$PO_MAIN_WT"; then
		printf '%s' "${1#"${PO_MAIN_WT%/}/"}"
	else
		printf '%s' "$1"
	fi
}

# po_wt_idle <worktree>: seconds since the newest of the branch tip's
# commit date, the newest gate-<n>.txt, and the newest mtime among the
# worktree's changed and untracked files (a deleted file has none).
po_wt_idle() {
	local wt=$1 newest t f
	newest=$(git -C "$wt" log -1 --format=%ct HEAD 2>/dev/null) || newest=0
	for f in "$wt"/gate-*.txt; do
		[[ ${f##*/} =~ $PO_STAMP_NAME_RE ]] || continue
		t=$(stat -c %Y "$f") && ((t > newest)) && newest=$t
	done
	po_wt_probe "$wt"
	t=${PO_PROBE_MTIME[$wt]}
	((t > newest)) && newest=$t
	t=$(($(date +%s) - newest))
	printf '%s' $((t < 0 ? 0 : t))
}

# po_fmt_idle <seconds>: 3h12m
po_fmt_idle() {
	printf '%dh%02dm' $(($1 / 3600)) $(($1 % 3600 / 60))
}

# po_item_lines <version> [idle]: the branch and worktree lines for one
# item. With a second argument, the branch line ends in the idle time and
# PO_IDLE_SECS is set to it ("" when the item has no worktree). A branch
# behind main by one commit or more carries "  needs rebase" after its
# behind count (v0.181: the mark a dev's eye catches before po stamp; po land
# rebases anyway, the mark saves the second stamp) and sets
# PO_NEEDS_REBASE=true. The idle time stays last: the host's status parsers
# read the line's tail.
po_item_lines() {
	local version=$1 main branch ab i found=-1 idle='' suffix='' mark=''
	PO_NEEDS_REBASE=false
	main=$(po_get layout.main)
	branch=$(po_fill "$(po_get layout.branch)" "$version")
	for i in "${!PO_WT_PATH[@]}"; do
		[[ ${PO_WT_BRANCH[i]} == "$branch" ]] && found=$i
	done
	if [[ -n ${2:-} ]]; then
		suffix='  idle -'
		if ((found >= 0)) && [[ " ${PO_WT_FLAGS[found]} " != *' prunable '* ]]; then
			po_wt_probe "${PO_WT_PATH[found]}" # in this shell: $(...) below cannot keep the cache
			idle=$(po_wt_idle "${PO_WT_PATH[found]}")
			suffix="  idle $(po_fmt_idle "$idle")"
		fi
	fi
	PO_IDLE_SECS=$idle
	if git show-ref --verify --quiet "refs/heads/$branch"; then
		ab=$(po_ahead_behind "$branch" "$main")
		[[ ${ab#* } == 0 ]] || mark='  needs rebase' PO_NEEDS_REBASE=true
		printf '          branch %s  %s  ahead %s  behind %s%s%s\n' \
			"$branch" "$(po_short "$branch")" "${ab% *}" "${ab#* }" "$mark" "$suffix"
	else
		printf '          branch %s  (none)%s\n' "$branch" "$suffix"
	fi
	if ((found < 0)); then
		printf '          worktree (none)\n'
	elif [[ " ${PO_WT_FLAGS[found]} " == *' prunable '* ]]; then
		printf '          worktree %s  MISSING (prunable)\n' "$(po_rel "${PO_WT_PATH[found]}")"
	else
		po_wt_probe "${PO_WT_PATH[found]}"
		printf '          worktree %s  dirty %s\n' \
			"$(po_rel "${PO_WT_PATH[found]}")" "$(po_wt_dirty "${PO_WT_PATH[found]}")"
	fi
}

# po_fmt_ms <seconds>: 3m12s, the shape of po_fmt_idle one unit down (0m07s
# under a minute, 75m10s past the hour): every time on an item's stamp lines.
po_fmt_ms() {
	printf '%dm%02ds' $(($1 / 60)) $(($1 % 60))
}

# po_stamp_facts_load: once per report, before po_stamp_facts. PO_ST_GITDIR is
# the common git dir ("" when there is none) and PO_ST_EVENT[<version>] the
# newest stamp event, pass or fail, of this project and that item in the live
# events log: one pass over the log for every item.
PO_ST_GITDIR=''
declare -A PO_ST_EVENT=()
po_stamp_facts_load() {
	local file line re='"kind":"stamp","item":"([^"\\]+)",'
	PO_ST_EVENT=()
	PO_ST_GITDIR=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || PO_ST_GITDIR=''
	file=$PO_ST_GITDIR/$PO_EVENTS_NAME
	[[ -n $PO_ST_GITDIR && -r $file ]] || return 0
	while IFS= read -r line; do
		[[ $line =~ $re ]] && PO_ST_EVENT[${BASH_REMATCH[1]}]=$line
	done < <(grep -F '"kind":"stamp",' -- "$file" 2>/dev/null |
		grep -F "\"project\":$(po_json_str "$(basename -- "${PO_MAIN_WT:-$PWD}")")," |
		awk 'match($0, /"kind":"stamp","item":"[^"\\]+",/) { last[substr($0, RSTART, RLENGTH)] = $0 } END { for (k in last) print last[k] }')
	return 0
}

# po_stamp_facts <version>: what is known of the item's stamps (v0.248).
# A stamp running now, from its progress file (po_stamp_progress): PO_ST_LEG
# the leg it is in ("" when none runs), PO_ST_LEG_SECS and PO_ST_TOTAL_SECS how
# long that leg and the whole stamp have run. The file counts only while the
# stamp that wrote it runs (po_stamp_progress_live: the pid is alive and the
# process is no younger than the stamp, v0.251); one a killed stamp left
# behind is ignored, its pid dead or reused by another process, and never
# removed here (status writes nothing). The newest finished stamp, from its
# event: PO_ST_LAST_LEG its slowest leg among those that ran ("" when the item
# has no stamp event, or an older one without the run's or the legs' seconds:
# unknown, never 0), PO_ST_LAST_LEG_SECS that leg's time, PO_ST_LAST_SECS the
# run's.
po_stamp_facts() {
	local v=$1 file pid='' item='' leg='' ls='' ss='' extra='' now line rest name='' best=-1
	local re='"legs":\[.*\],"seconds":([0-9]+),"(tests|tier|load1|detail)"'
	PO_ST_LEG='' PO_ST_LEG_SECS=0 PO_ST_TOTAL_SECS=0
	PO_ST_LAST_LEG='' PO_ST_LAST_LEG_SECS=0 PO_ST_LAST_SECS=0
	if file=$(po_stamp_progress_file "$v" "$PO_ST_GITDIR") && [[ -r $file ]]; then
		read -r pid item leg ls ss extra <"$file" 2>/dev/null || true
		if [[ $pid =~ ^[1-9][0-9]{0,9}$ && $item == "$v" && $leg =~ ^[A-Za-z0-9_.-]+$ && -z $extra &&
			$ls =~ ^[0-9]{1,12}$ && $ss =~ ^[0-9]{1,12}$ ]] && po_stamp_progress_live "$pid" "$ss"; then
			now=$(date +%s)
			PO_ST_LEG=$leg
			PO_ST_LEG_SECS=$((now > 10#$ls ? now - 10#$ls : 0))
			PO_ST_TOTAL_SECS=$((now > 10#$ss ? now - 10#$ss : 0))
		fi
	fi
	line=${PO_ST_EVENT[$v]:-}
	[[ -n $line && $line =~ $re ]] || return 0
	PO_ST_LAST_SECS=$((10#${BASH_REMATCH[1]}))
	rest=${line#*\"legs\":\[}
	while [[ $rest =~ $PO_JSON_LEG_RE ]]; do
		if [[ ${BASH_REMATCH[3]} != skip && -n ${BASH_REMATCH[5]} ]] && ((10#${BASH_REMATCH[5]} > best)); then
			best=$((10#${BASH_REMATCH[5]})) name=${BASH_REMATCH[1]}
		fi
		rest=${rest#*"${BASH_REMATCH[0]}"}
	done
	((best < 0)) || PO_ST_LAST_LEG=$(po_json_unescape "$name") PO_ST_LAST_LEG_SECS=$best
}

# po_stamp_lines <version>: under an item's worktree line, one line for a
# stamp running now and one for its newest finished stamp, each only when
# there is one. They follow the branch line, whose tail the host's status
# parsers read.
po_stamp_lines() {
	po_stamp_facts "$1"
	[[ -z $PO_ST_LEG ]] || printf '          stamp running: leg %s %s, total %s\n' \
		"$PO_ST_LEG" "$(po_fmt_ms "$PO_ST_LEG_SECS")" "$(po_fmt_ms "$PO_ST_TOTAL_SECS")"
	[[ -z $PO_ST_LAST_LEG ]] || printf '          last stamp: %s (slowest leg %s %s)\n' \
		"$(po_fmt_ms "$PO_ST_LAST_SECS")" "$PO_ST_LAST_LEG" "$(po_fmt_ms "$PO_ST_LAST_LEG_SECS")"
}

# po_owner_line <version>: the item's owner, when owner_column names one.
po_owner_line() {
	local owner
	owner=$(po_item_owner "$1")
	[[ -z $owner ]] || printf '          owner %s\n' "$owner"
}

# po_open_versions: "<version>\t<status>\t<title>\t<where>" for every
# live or held item, first source wins, sorted by version.
po_open_items() {
	local rec v rest s
	local -A seen=()
	for rec in "${PO_ITEMS[@]}"; do
		v=${rec%%$'\t'*}
		rest=${rec#*$'\t'}
		s=${rest%%$'\t'*}
		[[ $s == "$PO_LIVE_STATUS" ]] || po_is_held "$s" || continue
		[[ -n ${seen[$v]+x} ]] && continue
		seen[$v]=1
		printf '%s\n' "$rec"
	done | sort -t$'\t' -k1,1V
}

# po_split_tabs <record>: its tab-separated fields into PO_F, empty
# fields kept (`read` with a tab IFS would merge them).
po_split_tabs() {
	local rest=$1
	PO_F=()
	while [[ $rest == *$'\t'* ]]; do
		PO_F+=("${rest%%$'\t'*}")
		rest=${rest#*$'\t'}
	done
	PO_F+=("$rest")
}

# po_status_json: the DOING items as JSON, `[{"item":"0.9","idle_hours":3,
# "needs_rebase":false}]`; idle_hours is the whole hours of the same idle
# time the report shows, null when the item has no worktree; needs_rebase
# is true when the branch is behind main (v0.181). An item whose stamp is
# running adds `"stamp":{"leg":"test","leg_seconds":75,"total_seconds":200}`,
# and one with a finished stamp `"last_stamp":{"seconds":252,"leg":"test",
# "leg_seconds":190}` (its newest stamp's time and slowest leg), whole
# seconds, the facts of the report's two stamp lines; every other item has
# neither key (v0.248).
po_status_json() {
	local rec v h st sep='' out='['
	while IFS= read -r rec; do
		[[ -n $rec ]] || continue
		po_split_tabs "$rec"
		[[ ${PO_F[1]} == "$PO_LIVE_STATUS" ]] || continue
		v=${PO_F[0]}
		po_item_lines "$v" idle >/dev/null
		h=null
		[[ -z $PO_IDLE_SECS ]] || h=$((PO_IDLE_SECS / 3600))
		po_stamp_facts "$v"
		st=''
		[[ -z $PO_ST_LEG ]] ||
			st+=",\"stamp\":{\"leg\":$(po_json_str "$PO_ST_LEG"),\"leg_seconds\":$PO_ST_LEG_SECS,\"total_seconds\":$PO_ST_TOTAL_SECS}"
		[[ -z $PO_ST_LAST_LEG ]] ||
			st+=",\"last_stamp\":{\"seconds\":$PO_ST_LAST_SECS,\"leg\":$(po_json_str "$PO_ST_LAST_LEG"),\"leg_seconds\":$PO_ST_LAST_LEG_SECS}"
		out+="$sep{\"item\":$(po_json_str "$v"),\"idle_hours\":$h,\"needs_rebase\":$PO_NEEDS_REBASE$st}"
		sep=,
	done < <(po_open_items)
	printf '%s]\n' "$out"
}

po_cmd_status() {
	local idle_limit='' json=0
	while (($# > 0)); do
		case $1 in
		--idle)
			(($# >= 2)) && [[ $2 =~ ^[0-9]+$ ]] || po_usage_die "--idle needs a whole number of minutes"
			idle_limit=$((10#$2 * 60))
			shift 2
			;;
		--json)
			json=1
			shift
			;;
		*) po_usage_die "status: unknown argument '$1'" ;;
		esac
	done
	local main main_sha tag layout_dir
	main=$(po_get layout.main)
	git show-ref --verify --quiet "refs/heads/$main" || po_die "no branch '$main'"
	main_sha=$(po_short "$main")
	po_worktrees_load
	po_backlog_load
	po_stamp_facts_load
	layout_dir="${PO_MAIN_WT%/}/$(po_get layout.worktrees)"
	((json == 0)) || {
		po_status_json
		return 0
	}
	tag=$(po_latest_tag "$main")

	printf 'repo      %s\n' "$PO_MAIN_WT"
	printf 'main      %s %s\n' "$main" "$main_sha"
	if [[ -n $tag ]]; then
		printf 'tag       %s (%s, %s commits behind %s)\n' "$tag" "$(po_short "$tag^{commit}")" \
			"$(git rev-list --count "$tag..$main")" "$main"
	else
		printf 'tag       (none reachable from %s)\n' "$main"
	fi
	printf 'manifest  %s\n' "$PO_MANIFEST_FILE"

	local -a open=() live=() held=() idle_items=()
	local rec v rest s title where
	mapfile -t open < <(po_open_items)
	for rec in "${open[@]}"; do
		rest=${rec#*$'\t'}
		s=${rest%%$'\t'*}
		if [[ $s == "$PO_LIVE_STATUS" ]]; then live+=("$rec"); else held+=("$rec"); fi
	done
	local -A open_branch=()
	for rec in "${open[@]}"; do
		open_branch[$(po_fill "$(po_get layout.branch)" "${rec%%$'\t'*}")]=1
	done

	local section
	for section in DOING HELD; do
		local -a list=()
		if [[ $section == DOING ]]; then list=("${live[@]}"); else list=("${held[@]}"); fi
		printf '\n%s (%s)\n' "$section" "${#list[@]}"
		for rec in "${list[@]}"; do
			po_split_tabs "$rec"
			v=${PO_F[0]} s=${PO_F[1]} title=${PO_F[2]} where=${PO_F[3]}
			if [[ $section == DOING ]]; then
				printf '  %-9s %s  [%s]\n' "$(po_fill "$(po_get versioning.tag)" "$v")" "$title" "$where"
			else
				printf '  %-9s %s  %s  [%s]\n' "$(po_fill "$(po_get versioning.tag)" "$v")" "$s" "$title" "$where"
			fi
			po_owner_line "$v"
			if [[ $section == DOING ]]; then
				po_item_lines "$v" idle
				if [[ -n $idle_limit && -n $PO_IDLE_SECS ]] && ((PO_IDLE_SECS > idle_limit)); then
					idle_items+=("$(po_fill "$(po_get versioning.tag)" "$v")"$'\t'"$PO_IDLE_SECS")
				fi
			else
				po_item_lines "$v"
			fi
			po_stamp_lines "$v"
		done
	done

	# Every registered worktree, classified once, in priority order.
	local i n_main=0 n_prunable=0 n_open=0 n_merged=0 n_unmerged=0
	local -a orphans=() unmerged=() dirty=()
	local -A registered=()
	for i in "${!PO_WT_PATH[@]}"; do
		local p=${PO_WT_PATH[i]} b=${PO_WT_BRANCH[i]} h=${PO_WT_HEAD[i]}
		registered[$p]=1
		if [[ " ${PO_WT_FLAGS[i]} " != *' prunable '* ]]; then
			local n
			po_wt_probe "$p"
			n=$(po_wt_dirty "$p")
			((n == 0)) || dirty+=("$(po_rel "$p")"$'\t'"$n")
		fi
		if ((i == 0)); then
			n_main=$((n_main + 1))
		elif [[ " ${PO_WT_FLAGS[i]} " == *' prunable '* ]]; then
			n_prunable=$((n_prunable + 1))
			orphans+=("$(po_rel "$p")"$'\t'"directory missing (prunable registration)")
		elif [[ -n $b && -n ${open_branch[$b]+x} ]]; then
			n_open=$((n_open + 1))
		elif po_merged "$h" "$main"; then
			n_merged=$((n_merged + 1))
		else
			n_unmerged=$((n_unmerged + 1))
			[[ -z $b ]] && orphans+=("$(po_rel "$p")"$'\t'"detached at $(po_short "$h"), commits not on $main")
		fi
	done
	# Directories in the layout's worktree dir git does not know about.
	if [[ -d $layout_dir ]]; then
		local d
		for d in "$layout_dir"/*/; do
			[[ -d $d ]] || continue
			d=${d%/}
			[[ -n ${registered[$d]+x} ]] ||
				orphans+=("$(po_rel "$d")"$'\t'"directory not registered as a worktree")
		done
	fi

	# Branches with commits main lacks and no open item.
	local br
	while IFS= read -r br; do
		[[ $br == "$main" || -n ${open_branch[$br]+x} ]] && continue
		local ab wt=none
		ab=$(po_ahead_behind "$br" "$main")
		for i in "${!PO_WT_PATH[@]}"; do
			[[ ${PO_WT_BRANCH[i]} == "$br" ]] && wt=$(po_rel "${PO_WT_PATH[i]}")
		done
		unmerged+=("$br"$'\t'"ahead ${ab% *}  behind ${ab#* }  worktree $wt")
	done < <(git for-each-ref --format='%(refname:short)' --no-merged="$main" refs/heads/ | sort -V)

	printf '\nORPHANED WORKTREES (%s)\n' "${#orphans[@]}"
	local o
	for o in "${orphans[@]}"; do
		printf '  %s  %s\n' "${o%%$'\t'*}" "${o#*$'\t'}"
	done
	printf '\nDIRTY WORKTREES (%s)\n' "${#dirty[@]}"
	for o in "${dirty[@]}"; do
		printf '  %s  dirty %s\n' "${o%%$'\t'*}" "${o#*$'\t'}"
	done
	printf '\nUNMERGED BRANCHES WITH NO OPEN ITEM (%s)\n' "${#unmerged[@]}"
	for o in "${unmerged[@]}"; do
		printf '  %s  %s\n' "${o%%$'\t'*}" "${o#*$'\t'}"
	done
	printf '\nWORKTREES  %s registered: main %s, open items %s, merged %s, unmerged %s, prunable %s\n' \
		"${#PO_WT_PATH[@]}" "$n_main" "$n_open" "$n_merged" "$n_unmerged" "$n_prunable"

	if [[ -n $idle_limit ]]; then
		printf '\nIDLE (%s)\n' "${#idle_items[@]}"
		for o in "${idle_items[@]}"; do
			printf '  %-9s idle %s\n' "${o%%$'\t'*}" "$(po_fmt_idle "${o#*$'\t'}")"
		done
	fi

	local -a conflicts=()
	mapfile -t conflicts < <(po_backlog_conflicts)
	if ((${#conflicts[@]} > 0)); then
		printf '\nCONFLICTS (%s) — the backlog disagrees with itself\n' "${#conflicts[@]}"
		local c
		for c in "${conflicts[@]}"; do
			po_split_tabs "$c"
			v=${PO_F[0]} s=${PO_F[1]} where=${PO_F[2]}
			printf '  %s  %s  vs  %s\n' "$(po_fill "$(po_get versioning.tag)" "$v")" "$s" "$where"
		done
		return 3
	fi
	((${#idle_items[@]} == 0)) || return 8
	return 0
}
