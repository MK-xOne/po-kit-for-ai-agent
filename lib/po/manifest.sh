# shellcheck shell=bash
# po-kit: the po.toml reader — the shared foundation every command builds on.
#
# po.toml is read as a deliberately small TOML subset, and anything outside
# it is an error naming the file and line, never a guess:
#   - blank lines and `# comment` lines
#   - `[section]` headers (lowercase letters, digits, `_`), each at most once
#   - one sub-table, `[gate.legs]`, whose keys are free leg names and whose
#     values are shell commands, kept in file order
#   - one more sub-table, `[serve.web]`, with the fixed string keys of the
#     web view's feed URLs (see PO_SCHEMA)
#   - and `[stamp.fast]`, the fast tier of po stamp (see stamp.sh)
#   - `key = "basic string"` or `key = 123`, optionally followed by a
#     `# comment`; the only escapes are \" and \\
#   - `[[team.agent]]`, repeatable: one roster entry each, with the string keys
#     `name` (required, unique), `model` and `role`, kept in file order
#   - `key = true` or `false`, only for the keys in PO_BOOLS
#   - `key = ["a", "b"]`, a one-line array of basic strings, only for the
#     keys in PO_ARRAYS; kept as its strings joined by newlines
#   - `[project] name = "..."`, optional: a label the kit uses to filter a
#     shared `[ready] file` per repo (used by `po ready`)
# Sections and keys are checked against the schema below: a typo is an error,
# not a silently ignored setting.

# section.key -> 1 (required) or 0 (optional). The keys items B-E use are
# known now so a manifest written once stays valid as the kit grows.
declare -gA PO_SCHEMA=(
	[gate.command]=0
	[gate.test_count_cmd]=0
	[gate.test_format]=0
	[gate.test_results_glob]=0
	[gate.run_sentinel]=0
	[gate.drain_secs]=0
	[gate.display]=0
	[gate.scope]=0
	[versioning.scheme]=0
	[versioning.tag]=1
	[versioning.item_commit]=0
	[versioning.admin_prefix]=0
	[versioning.insert_segment]=0
	[versioning.tag_style]=0
	[layout.backlog]=1
	[layout.specs_dir]=1
	[layout.worktrees]=1
	[layout.branch]=1
	[layout.main]=0
	[layout.owner_column]=0
	[docs.decisions]=0
	[docs.rules]=0
	[hooks.on_close]=0
	[kickoff.preamble]=0
	[close.checklist]=0
	[close.require_setup]=0
	[close.memory]=0
	[close.changelog]=0
	[close.changelog_heading]=0
	[land.push]=0
	[land.keep_prefixes]=0
	[stamp.prepare]=0
	[stamp.slow_after]=0
	[stamp.lock_wait_secs]=0
	[stamp.test_files]=0
	[stamp.evidence]=0
	[stamp.test_def]=0
	[stamp.tier]=0
	[stamp.fast.command]=0
	[stamp.fast.always]=0
	[stamp.fast.ignore]=0
	[events.live_days]=0
	[release.source]=0
	[release.pattern]=0
	[release.review]=0
	[project.name]=0
	[team.limits_file]=0
	[team.usage_file]=0
	[team.inactive_file]=0
	[ready.file]=0
	[rig.silence]=0
	[dispatch.order]=0
	[dispatch.notify]=0
	[serve.web.decisions_url]=0
	[serve.web.projects_url]=0
	[serve.web.team_url]=0
	[serve.web.events_url]=0
	[serve.web.answer_url]=0
	[serve.web.stall_minutes]=0
)

# The keys whose value is an array of strings, not a string or an integer.
declare -gA PO_ARRAYS=(
	[kickoff.preamble]=1
	[close.checklist]=1
	[stamp.prepare]=1
	[stamp.test_files]=1
	[stamp.evidence]=1
	[stamp.fast.always]=1
	[stamp.fast.ignore]=1
	[land.keep_prefixes]=1
	[dispatch.order]=1
)

# The keys whose value is a bare true or false (no quotes).
declare -gA PO_BOOLS=(
	[close.require_setup]=1
	[close.memory]=1
	[release.review]=1
	[gate.scope]=1
)

# Defaults for optional keys the kit reads.
declare -gA PO_DEFAULTS=(
	[layout.main]=main
	[versioning.tag_style]=light
	[stamp.slow_after]=300
	[stamp.lock_wait_secs]=3600
	[gate.drain_secs]=5
	[events.live_days]=10
	[rig.silence]=400
	[release.source]=none
	[release.pattern]=release-*
	[close.changelog_heading]='## Unreleased'
)

# The parsed manifest: section.key -> value.
declare -gA PO_MANIFEST=()
PO_MANIFEST_FILE=
# [gate.legs] names in file order; each command is PO_MANIFEST[gate.legs.<name>].
PO_GATE_LEGS=()
# The [[team.agent]] roster, in file order: parallel arrays.
PO_TEAM_NAME=()
PO_TEAM_MODEL=()
PO_TEAM_ROLE=()

po_die() {
	printf 'po: %s\n' "$*" >&2
	exit 2
}

# po_manifest_load <file>: parse <file> into PO_MANIFEST, or die.
po_manifest_load() {
	local file=$1 line lineno=0 section='' key value rest
	local -A seen_sections=()
	[[ -f $file ]] || po_die "manifest not found: $file"
	PO_MANIFEST=()
	PO_MANIFEST_FILE=$file
	PO_GATE_LEGS=()
	PO_TEAM_NAME=() PO_TEAM_MODEL=() PO_TEAM_ROLE=()
	local in_agent=0 n
	while IFS= read -r line || [[ -n $line ]]; do
		lineno=$((lineno + 1))
		local where="$file:$lineno"
		[[ $line == *$'\r'* ]] && po_die "$where: carriage return in manifest"
		# Strip leading and trailing blanks.
		line=${line#"${line%%[![:blank:]]*}"}
		line=${line%"${line##*[![:blank:]]}"}
		[[ -z $line || $line == '#'* ]] && continue
		if [[ $line == '[[team.agent]]' ]]; then
			section=team.agent in_agent=1
			PO_TEAM_NAME+=("") PO_TEAM_MODEL+=("") PO_TEAM_ROLE+=("")
			continue
		fi
		if [[ $line =~ ^\[([a-z0-9_]+|gate\.legs|serve\.web|stamp\.fast)\]$ ]]; then
			in_agent=0
			section=${BASH_REMATCH[1]}
			[[ -n ${seen_sections[$section]:-} ]] &&
				po_die "$where: section [$section] appears twice"
			seen_sections[$section]=1
			po_manifest_known_section "$section" ||
				po_die "$where: unknown section [$section]"
			continue
		fi
		[[ $line =~ ^\[ ]] && po_die "$where: malformed section header: $line"
		if [[ ! $line =~ ^([a-z0-9_]+)[[:blank:]]*=[[:blank:]]*(.*)$ ]]; then
			po_die "$where: expected 'key = value': $line"
		fi
		key=${BASH_REMATCH[1]}
		rest=${BASH_REMATCH[2]}
		[[ -n $section ]] || po_die "$where: key '$key' before any [section]"
		if ((in_agent)); then
			n=$((${#PO_TEAM_NAME[@]} - 1))
			[[ $key == name || $key == model || $key == role ]] ||
				po_die "$where: unknown key '$key' in [[team.agent]]"
			[[ $rest == '"'* ]] || po_die "$where: '$key' in [[team.agent]] must be a \"quoted string\""
			po_manifest_string "$rest" "$where" || exit 2
			value=$PO_PARSED
			case $key in
			name) [[ -z ${PO_TEAM_NAME[n]} ]] || po_die "$where: key 'name' in [[team.agent]] set twice"
				PO_TEAM_NAME[n]=$value ;;
			model) PO_TEAM_MODEL[n]=$value ;;
			role) PO_TEAM_ROLE[n]=$value ;;
			esac
			continue
		fi
		local full="$section.$key"
		[[ $section == gate.legs || -n ${PO_SCHEMA[$full]+x} ]] ||
			po_die "$where: unknown key '$key' in [$section]"
		[[ -n ${PO_MANIFEST[$full]+x} ]] && po_die "$where: key '$key' in [$section] set twice"
		if [[ -n ${PO_ARRAYS[$full]+x} ]]; then
			po_manifest_array "$rest" "$where" || exit 2
			value=$PO_PARSED
		elif [[ -n ${PO_BOOLS[$full]+x} ]]; then
			[[ $rest =~ ^(true|false)([[:blank:]]+#.*)?$ ]] ||
				po_die "$where: key '$key' in [$section] must be true or false, without quotes: $rest"
			value=${BASH_REMATCH[1]}
		elif [[ $rest == '['* ]]; then
			po_die "$where: key '$key' in [$section] is not an array"
		elif [[ $rest == '"'* ]]; then
			po_manifest_string "$rest" "$where" || exit 2
			value=$PO_PARSED
		elif [[ $rest =~ ^([0-9]+)([[:blank:]]+#.*)?$ ]]; then
			value=${BASH_REMATCH[1]}
		else
			po_die "$where: value must be a \"quoted string\" or an integer: $rest"
		fi
		if [[ $section == gate.legs ]]; then
			[[ $rest == '"'* && -n $value ]] || po_die "$where: leg '$key' needs a non-empty \"command\""
			PO_GATE_LEGS+=("$key")
		fi
		PO_MANIFEST[$full]=$value
	done <"$file"
	[[ -n ${seen_sections[gate.legs]:-} && ${#PO_GATE_LEGS[@]} == 0 ]] &&
		po_die "$file: [gate.legs] names no legs"
	[[ ${#PO_GATE_LEGS[@]} -gt 0 && -n ${PO_MANIFEST[gate.command]+x} ]] &&
		po_die "$file: [gate] command and [gate.legs] both define the gate; keep one"
	[[ -z ${PO_MANIFEST[hooks.on_close]+x} || -n ${PO_MANIFEST[hooks.on_close]} ]] ||
		po_die "$file: [hooks] on_close needs a non-empty \"command\""
	[[ -z ${PO_MANIFEST[layout.owner_column]+x} || -n ${PO_MANIFEST[layout.owner_column]} ]] ||
		po_die "$file: [layout] owner_column needs a non-empty \"column name\""
	[[ -z ${PO_MANIFEST[close.changelog]+x} || -n ${PO_MANIFEST[close.changelog]} ]] ||
		po_die "$file: [close] changelog needs a non-empty \"path\""
	[[ -z ${PO_MANIFEST[close.changelog_heading]+x} || ${PO_MANIFEST[close.changelog_heading]} == '## '?* ]] ||
		po_die "$file: [close] changelog_heading must be a \"## heading\" line: ${PO_MANIFEST[close.changelog_heading]}"
	[[ -z ${PO_MANIFEST[land.push]+x} || -n ${PO_MANIFEST[land.push]} ]] ||
		po_die "$file: [land] push needs a non-empty \"command\" (or no [land] section: then po land does not push)"
	if [[ -n ${PO_MANIFEST[land.keep_prefixes]+x} ]]; then
		local kp
		while IFS= read -r kp; do
			[[ -n $kp ]] || po_die "$file: [land] keep_prefixes: an entry must not be empty"
		done <<<"${PO_MANIFEST[land.keep_prefixes]}"
	fi
	[[ -z ${PO_MANIFEST[serve.web.stall_minutes]+x} || ${PO_MANIFEST[serve.web.stall_minutes]} =~ ^[0-9]+$ ]] ||
		po_die "$file: [serve.web] stall_minutes must be an integer (minutes): ${PO_MANIFEST[serve.web.stall_minutes]}"
	[[ -z ${PO_MANIFEST[stamp.slow_after]+x} || ${PO_MANIFEST[stamp.slow_after]} =~ ^[0-9]+$ ]] ||
		po_die "$file: [stamp] slow_after must be an integer (seconds): ${PO_MANIFEST[stamp.slow_after]}"
	[[ -z ${PO_MANIFEST[stamp.lock_wait_secs]+x} || ${PO_MANIFEST[stamp.lock_wait_secs]} =~ ^[0-9]+$ ]] ||
		po_die "$file: [stamp] lock_wait_secs must be an integer (seconds): ${PO_MANIFEST[stamp.lock_wait_secs]}"
	if [[ -n ${PO_MANIFEST[stamp.evidence]+x} ]]; then
		[[ -n ${PO_MANIFEST[stamp.evidence]//[[:space:]]/} ]] ||
			po_die "$file: [stamp] evidence needs at least one path"
		local ev
		while IFS= read -r ev; do
			[[ -n $ev && $ev != /* && $ev != */ ]] && [[ /$ev/ != *//* && /$ev/ != */../* && /$ev/ != */./* ]] ||
				po_die "$file: [stamp] evidence: '$ev' must be a relative file path inside the worktree (no '..', no absolute path)"
		done <<<"${PO_MANIFEST[stamp.evidence]}"
	fi
	[[ ${PO_MANIFEST[stamp.test_files]+x} == "${PO_MANIFEST[stamp.test_def]+x}" ]] ||
		po_die "$file: [stamp] test_def and test_files go together: set both or neither"
	[[ -z ${PO_MANIFEST[stamp.test_files]+x} || -n ${PO_MANIFEST[stamp.test_files]//[[:space:]]/} ]] ||
		po_die "$file: [stamp] test_files needs at least one path"
	if [[ -n ${PO_MANIFEST[stamp.test_def]+x} ]]; then
		[[ -n ${PO_MANIFEST[stamp.test_def]} ]] || po_die "$file: [stamp] test_def must not be empty"
		local rc=0
		grep -qE -- "${PO_MANIFEST[stamp.test_def]}" </dev/null 2>/dev/null || rc=$?
		((rc != 2)) ||
			po_die "$file: [stamp] test_def is not a valid extended regular expression: ${PO_MANIFEST[stamp.test_def]}"
	fi
	[[ -z ${PO_MANIFEST[stamp.tier]+x} || ${PO_MANIFEST[stamp.tier]} == fast || ${PO_MANIFEST[stamp.tier]} == full ]] ||
		po_die "$file: [stamp] tier must be \"fast\" or \"full\": ${PO_MANIFEST[stamp.tier]}"
	[[ -z ${PO_MANIFEST[stamp.fast.command]+x} || ${PO_MANIFEST[stamp.fast.command]} == *'{selected}'* ]] ||
		po_die "$file: [stamp.fast] command must contain {selected} (where the selected test files go): ${PO_MANIFEST[stamp.fast.command]}"
	[[ ${PO_MANIFEST[stamp.tier]:-full} == full || -n ${PO_MANIFEST[stamp.fast.command]+x} ]] ||
		po_die "$file: [stamp] tier = \"fast\": [stamp.fast] command is needed for the fast tier"
	[[ -z ${PO_MANIFEST[events.live_days]+x} || ${PO_MANIFEST[events.live_days]} =~ ^[0-9]+$ ]] ||
		po_die "$file: [events] live_days must be an integer (days): ${PO_MANIFEST[events.live_days]}"
	[[ -z ${PO_MANIFEST[versioning.tag_style]+x} || ${PO_MANIFEST[versioning.tag_style]} == light || ${PO_MANIFEST[versioning.tag_style]} == annotated ]] ||
		po_die "$file: [versioning] tag_style must be \"light\" or \"annotated\": ${PO_MANIFEST[versioning.tag_style]}"
	[[ -z ${PO_MANIFEST[release.source]+x} || ${PO_MANIFEST[release.source]} =~ ^(tag|github|none)$ ]] ||
		po_die "$file: [release] source must be \"tag\", \"github\" or \"none\": ${PO_MANIFEST[release.source]}"
	[[ -z ${PO_MANIFEST[release.pattern]+x} || ${PO_MANIFEST[release.source]:-} == tag ]] ||
		po_die "$file: [release] pattern applies to source \"tag\" only"
	[[ -z ${PO_MANIFEST[release.pattern]+x} || -n ${PO_MANIFEST[release.pattern]} ]] ||
		po_die "$file: [release] pattern must not be empty"
	[[ -z ${PO_MANIFEST[gate.test_format]+x} || ${PO_MANIFEST[gate.test_format]} == libtest || ${PO_MANIFEST[gate.test_format]} == pytest || ${PO_MANIFEST[gate.test_format]} == gradle ]] ||
		po_die "$file: [gate] test_format must be \"libtest\", \"pytest\" or \"gradle\": ${PO_MANIFEST[gate.test_format]}"
	[[ -z ${PO_MANIFEST[gate.test_results_glob]+x} || ${PO_MANIFEST[gate.test_format]:-} == gradle ]] ||
		po_die "$file: [gate] test_results_glob applies to test_format \"gradle\" only"
	[[ -z ${PO_MANIFEST[gate.test_results_glob]+x} || -n ${PO_MANIFEST[gate.test_results_glob]} ]] ||
		po_die "$file: [gate] test_results_glob must not be empty"
	[[ -z ${PO_MANIFEST[gate.run_sentinel]+x} || ${PO_MANIFEST[gate.run_sentinel]} == required ]] ||
		po_die "$file: [gate] run_sentinel must be \"required\": ${PO_MANIFEST[gate.run_sentinel]}"
	[[ -z ${PO_MANIFEST[gate.drain_secs]+x} || ${PO_MANIFEST[gate.drain_secs]} =~ ^[0-9]+$ ]] ||
		po_die "$file: [gate] drain_secs must be an integer (seconds): ${PO_MANIFEST[gate.drain_secs]}"
	[[ -z ${PO_MANIFEST[gate.display]+x} || ${PO_MANIFEST[gate.display]} == none ]] ||
		po_die "$file: [gate] display must be \"none\": ${PO_MANIFEST[gate.display]}"
	local i j
	for i in "${!PO_TEAM_NAME[@]}"; do
		[[ -n ${PO_TEAM_NAME[i]} ]] || po_die "$file: [[team.agent]] number $((i + 1)) needs a non-empty \"name\""
		for ((j = 0; j < i; j++)); do
			[[ ${PO_TEAM_NAME[j]} != "${PO_TEAM_NAME[i]}" ]] ||
				po_die "$file: [[team.agent]] name '${PO_TEAM_NAME[i]}' appears twice"
		done
	done
	local required
	for required in "${!PO_SCHEMA[@]}"; do
		[[ ${PO_SCHEMA[$required]} == 1 && -z ${PO_MANIFEST[$required]+x} ]] &&
			po_die "$file: required key '${required#*.}' missing from [${required%%.*}]"
	done
	po_manifest_check_templates
}

po_manifest_known_section() {
	local k
	[[ $1 == gate.legs ]] && return 0
	for k in "${!PO_SCHEMA[@]}"; do
		[[ ${k%.*} == "$1" ]] && return 0
	done
	return 1
}

# po_manifest_string <text> <where>: read one basic string from the start
# of <text> into PO_PARSED; only a comment may follow it.
po_manifest_string() {
	local text=${1:1} where=$2 out='' c i=0 n
	n=${#text}
	while ((i < n)); do
		c=${text:i:1}
		if [[ $c == "\\" ]]; then
			c=${text:i+1:1}
			case $c in
			'"' | "\\") out+=$c ;;
			*) po_die "$where: unsupported escape \\$c in string" ;;
			esac
			i=$((i + 2))
			continue
		fi
		if [[ $c == '"' ]]; then
			local tail=${text:i+1}
			tail=${tail#"${tail%%[![:blank:]]*}"}
			[[ -z $tail || $tail == '#'* ]] ||
				po_die "$where: unexpected text after string: $tail"
			PO_PARSED=$out
			return 0
		fi
		out+=$c
		i=$((i + 1))
	done
	po_die "$where: unterminated string"
}

# po_manifest_array <text> <where>: read `["a", "b"]` (one line, basic
# strings, optional trailing comment) into PO_PARSED, the strings joined by
# newlines. `[]` gives an empty PO_PARSED; an empty string is a blank line.
po_manifest_array() {
	local text=$1 where=$2 out='' sep='' s
	[[ $text == '['* ]] || po_die "$where: value must be an array of \"strings\": $text"
	text=${text:1}
	text=${text#"${text%%[![:blank:]]*}"}
	while :; do
		if [[ $text == ']'* ]]; then
			text=${text:1}
			text=${text#"${text%%[![:blank:]]*}"}
			[[ -z $text || $text == '#'* ]] ||
				po_die "$where: unexpected text after array: $text"
			PO_PARSED=$out
			return 0
		fi
		[[ $text == '"'* ]] || po_die "$where: array elements must be \"quoted strings\": $text"
		po_manifest_string_prefix "$text" "$where" || exit 2
		s=$PO_PARSED text=$PO_REST
		out+=$sep$s sep=$'\n'
		text=${text#"${text%%[![:blank:]]*}"}
		if [[ $text == ,* ]]; then
			text=${text:1}
			text=${text#"${text%%[![:blank:]]*}"}
			[[ $text != ']'* ]] || po_die "$where: trailing comma in array"
		elif [[ $text != ']'* ]]; then
			po_die "$where: expected ',' or ']' in array: $text"
		fi
	done
}

# po_manifest_string_prefix <text> <where>: read one basic string from the
# start of <text> into PO_PARSED, what follows its closing quote into PO_REST.
po_manifest_string_prefix() {
	local text=${1:1} where=$2 out='' c i=0 n
	n=${#text}
	while ((i < n)); do
		c=${text:i:1}
		if [[ $c == "\\" ]]; then
			c=${text:i+1:1}
			case $c in
			'"' | "\\") out+=$c ;;
			*) po_die "$where: unsupported escape \\$c in string" ;;
			esac
			i=$((i + 2))
			continue
		fi
		if [[ $c == '"' ]]; then
			PO_PARSED=$out PO_REST=${text:i+1}
			return 0
		fi
		out+=$c
		i=$((i + 1))
	done
	po_die "$where: unterminated string"
}

# Every template the kit fills must carry {version} exactly once.
po_manifest_check_templates() {
	local key value rest
	for key in versioning.tag layout.branch versioning.item_commit; do
		[[ -n ${PO_MANIFEST[$key]+x} ]] || continue
		value=${PO_MANIFEST[$key]}
		rest=${value#*\{version\}}
		[[ $rest != "$value" && $rest != *'{version}'* ]] ||
			po_die "$PO_MANIFEST_FILE: '${key#*.}' must contain {version} exactly once: $value"
	done
}

# po_get <section.key>: the value, or its default, or die.
po_get() {
	if [[ -n ${PO_MANIFEST[$1]+x} ]]; then
		printf '%s' "${PO_MANIFEST[$1]}"
	elif [[ -n ${PO_DEFAULTS[$1]+x} ]]; then
		printf '%s' "${PO_DEFAULTS[$1]}"
	else
		po_die "manifest has no '$1'"
	fi
}

# po_fill <template> <version>: substitute {version}.
po_fill() {
	printf '%s' "${1/\{version\}/$2}"
}

# po_unfill <template> <text>: the version <text> was filled from, if
# <text> has the template's shape; non-zero otherwise.
po_unfill() {
	local _pu_v
	po_unfill_into "$1" "$2" _pu_v || return 1
	printf '%s' "$_pu_v"
}

# po_unfill_into <template> <text> <var>: po_unfill without a subshell; sets
# <var> to the version and returns 0, or returns non-zero leaving <var> as it was.
po_unfill_into() {
	local _pu_p=${1%%\{version\}*} _pu_s=${1#*\{version\}} _pu_t=$2
	[[ $_pu_t == "$_pu_p"* && $_pu_t == *"$_pu_s" ]] || return 1
	_pu_t=${_pu_t#"$_pu_p"}
	_pu_t=${_pu_t%"$_pu_s"}
	[[ $_pu_t =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1
	printf -v "$3" '%s' "$_pu_t"
}
