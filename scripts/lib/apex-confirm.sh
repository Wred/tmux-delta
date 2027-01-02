# apex-confirm.sh — the overview of a repo's apex settings that a person accepts
# (github issue #138).
#
# The defaults are only preselected. Nothing is stored until somebody types
# `yes`: a popup that is closed, killed, detached or left with `q` writes
# nothing, and the repo stays unanswered, which grants nothing.
#
# The popup is a speed bump like the terminal check on `authority --grant`, not a
# security boundary: an agent with a shell can send keys to a tmux client.
#
# Sourced by tmux-apex.sh, which has SELF, apex-state.sh and apex-authority.sh.

# _apex_confirm_marker <repo-key> — holds the pid of the repo's open popup.
_apex_confirm_marker() {
	local -a sum=($(print -rn -- "$1" | cksum))
	print -r -- "$APEX_ROOT/.confirm-${sum[1]}"
}

_apex_confirm_open() {
	local pid=""
	[[ -r $1 ]] && pid=$(<"$1")
	[[ $pid == <1-> ]] && kill -0 "$pid" 2>/dev/null
}

# _apex_worker_permissions <agent> — what a worker may do without asking.
_apex_worker_permissions() {
	case "${1:t}" in
		claude) print -r -- "unattended ones use bypassPermissions" ;;
		pi)     print -r -- "pi has no modes: tools run unasked" ;;
		*)      print -r -- "${1:t}'s own, unless a spawn sets flags" ;;
	esac
}

_apex_box() { [[ $1 == yes ]] && print -rn -- "[on ]" || print -rn -- "[off]" }

# _apex_confirm_show <main> <agent> <merge> <self> <reap> <answered> <note>
# Fits a 60x18 terminal.
_apex_confirm_show() {
	local main="$1" agent="$2"
	(( ${#main} <= 56 )) || main="…${main[-55,-1]}"
	print -r -- "Apex settings for this repo"
	print -r -- "  $main"
	if [[ $6 == true ]]; then
		print -r -- "Current settings. Defaults: on, off, on. Change them if,"
		print -r -- "for example, this repo is in production."
	else
		print -r -- "These are the defaults. Change them if, for example,"
		print -r -- "this repo is in production."
	fi
	print ""
	print -r -- "  1 $(_apex_box $3) Auto-merge PRs a reviewer signed off"
	print -r -- "  2 $(_apex_box $4) Merge on apex's own review too"
	print -r -- "  3 $(_apex_box $5) Auto-reap merged work (removes worktrees)"
	print ""
	print -r -- "  Workers: ${agent:t}, with its default model"
	print -r -- "  Permissions: $(_apex_worker_permissions "$agent")"
	print -r -- "  (a spawn's profile or flags can change these)"
	print -r -- "1-3: change one.  yes: accept these and save."
	print -r -- "q: answer later. Nothing is saved or granted."
	[[ -z $7 ]] || print -r -- "$7"
}

# apex_confirm_ask <repo-key> <session> <main> <agent> [only-unanswered]
#
# Asks at the terminal this runs in. 0 when an answer was stored. Only ever
# called behind _apex_interactive.
apex_confirm_ask() {
	local rkey="$1" session="$2" main="$3" agent="$4" only="${5:-}"
	local merge=yes self=no reap=yes answered=false reply note="" rc=0
	if apex_authority_answered "$rkey"; then
		answered=true
		merge=$(apex_authority_get "$rkey")
		self=$(apex_authority_get "$rkey" self_review)
		# Nobody has answered for auto-reap otherwise: the default is preselected.
		! apex_authority_confirmed "$rkey" || reap=$(apex_authority_get "$rkey" auto_reap)
	fi
	while true; do
		[[ -t 1 ]] && print -n '\e[H\e[2J'
		_apex_confirm_show "$main" "$agent" $merge $self $reap $answered "$note"
		note=""
		print -n "> "
		# EOF is a terminal that went away: no answer.
		read -r reply || return 1
		case "${${reply//[[:space:]]/}:l}" in
			yes) break ;;
			1) if [[ $merge == yes ]]; then merge=no self=no; else merge=yes; fi ;;
			2) if [[ $self == yes ]]; then self=no
			   elif [[ $merge == yes ]]; then self=yes
			   else note="Setting 2 needs setting 1."; fi ;;
			3) [[ $reap == yes ]] && reap=no || reap=yes ;;
			q) print "Not answered. Asked again next time apex mode is turned on."
			   return 1 ;;
			"") ;;
			*) note="Type 1, 2, 3, yes or q, then Enter." ;;
		esac
	done

	apex_authority_set "$rkey" "$merge" "$session" "$main" "$self" "$reap" "$only" || rc=$?
	if (( rc == 2 )); then
		print "Already answered elsewhere. Nothing changed."
		return 1
	elif (( rc )); then
		print -u2 "tmux-apex: warning — could not record the answer; it will be asked again"
		return 1
	fi
	[[ -z $session ]] || apex_event "$session" "$(jq -nc --arg k "$rkey" --arg a "$merge" --arg s "$self" --arg r "$reap" \
		'{event:"merge-authority", repo_key:$k, merge:($a == "yes"),
		  self_review:($s == "yes"), auto_reap:($r == "yes"), source:"prompt"}')"
	print ""
	print -r -- "Saved: $(apex_authority_describe "$merge" "$self")"
	print -r -- "$(apex_auto_reap_describe "$reap" true)"
	print -r -- "Change it with '${SELF##*/} authority --ask' in a shell."
}

# _cmd_confirm_popup <session> <main> <agent> — what the popup runs.
_cmd_confirm_popup() {
	local session="$1" main="$2" agent="$3" rkey marker junk
	# A tool call has no terminal, so an agent cannot answer by running this.
	_apex_interactive || _die "_confirm-popup: needs a terminal"
	rkey=$(apex_repo_key "$main") || _die "_confirm-popup: cannot identify $main"
	apex_authority_answered "$rkey" && return 0

	marker=$(_apex_confirm_marker "$rkey")
	_apex_confirm_open "$marker" && return 0
	mkdir -p "$APEX_ROOT"
	print -r -- $$ > "$marker"
	{
		# The popup takes the keyboard while the person may be typing to their
		# agent. What arrives in the first second was not meant as an answer.
		print -r -- "Apex settings…"
		sleep 1
		while read -s -t 0 -k 1 junk; do :; done
		apex_confirm_ask "$rkey" "$session" "$main" "$agent" only-unanswered && sleep 2
	} always {
		rm -f -- "${marker:?}"
	}
}

# apex_confirm_popup <repo-key> <session> <main> <agent>
#
# Opens the question on the client of the manager session that was used last,
# and prints one line on how that went. Does not wait for the answer. The popup
# is started by the server (run-shell -b), so it holds none of the caller's
# output and outlives a tool call.
apex_confirm_popup() {
	local rkey="$1" session="$2" main="$3" agent="$4"
	local marker line client="" inner outer
	local -a f
	local -i cols rows i

	if ! tmux list-commands display-popup >/dev/null 2>&1; then
		print -r -- "not asked: this tmux has no popups (3.2 or later)"
		return 1
	fi
	for line in ${(f)"$(tmux list-clients -t "=$session" -F '#{client_activity} #{client_control_mode} #{client_readonly} #{client_width} #{client_height} #{client_name}' 2>/dev/null | sort -rn)"}; do
		f=(${=line})
		(( ${#f} >= 6 )) && [[ $f[2] == 0 && $f[3] == 0 ]] || continue
		client=$f[6] cols=$f[4] rows=$f[5]
		break
	done
	if [[ -z $client ]]; then
		print -r -- "not asked: no terminal is attached to this session"
		return 1
	fi
	marker=$(_apex_confirm_marker "$rkey")
	if _apex_confirm_open "$marker"; then
		print -r -- "already open on your screen"
		return 0
	fi
	rm -f -- "${marker:?}"

	(( cols > 64 )) && cols=64
	(( rows > 21 )) && rows=21
	inner="env XDG_CACHE_HOME=${(qq):-${APEX_ROOT%/tmux-delta/apex}} PATH=${(qq)PATH} ${(qq)SELF} _confirm-popup ${(qq)session} ${(qq)main} ${(qq)agent}"
	outer="tmux display-popup -c ${(qq)client} -E -w $cols -h $rows ${(qq)inner} >/dev/null 2>&1 || true"
	# run-shell expands formats in its command.
	tmux run-shell -b "${outer//\#/##}" >/dev/null 2>&1

	for (( i = 0; i < 30; i++ )); do
		if [[ -e $marker ]]; then
			print -r -- "open on your screen ($client)"
			return 0
		fi
		sleep 0.1
	done
	print -r -- "not asked: the popup did not open on $client"
	return 1
}
