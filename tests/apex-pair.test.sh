#!/usr/bin/env zsh
# Tests for the paired worker↔reviewer fix/re-review loop (issue #9): the
# state machine in scripts/tmux-apex.sh that relays a reviewer's verdict to
# the worker, re-invokes the reviewer after the worker pushes, and escalates
# to the manager exactly once — when the loop terminates, not per round.
#
# No live agents: tmux is stubbed by a file-backed option store, `gh` records
# its argv, and member state is the real thing under a temp XDG_CACHE_HOME.
#
# Run: tests/apex-pair.test.sh

source "${0:A:h}/lib/hermetic.zsh"

set -u
emulate -L zsh
setopt err_return

ROOT="${0:A:h:h}"
APEX="$ROOT/scripts/tmux-apex.sh"
TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/apex-pair-test.XXXXXX")
trap 'rm -rf "$TMPROOT"' EXIT

typeset -i PASS=0 FAIL=0 rc=0
ok()  { print -- "  ok   $1"; PASS=$(( PASS + 1 )) }
bad() { print -u2 -- "  FAIL $1"; print -u2 -- "       $2"; FAIL=$(( FAIL + 1 )) }
eq() {
	if [[ $2 == $3 ]]; then ok "$1"; else bad "$1" "expected: ${(qqq)2}
       actual  : ${(qqq)3}"; fi
}
contains() {
	if [[ $3 == *$2* ]]; then ok "$1"; else bad "$1" "expected to contain: ${(qqq)2}
       actual             : ${(qqq)3}"; fi
}
lacks() {
	if [[ $3 != *$2* ]]; then ok "$1"; else bad "$1" "expected NOT to contain: ${(qqq)2}
       actual                 : ${(qqq)3}"; fi
}

# ── stub environment ─────────────────────────────────────────────────
BIN="$TMPROOT/bin"
mkdir -p "$BIN"

# tmux stub. Options live in $STUB_OPTS as "scope<TAB>key<TAB>value"; panes
# that exist live in $STUB_PANES, one id per line — every one of them in the
# member session $STUB_PANE_SESSION (STUB_SESSION is the *caller's* session, and
# the caller is often the manager). Only the subset of tmux
# that tmux-apex.sh actually calls is implemented — anything else is a
# silent no-op, which is what a missing tmux feature looks like anyway.
export FAKE_TYPING="${0:A:h}/lib/fake-typing.zsh"
cat > "$BIN/tmux" <<'EOF'
#!/usr/bin/env zsh
source "$FAKE_TYPING"
emulate -L zsh
set -u

_get() {  # _get <scope> <key>
	local line
	while IFS=$'\t' read -r sc k v; do
		[[ $sc == "$1" && $k == "$2" ]] && line="$v"
	done < "$STUB_OPTS"
	print -r -- "${line:-}"
}
_set() {  # _set <scope> <key> <value>
	print -r -- "$1	$2	$3" >> "$STUB_OPTS"
}

# The input box's live contents. Seeded from $STUB_PANE_TEXT and re-seeded
# whenever that changes, so a fixture set between two `settle` runs takes
# effect rather than inheriting the box the previous test left behind.
box_read() {
	if [[ -e "$STUB_SENT.box" ]] &&
		[[ "$(cat "$STUB_SENT.boxseed" 2>/dev/null)" == "${STUB_PANE_TEXT:-}" ]]; then
		cat "$STUB_SENT.box"
	else
		print -r -- "${STUB_PANE_TEXT:-}"
	fi
}
box_write() {
	print -r -- "$1" > "$STUB_SENT.box"
	print -r -- "${STUB_PANE_TEXT:-}" > "$STUB_SENT.boxseed"
}

cmd="$1"; shift
case "$cmd" in
	display-message)
		# -p '#S'  |  -p -t <pane> '#{pane_current_command}'
		local target="" fmt=""
		while (( $# )); do
			case "$1" in
				-p) shift ;;
				-t) target="$2"; shift 2 ;;
				*)  fmt="$1"; shift ;;
			esac
		done
		case "$fmt" in
			'#S')                     print -r -- "$STUB_SESSION" ;;
			'#{pane_current_command}') print -r -- "${STUB_PANE_CMD:-node}" ;;
			'#{pane_in_mode}') print -r -- "${STUB_PANE_MODE:-0}" ;;   # 1: copy mode
		esac
		;;
	show-option)
		local pane_scoped=false target="" key="" global=false
		while (( $# )); do
			case "$1" in
				-p)    pane_scoped=true; shift ;;
				-g)    global=true; shift ;;
				-t)    target="$2"; shift 2 ;;
				-qv|-v|-q) shift ;;
				-gqv)  global=true; shift ;;
				-*)    shift ;;
				*)     key="$1"; shift ;;
			esac
		done
		if $global; then print -r -- ""; else _get "$target" "$key"; fi
		;;
	set-option)
		local target="" key="" val="" unset=false
		while (( $# )); do
			case "$1" in
				-p) shift ;;
				-u) unset=true; shift ;;
				-t) target="$2"; shift 2 ;;
				-*) shift ;;
				*)  if [[ -z $key ]]; then key="$1"; else val="$1"; fi; shift ;;
			esac
		done
		$unset && val=""
		_set "$target" "$key" "$val"
		;;
	list-panes)
		# Liveness is checked session-scoped ("#{session_name}:#{pane_id}"),
		# because tmux recycles pane ids across servers and a bare id can
		# belong to a different session than the member's.
		if [[ ${@[-1]} == *'#{session_name}'* ]]; then
			sed "s|^|${STUB_PANE_SESSION}:|" "$STUB_PANES"
		else
			cat "$STUB_PANES"
		fi
		;;
	send-keys)
		local target=""
		while (( $# )); do
			case "$1" in
				-t) target="$2"; shift 2 ;;
				-l|--) shift ;;
				# Submitting empties the box, unless the test is modelling a
				# swallowed Enter.
				# STUB_ON_ENTER is what happens elsewhere at that moment.
				Enter) [[ -n ${STUB_PANE_NO_DRAIN:-} ]] || box_write ""
				   [[ -z ${STUB_ON_ENTER:-} ]] || eval "$STUB_ON_ENTER"
				   shift ;;
				# Key names, not text: cursor/kill keys from _clear_pane_input.
				C-e) shift ;;
				C-u) [[ -n ${STUB_PANE_NO_CLEAR:-} ]] || box_write ""; shift ;;
				# Literal text lands in the box, appended to whatever survived
				# clearing — the splice.
				*) print -r -- "$target	$1" >> "$STUB_SENT"
				   box_write "$(box_read)$1"; shift ;;
			esac
		done
		;;
	# The input box is real state, not a canned pair of reads: $STUB_SENT.box
	# holds its current contents, C-u empties it, a literal send appends to
	# whatever is there, and Enter empties it. That is what lets one fixture
	# distinguish the shapes the delivery code cares about — a box that drains,
	# one that will not (STUB_PANE_NO_DRAIN), and a draft that will not clear
	# so our text is spliced onto it (STUB_PANE_NO_CLEAR). Canned reads could
	# not: the residue the splice check strips is read *before* we type, and a
	# stub that cannot tell before from after has to answer both with one
	# string (issue #22).
	#
	# STUB_PANE_TEXT is the box's initial contents, bare text — the stub draws
	# the frame. File-backed because the stub is a fresh process per call.
	#
	# STUB_PANE_BUSY adds an orthogonal shape: a trailing line that differs on
	# every read, i.e. an agent mid-turn repainting a spinner while the box
	# keeps our text. A frozen box alone is a byte-frozen pane, which the send
	# path reads as a genuine stall (issue #24), so a test that wants the busy
	# reading has to say so.
	capture-pane)
		# STUB_PANE_DRAIN_AFTER models the shape the relay's longer confirmation
		# window exists for: the Enter *did* land, but the box only visibly
		# drains after N reads because the pane was busy redrawing in between.
		# Read with a ceiling below N it looks unconfirmed; with a ceiling above
		# N, delivered. That difference is the whole of the issue #29 fix, so it
		# needs a fixture that can be read both ways rather than one that is
		# permanently undrainable.
		if [[ -n ${STUB_PANE_DRAIN_AFTER:-} ]]; then
			local reads
			reads=$(( $(cat "$STUB_SENT.reads" 2>/dev/null || print 0) + 1 ))
			print -n -- "$reads" > "$STUB_SENT.reads"
			(( reads > STUB_PANE_DRAIN_AFTER )) && box_write ""
		fi
		busy_line() {
			[[ -n ${STUB_PANE_BUSY:-} ]] || return 0
			local n
			n=$(( $(cat "$STUB_SENT.busy" 2>/dev/null || print 0) + 1 ))
			print -n -- "$n" > "$STUB_SENT.busy"
			print -r -- "esc to interrupt · $n tokens"
		}
		# STUB_PANE_SCREEN is a file to show instead, as of a dialog.
		[[ -z ${STUB_PANE_SCREEN:-} ]] || { cat "$STUB_PANE_SCREEN"; exit 0 }
		local box
		box=$(box_read)
		[[ -n $box ]] && print -r -- "│ > ${box}   │"
		busy_line
		exit 0
		;;
	has-session)  exit 0 ;;
	run-shell)    print -r -- "$*" >> "$STUB_TIMERS"; exit 0 ;;   # settle callbacks are driven explicitly here
	*)            exit 0 ;;
esac
EOF

export GH_REFUSE="$ROOT/tests/lib/gh-refuse"
# gh stub: record argv so a `gh pr ready` (a real, outward-facing state
# change on the PR) can be asserted on, and fail on demand.
cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GH"
"$GH_REFUSE" "$@" || exit 1
[ -n "${STUB_GH_FAIL:-}" ] && exit 1
case "$*" in
	*"pr view"*"--json state --jq"*) printf '%s\n' "${STUB_GH_PR_STATE:-OPEN}" ;;
	*"pr view"*"--jq"*)
		if [ -n "${STUB_GH_COMMENTS:-}" ]; then
			printf '%s\n' "$STUB_GH_COMMENTS"
		else
			# No fixed count was pinned: simulate a comment landing every
			# time this is queried, so a round's baseline-stamp query and
			# its later verdict query never collide on the same number —
			# tests that don't care about the exact count (most of them)
			# don't have to hand-simulate new comments every round.
			n=$(( $(cat "$STUB_GH.count" 2>/dev/null || echo 0) + 1 ))
			printf '%s\n' "$n" > "$STUB_GH.count"
			printf '%s\n' "$n"
		fi
		;;
	*"pulls/"*"/comments"*"--jq"*) printf '%s\n' "${STUB_GH_INLINE:-0}" ;;
esac
exit 0
EOF
chmod +x "$BIN/tmux" "$BIN/gh"

# git stub: `ls-remote` only — everything else is the real thing, because the
# worktree below is a real repo and the code under test reads a real branch
# name out of it. The loop's "did the branch move?" check (issue #48) asks the
# remote, and there is no remote here to ask.
#
# The default answers with a *different* SHA on every read, so a round's
# baseline stamp and the later comparison never collide: that is the pushed
# case, which is what almost every test in this file means by "the worker went
# idle". Tests that mean "nothing was pushed" pin STUB_GIT_HEAD to a fixed
# value; STUB_GIT_ABSENT models a branch the remote does not have at all, and
# STUB_GIT_LSREMOTE_FAIL an unreachable one. STUB_GIT_HANG models the nastier
# case the bound exists for: a remote that accepts and then says nothing. The
# stub keeps a child holding stdout open while it stalls, because that is what
# git's transport helper does and what makes the stall survive killing git.
cat > "$BIN/git" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
	[ "$a" = "ls-remote" ] || continue
	[ -n "${STUB_GIT_LSREMOTE_FAIL:-}" ] && exit 128
	if [ -n "${STUB_GIT_HANG:-}" ]; then
		: > "$STUB_GIT.hang"
		sleep 60 &
		sleep 60
		exit 0
	fi
	[ -n "${STUB_GIT_ABSENT:-}" ] && exit 0
	if [ -n "${STUB_GIT_HEAD:-}" ]; then
		printf '%s\trefs/heads/stub\n' "$STUB_GIT_HEAD"
	else
		n=$(( $(cat "$STUB_GIT.n" 2>/dev/null || echo 0) + 1 ))
		printf '%s\n' "$n" > "$STUB_GIT.n"
		printf '%040d\trefs/heads/stub\n' "$n"
	fi
	exit 0
done
exec /usr/bin/git "$@"
EOF
chmod +x "$BIN/git"
export PATH="$BIN:$PATH"

# Own the temp dir, so the leak check at the end of the issue #48 section can
# assert on an empty glob without racing a real apex process on the box.
export TMPDIR="$TMPROOT/tmp"
mkdir -p "$TMPDIR"

export XDG_CACHE_HOME="$TMPROOT/cache"
export STUB_OPTS="$TMPROOT/opts.tsv"
export STUB_PANES="$TMPROOT/panes"
export STUB_PANE_SESSION=wt
export STUB_SENT="$TMPROOT/sent.tsv"
export STUB_GH="$TMPROOT/gh.log"
export STUB_TIMERS="$TMPROOT/timers"
# Not a log: only `$STUB_GIT.n` is used, as the ls-remote stub's SHA counter.
export STUB_GIT="$TMPROOT/git-stub"
export STUB_SESSION=mgr
export TMUX=fake-socket

MGR=mgr
WORKER='wt:%1'
REVIEWER='wt:%2'
MEMBERS="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/members"
EVENTS="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/events.jsonl"

# `_die` exits non-zero; every failure here is asserted on its message, so
# swallow the status rather than tripping err_return.
apex() { "$APEX" "$@" 2>&1 || true }
# Last event of a given type, as compact JSON ("" if none).
ev() { jq -c --arg e "$1" 'select(.event == $e)' "$EVENTS" 2>/dev/null | tail -1 }
# How many events of a given type the log holds.
ev_count() { jq -c --arg e "$1" 'select(.event == $e)' "$EVENTS" 2>/dev/null | wc -l | tr -d ' ' }

mget() { jq -r --arg k "$2" '.[$k] // "" | tostring' "$MEMBERS/$1.json" }

# reset [--no-link] [--max N] — rebuild a clean two-member world.
reset() {
	local nolink=false max=5 a
	for a in "$@"; do
		case "$a" in --no-link) nolink=true ;; --max=*) max="${a#--max=}" ;; esac
	done
	rm -rf "$XDG_CACHE_HOME" "$STUB_OPTS" "$STUB_PANES" "$STUB_SENT" "$STUB_GH" "$STUB_GH.count" "$STUB_SENT.box" "$STUB_SENT.boxseed" "$STUB_SENT.busy" "$STUB_SENT.reads"
	mkdir -p "$MEMBERS"
	: > "$STUB_OPTS"; : > "$STUB_SENT"; : > "$STUB_GH"; : > "$STUB_TIMERS"
	printf '%%1\n%%2\n' > "$STUB_PANES"
	unset STUB_GH_FAIL

	print -r -- "mgr	@apex_role	manager"   >> "$STUB_OPTS"
	print -r -- "mgr	@apex_repo	$ROOT"     >> "$STUB_OPTS"
	print -r -- "%1	@apex_role	worker"    >> "$STUB_OPTS"
	print -r -- "%1	@apex_session	$MGR"      >> "$STUB_OPTS"
	print -r -- "%1	@apex_task	issue:9"   >> "$STUB_OPTS"
	print -r -- "%2	@apex_role	monitor"   >> "$STUB_OPTS"
	print -r -- "%2	@apex_session	$MGR"      >> "$STUB_OPTS"
	print -r -- "%2	@apex_task	pr:42"     >> "$STUB_OPTS"

	local m
	mkdir -p "$TMPROOT/wt"
	# A real repo on a real branch: _pair_pushed_head resolves the branch name
	# with git and treats a detached or non-repo worktree as unknowable, which
	# would make every push check fail open and assert nothing.
	if [[ ! -d $TMPROOT/wt/.git ]]; then
		/usr/bin/git -C "$TMPROOT/wt" init -q -b apex-issue-9
		/usr/bin/git -C "$TMPROOT/wt" -c user.email=t@t -c user.name=t \
			commit -q --allow-empty -m seed
	fi
	unset STUB_GIT_HEAD STUB_GIT_ABSENT STUB_GIT_LSREMOTE_FAIL STUB_GIT_HANG
	rm -f "$STUB_GIT.n" "$STUB_GIT.hang"
	for m in "$WORKER" "$REVIEWER"; do
		jq -nc --arg wt "$TMPROOT/wt" --argjson t 1 '{agent:"claude", worktree:$wt, status:"idle",
			seq:1, pinged_seq:1, spawned_at:$t, updated_at:$t}' > "$MEMBERS/$m.json"
	done
	jq -c '.role="worker"'  "$MEMBERS/$WORKER.json"   > "$TMPROOT/w" && mv "$TMPROOT/w" "$MEMBERS/$WORKER.json"
	jq -c '.role="monitor" | .review_pr="42"' "$MEMBERS/$REVIEWER.json" > "$TMPROOT/r" && mv "$TMPROOT/r" "$MEMBERS/$REVIEWER.json"

	$nolink && return 0
	apex link --worker "$WORKER" --reviewer "$REVIEWER" --pr 42 --max-rounds "$max" >/dev/null
	: > "$STUB_SENT"   # drop the initial reviewer briefing
}

# verdict / worker_verdict — `verdict` reads the *calling* pane, so it has to
# run as the member recording it, not as the manager.
verdict()        { STUB_SESSION=wt TMUX_PANE=%2 "$APEX" verdict "$@" 2>&1 || true }
worker_verdict() { STUB_SESSION=wt TMUX_PANE=%1 "$APEX" verdict "$@" 2>&1 || true }

# settle <member> — one working→idle cycle: bump the member's seq the way the
# Stop hook would, then fire the deferred callback tmux would have run.
# _settle dedupes on settled_seq, so re-settling the same seq is a no-op.
settle() {
	local seq; seq=$(( $(mget "$1" seq) + 1 ))
	jq -c --argjson s "$seq" '.seq = $s' "$MEMBERS/$1.json" > "$TMPROOT/s" \
		&& mv "$TMPROOT/s" "$MEMBERS/$1.json"
	apex _settle "$1" "$MGR" "$seq"
}
sent_to() { awk -F'\t' -v p="$1" '$1==p{print $2}' "$STUB_SENT" }

# ── link ─────────────────────────────────────────────────────────────
print "link"
reset --no-link
out=$(apex link --worker "$WORKER" --reviewer "$REVIEWER" --pr 42)
contains "link reports the PR"        "PR #42"      "$out"
eq       "worker records its role"    worker        "$(mget "$WORKER" pair_role)"
eq       "reviewer records its role"  reviewer      "$(mget "$REVIEWER" pair_role)"
eq       "worker points at reviewer"  "$REVIEWER"   "$(mget "$WORKER" pair)"
eq       "reviewer points at worker"  "$WORKER"     "$(mget "$REVIEWER" pair)"
eq       "loop starts active"         active        "$(mget "$WORKER" pair_state)"
eq       "reviewer moves first"       reviewer      "$(mget "$WORKER" pair_turn)"
eq       "default round cap applied"  5             "$(mget "$WORKER" pair_max_rounds)"
# The reviewer is already running its own prompt and cannot know about the
# verdict protocol unless linking tells it.
contains "link briefs the reviewer"   "tmux-apex.sh verdict" "$(sent_to %2)"
# A linked reviewer may not have been spawned with the review skill (#93).
contains "…and names the review skill in its agent's syntax" \
	"delta-review skill (/delta-review 42)" "$(sent_to %2)"
lacks    "link does not nudge the worker" "verdict"          "$(sent_to %1)"

out=$(apex link --worker "$WORKER" --reviewer "$WORKER" --pr 42)
contains "linking a member to itself is refused" "must be different" "$out"
out=$(apex link --worker "$WORKER" --reviewer 'wt:%9' --pr 42)
contains "linking a non-member is refused" "not a member" "$out"

# ── reviewer found findings → relay to worker ────────────────────────
print "\nreviewer with findings relays to the worker"
reset
verdict --findings 3 --note 'unquoted vars' >/dev/null
eq "verdict is stamped with the round" 1 "$(mget "$REVIEWER" verdict_round)"
eq "verdict count is stored"           3 "$(mget "$REVIEWER" verdict_findings)"

settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "worker is told the finding count" "3 finding(s)"      "$relayed"
contains "worker is told how the finding was recorded" "noted inline" "$relayed"
contains "the reviewer's note is passed on" "unquoted vars"     "$relayed"
contains "worker is told not to wait"       "Do NOT message the manager" "$relayed"
eq "round advances on both halves (worker)"   2 "$(mget "$WORKER" pair_round)"
eq "round advances on both halves (reviewer)" 2 "$(mget "$REVIEWER" pair_round)"
eq "the turn passes to the worker"       worker "$(mget "$WORKER" pair_turn)"
lacks "nothing is sent to the reviewer yet" "re-review" "$(sent_to %2)"
# The whole point: no manager ping for an intermediate round.
eq "manager is not pinged mid-loop" "" "$(apex pending)"

# ── worker pushed → re-invoke reviewer ───────────────────────────────
print "\nworker idle re-invokes the reviewer"
settle "$WORKER" >/dev/null
relayed=$(sent_to %2)
contains "reviewer is asked to re-review"  "Re-review"           "$relayed"
contains "re-review names the PR"          "delta-review skill (/delta-review 42)" "$relayed"
# …in the reviewer's own syntax: this pair's reviewer is claude, so check a pi
# one against the message builder directly (#93).
relayed=$(SCRIPTS="$ROOT/scripts" zsh -c 'eval "$(sed -n "/^_pair_reviewer_msg()/,/^}/p" "$SCRIPTS/tmux-apex.sh")"
	_pair_reviewer_msg 42 2 rereview pi')
contains "a pi reviewer's re-review names the skill pi's way" "/skill:delta-review 42" "$relayed"
contains "re-review re-states the verdict duty" "verdict --none" "$relayed"
eq "the turn passes back to the reviewer" reviewer "$(mget "$WORKER" pair_turn)"
eq "manager still not pinged" "" "$(apex pending)"

# ── worker went idle without pushing (issue #48) ─────────────────────
#
# Idle is the only signal the transition carries, and a worker parked on a
# human decision — exactly what its prompt tells it to do — looks identical to
# one that pushed the round's fixes. Relaying anyway spent a round of the cap
# on re-reviewing an unchanged commit, which is what happened on PR #46.
print "\nworker idle without a push does not relay"
reset
# Pin the remote tip: the reviewer's relay stamps this as round 2's baseline,
# and the worker's idle reads back the same value.
export STUB_GIT_HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
verdict --findings 2 >/dev/null
settle "$REVIEWER" >/dev/null
eq "the baseline is stamped on the worker"   "$STUB_GIT_HEAD" "$(mget "$WORKER" pair_worker_head)"
eq "and on the reviewer"                     "$STUB_GIT_HEAD" "$(mget "$REVIEWER" pair_worker_head)"
: > "$STUB_SENT"

settle "$WORKER" >/dev/null
lacks "the reviewer is not asked to re-review" "Re-review" "$(sent_to %2)"
eq "the turn stays with the worker"    worker   "$(mget "$WORKER" pair_turn)"
eq "the round is not spent"            2        "$(mget "$WORKER" pair_round)"
eq "the loop stays active"             active   "$(mget "$WORKER" pair_state)"
contains "and it is recorded"          '"event":"pair-no-push"' "$(ev pair-no-push)"

# A worker that stopped without doing the work is the manager's problem, not
# the reviewer's, so the transition falls through to `pending` rather than
# being swallowed by the loop.
out=$(apex pending)
contains "the manager is told"                 "PAIRED REVIEW WAITING" "$out"
contains "and told what it means"              "without pushing anything" "$out"
contains "and that no round was spent"         "no round was spent"    "$out"
contains "and where to look"                   "worker's pane"         "$out"
eq "reported once, not per pane" 1 "$(print -r -- "$out" | grep -c 'PAIRED REVIEW WAITING')"
# One-shot, like every other pair message: a worker parked on a decision the
# manager has already been handed must not re-interrupt it every transition.
apex pending --mark-delivered >/dev/null
eq "and not repeated once delivered" "" "$(apex pending)"
eq "the message is cleared" "" "$(mget "$WORKER" pair_message)"

print "\n…and the loop resumes on its own once the push lands"
export STUB_GIT_HEAD=cafebabecafebabecafebabecafebabecafebabe
settle "$WORKER" >/dev/null
contains "the reviewer is finally asked to re-review" "Re-review" "$(sent_to %2)"
eq "the turn passes back to the reviewer" reviewer "$(mget "$WORKER" pair_turn)"
unset STUB_GIT_HEAD

# "Moved" has to mean pushed, not committed: the reviewer reads the PR, so a
# commit only the worktree has is no more reviewable than no commit at all.
print "\na local commit that was never pushed does not count as movement"
reset
export STUB_GIT_HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"
/usr/bin/git -C "$TMPROOT/wt" -c user.email=t@t -c user.name=t \
	commit -q --allow-empty -m 'local only'
settle "$WORKER" >/dev/null
lacks "an unpushed commit still does not relay" "Re-review" "$(sent_to %2)"
contains "the manager is told instead" "PAIRED REVIEW WAITING" "$(apex pending)"
unset STUB_GIT_HEAD

# The check exists to catch one recognisable non-event. When it cannot see —
# offline remote, no worktree — it must not be the thing that stops a loop
# which would otherwise run: fail open, exactly as before the check existed.
print "\nan unreachable remote falls open to the old behaviour"
reset
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"
export STUB_GIT_LSREMOTE_FAIL=1
settle "$WORKER" >/dev/null
contains "the relay still goes out" "Re-review" "$(sent_to %2)"
eq "and the turn still passes" reviewer "$(mget "$WORKER" pair_turn)"
unset STUB_GIT_LSREMOTE_FAIL

# The settle path is unattended, so a remote that accepts the connection and
# then goes quiet must not hold the loop for the transport's own timeout. A
# 1s bound here; the assertion that matters is that it returns at all, and
# that hitting the bound lands in the same fail-open case as unreachable.
print "\na silent remote is bounded rather than waited on"
reset
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"
export STUB_GIT_HANG=1 APEX_PAIR_HEAD_TIMEOUT=1
t0=$SECONDS
settle "$WORKER" >/dev/null
elapsed=$(( SECONDS - t0 ))
if (( elapsed < 20 )); then bounded=bounded; else bounded="waited ${elapsed}s"; fi
eq "the probe gives up quickly" bounded "$bounded"
contains "and a silent remote falls open too" "Re-review" "$(sent_to %2)"
eq "with the turn passed" reviewer "$(mget "$WORKER" pair_turn)"
unset STUB_GIT_HANG APEX_PAIR_HEAD_TIMEOUT

# A set-but-nonsense bound must not quietly disable the check it bounds. `0`
# is the case that matters: it is the conventional spelling of "no timeout",
# and unvalidated it made every probe report 124 and every turn fail open.
print "\na nonsense bound falls back instead of disabling the check"
reset
export STUB_GIT_HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef APEX_PAIR_HEAD_TIMEOUT=0
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"
settle "$WORKER" >/dev/null
lacks "the no-push hold still holds" "Re-review" "$(sent_to %2)"
contains "and the manager is still told" "PAIRED REVIEW WAITING" "$(apex pending)"
unset STUB_GIT_HEAD APEX_PAIR_HEAD_TIMEOUT

print "\nand so does a baseline that was never stamped"
reset
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
# Model a loop linked before this field existed, or one whose baseline query
# failed at stamp time: the field is empty, not a stale SHA.
jq -c '.pair_worker_head = ""' "$MEMBERS/$WORKER.json" > "$TMPROOT/nb" \
	&& mv "$TMPROOT/nb" "$MEMBERS/$WORKER.json"
: > "$STUB_SENT"
export STUB_GIT_HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
settle "$WORKER" >/dev/null
contains "no baseline means relay" "Re-review" "$(sent_to %2)"
unset STUB_GIT_HEAD

# A branch the remote has never heard of is a knowable answer, not an unknown
# one, and it is the answer a worker that has pushed nothing at all gives. It
# must not read as "cannot tell" and fail open — that is the whole of #46.
print "\na branch absent from the remote is a definite no-push"
reset
export STUB_GIT_ABSENT=1
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
eq "absence is stamped distinguishably" "-" "$(mget "$WORKER" pair_worker_head)"
: > "$STUB_SENT"
settle "$WORKER" >/dev/null
lacks "and still-absent does not relay" "Re-review" "$(sent_to %2)"
contains "the manager is told" "PAIRED REVIEW WAITING" "$(apex pending)"
unset STUB_GIT_ABSENT

# A probe killed while it is stalled is the case a trap could not cover: zsh
# runs no TRAPEXIT for an untrapped fatal signal, and `_settle` arms nothing.
# `_git_bounded` unlinks the file before git starts rather than cleaning it up
# afterwards, so there is nothing for the signal to strand.
print "\na probe killed mid-stall strands nothing"
reset
export STUB_GIT_HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
unset STUB_GIT_HEAD
export STUB_GIT_HANG=1 APEX_PAIR_HEAD_TIMEOUT=30
seq=$(( $(mget "$WORKER" seq) + 1 ))
jq -c --argjson s "$seq" '.seq = $s' "$MEMBERS/$WORKER.json" > "$TMPROOT/s" \
	&& mv "$TMPROOT/s" "$MEMBERS/$WORKER.json"
apex _settle "$WORKER" "$MGR" "$seq" >/dev/null 2>&1 &
probe_pid=$!
# Wait for the stall itself, not a fixed time: on a loaded machine the probe
# may take longer than any guess to get as far as ls-remote.
for i in {1..250}; do
	[[ -e $STUB_GIT.hang ]] && break
	sleep 0.1
done
# The whole tree. `$!` is only the shell running apex(): killing that alone
# leaves tmux-apex.sh waiting out its git timeout, after which it relays into
# the member records that later cases are using.
tree=($probe_pid)
for (( i = 1; i <= ${#tree}; i++ )); do
	tree+=(${(f)"$(pgrep -P $tree[i] || true)"})
done
# `|| true` on both: the suite runs under err_return, and reaping a job that
# died of a signal is a 143 that must not abort the run.
kill -TERM $tree 2>/dev/null || true
wait $probe_pid 2>/dev/null || true
survivors() { local p; for p in $tree; do kill -0 $p 2>/dev/null && print $p; done; true }
for i in {1..50}; do [[ -z $(survivors) ]] && break; sleep 0.1; done
eq "nothing of the killed probe survives it" "" "$(survivors)"
unset STUB_GIT_HANG APEX_PAIR_HEAD_TIMEOUT
# Without this the assertion below could pass by killing before the probe
# ever opened anything.
eq "the kill really landed mid-probe" 1 "$([[ -e $STUB_GIT.hang ]] && print 1 || print 0)"
stranded=( $TMPDIR/tmux-apex-git.*(N) )
eq "the killed probe stranded nothing" 0 "${#stranded}"

# Every probe above created a file for git's stdout (see `_git_bounded`).
# None of them may still be here either.
leaked=( $TMPDIR/tmux-apex-git.*(N) )
eq "no probe leaked its stdout temp file" 0 "${#leaked}"

# ── termination: no findings left ────────────────────────────────────
print "\nempty verdict terminates the loop"
reset
verdict --none >/dev/null
settle "$REVIEWER" >/dev/null
contains "the PR is flipped out of draft" "pr ready 42" "$(cat "$STUB_GH")"
eq "loop is marked complete (worker)"   complete "$(mget "$WORKER" pair_state)"
eq "loop is marked complete (reviewer)" complete "$(mget "$REVIEWER" pair_state)"
lacks "no further relay to the worker" "finding(s)" "$(sent_to %1)"

out=$(apex pending)
contains "manager is finally pinged"          "READY FOR HUMAN REVIEW" "$out"
contains "the ping is framed as a merge call" "merge decision"         "$out"
contains "the ping says the draft was lifted" "ready-for-review"       "$out"
eq "and only about the PR, once" 1 "$(print -r -- "$out" | grep -c 'READY FOR HUMAN')"
# Escalating twice — once per pane — is exactly the noise this replaces.
eq "the reviewer pane is not reported separately" 1 "$(print -r -- "$out" | wc -l | tr -d ' ')"

# What happens after a clean loop is this repo's answer to the merge-authority
# question (#41/#46), not a fixed fact. The message above used to assert
# "nothing is left for an agent to do", which was written before the grant
# existed and contradicted the skill on any repo where merging is granted
# (issue #49). Above, nobody has granted anything, so it is right by accident;
# these two pin it to the grant.
contains "an ungranted repo is told not to merge" "do not merge" "$out"
contains "and what to do instead"  "ready-and-ineligible" "$out"

print "\n…and the completion message follows the merge grant"
reset
# The grant is per-repo and resolved from the manager's *recorded* repo, so the
# manager file has to name one — a manager that does not is `unknown`, which
# fail-closed treats as no grant (and is what the block above exercises).
APEX_JSON="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/apex.json"
jq -nc --arg r "$ROOT" '{repo:$r}' > "$APEX_JSON"
APEX_AUTHORITY_UNATTENDED_GRANT=1 apex authority --grant --json >/dev/null
verdict --none >/dev/null
settle "$REVIEWER" >/dev/null
out=$(apex pending)
contains "a granted repo is still reported as ready" "READY FOR HUMAN REVIEW" "$out"
contains "but told the merge is its own to finish" "yours to finish" "$out"
contains "against the criteria, not on its own judgement" "merge criteria" "$out"
lacks "and is not told to stand down" "do not merge" "$out"
# The reviewer here is an independent one, so this needs the merge axis only —
# saying otherwise would send the manager to ask for a grant it does not need.
lacks "nor to ask for the self-review axis" "self-review axis is" "$out"
APEX_AUTHORITY_UNATTENDED_GRANT=1 apex authority --revoke --json >/dev/null

# A failed `gh pr ready` must still reach the human, and say so, rather than
# silently reporting a PR as ready when it is still a draft.
print "\ngh pr ready failure still escalates"
reset
export STUB_GH_FAIL=1
verdict --none >/dev/null
settle "$REVIEWER" >/dev/null
unset STUB_GH_FAIL
out=$(apex pending)
contains "failure is surfaced"        "Could not flip PR #42" "$out"
contains "failure names the manual fix" "gh pr ready 42"      "$out"
eq "loop still terminates" complete "$(mget "$WORKER" pair_state)"

# ── termination: no verdict recorded ─────────────────────────────────
# "no verdict" and "no findings" are different states; guessing between them
# silently flips a PR to ready-for-review.
print "\nreviewer idle without a verdict escalates instead of guessing"
reset
settle "$REVIEWER" >/dev/null
out=$(apex pending)
contains "stuck ping explains why"   "without recording a verdict" "$out"
contains "stuck ping offers a resume" "pair-resume"                "$out"
eq "loop is marked stuck"  stuck "$(mget "$WORKER" pair_state)"
lacks "the PR is left as a draft" "pr ready" "$(cat "$STUB_GH")"
lacks "the worker is not asked to fix anything" "finding(s)" "$(sent_to %1)"

# ── loop cap ─────────────────────────────────────────────────────────
print "\nthe round cap escalates rather than ping-ponging forever"
reset --max=2
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
eq "round 1 relays normally" 2 "$(mget "$WORKER" pair_round)"
settle "$WORKER" >/dev/null
: > "$STUB_SENT"
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
out=$(apex pending)
contains "cap ping names the cap"        "round 2 of 2" "$out"
contains "cap ping says they diverged"   "not converging" "$out"
eq "loop is marked stuck" stuck "$(mget "$WORKER" pair_state)"
eq "no third round is relayed" "" "$(sent_to %1)"
lacks "the PR is left as a draft" "pr ready" "$(cat "$STUB_GH")"

# Resuming at the cap without raising it would re-invoke the reviewer for a
# full turn, collect duplicate PR comments, and land back in `stuck` on its
# first finding. Refuse instead of pretending to resume. (PR #13 review.)
out=$(apex pair-resume "$WORKER")
contains "resume at the cap is refused"  "already at the cap" "$out"
contains "refusal names the way out"     "--max-rounds"       "$out"
eq "loop is left stuck" stuck "$(mget "$WORKER" pair_state)"
eq "and the reviewer is not woken for nothing" "" "$(sent_to %2)"

out=$(apex pair-resume "$WORKER" --max-rounds 2)
contains "a cap that is not actually higher is refused" "not above the current cap" "$out"

out=$(apex pair-resume "$WORKER" --max-rounds 4)
contains "pair-resume restarts the round" "Resumed the loop" "$out"
contains "and reports the new cap"        "round 2 of 4"     "$out"
eq "loop is active again" active "$(mget "$WORKER" pair_state)"
eq "the raised cap lands on both halves (worker)"   4 "$(mget "$WORKER" pair_max_rounds)"
eq "the raised cap lands on both halves (reviewer)" 4 "$(mget "$REVIEWER" pair_max_rounds)"
contains "and the reviewer is re-invoked" "Re-review" "$(sent_to %2)"

# A resume re-invokes the reviewer for the *same* round, and the freshness check
# only compares verdict_round to pair_round — so without clearing it, the
# verdict recorded before the loop got stuck passes for the resumed round's.
# That relays stale findings and skips the no-verdict escalation, in the one
# property the whole design rests on. (PR #13 re-review.)
eq "resume clears the stale verdict round"    "" "$(mget "$REVIEWER" verdict_round)"
eq "resume clears the stale verdict findings" "" "$(mget "$REVIEWER" verdict_findings)"
: > "$STUB_SENT"
settle "$REVIEWER" >/dev/null
contains "a resumed reviewer that records nothing is escalated, not believed" \
	"without recording a verdict" "$(apex pending)"
eq "and no stale findings are relayed" "" "$(sent_to %1)"
eq "loop is stuck again, honestly" stuck "$(mget "$WORKER" pair_state)"

# The point of raising the cap: with a *fresh* verdict, the next round must
# actually make progress rather than re-escalating immediately.
apex pair-resume "$WORKER" --max-rounds 5 >/dev/null
: > "$STUB_SENT"
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
eq "the resumed round relays instead of re-escalating" active "$(mget "$WORKER" pair_state)"
contains "and the worker gets the findings" "1 finding(s)" "$(sent_to %1)"
eq "round advances past the old cap" 3 "$(mget "$WORKER" pair_round)"

# A reaped partner must not be resurrected as a phantom member.
# ── pair-resume refuses to resume onto live work (issue #29) ─────────
# `pair-resume` re-invokes the reviewer immediately, against whatever is on the
# branch at that moment. Every escalation message names it as the remedy, but
# the unconfirmed-relay escalation can fire while the worker is provably still
# working on the relay it did receive — and resuming there re-reviews unchanged
# code, spends a round, and re-posts the same findings. So the remedy refuses
# the state it is most often reached from.
print "\npair-resume refuses to resume onto live work"
reset --max=3
jq -c '.status = "working"' "$MEMBERS/$WORKER.json" > "$TMPROOT/w" \
	&& mv "$TMPROOT/w" "$MEMBERS/$WORKER.json"
: > "$STUB_SENT"
out=$(apex pair-resume "$WORKER")
contains "an active worker pane blocks the resume" "still mid-change" "$out"
contains "and the refusal says which signal fired" "pane is still active" "$out"
contains "and names the override"                  "--force"            "$out"
eq "the reviewer is not woken for nothing" "" "$(sent_to %2)"
eq "and the verdict is left alone" 1 "$(mget "$REVIEWER" pair_round)"

# --force exists because the signals are heuristics, not proof: a worker can sit
# at status=working with a pane nobody is going to touch again. The human keeps
# the last word, they just have to say so.
out=$(apex pair-resume "$WORKER" --force)
contains "--force resumes anyway" "Resumed the loop" "$out"
contains "and the reviewer is re-invoked" "Re-review" "$(sent_to %2)"

# The other half of the guard: an idle worker with uncommitted changes. Same
# hazard — the reviewer would read a tree the worker has not finished with.
print "\n…and equally on a dirty worktree"
reset --max=3
mkdir -p "$TMPROOT/dirtywt"
git -C "$TMPROOT/dirtywt" init -q 2>/dev/null
: > "$TMPROOT/dirtywt/untracked"
jq -c --arg wt "$TMPROOT/dirtywt" '.worktree = $wt' "$MEMBERS/$WORKER.json" > "$TMPROOT/w" \
	&& mv "$TMPROOT/w" "$MEMBERS/$WORKER.json"
: > "$STUB_SENT"
out=$(apex pair-resume "$WORKER")
contains "a dirty worktree blocks the resume"    "still mid-change"      "$out"
contains "and the refusal says which signal fired" "worktree is dirty"   "$out"
eq "the reviewer is not woken" "" "$(sent_to %2)"

# A clean, idle worker is the case the resume was designed for: no obstacle.
print "\npair-resume still resumes a settled worker"
reset --max=3
: > "$STUB_SENT"
out=$(apex pair-resume "$WORKER")
contains "an idle worker with a clean tree resumes" "Resumed the loop" "$out"

print "\npair-resume does not recreate a reaped partner"
reset --max=3
rm -f "$MEMBERS/$REVIEWER.json"
apex pair-resume "$WORKER" >/dev/null
eq "the reaped member file stays gone" "" "$(print -r -- "$MEMBERS/$REVIEWER.json"(N))"

# ── an undeliverable relay must not spend a round ────────────────────
# The pair state is written ahead of the relay on purpose (it must not race the
# wake-up it causes), so the undelivered case has to roll it back — otherwise a
# round nobody performed eats one of the cap's attempts, which now costs a
# mandatory --max-rounds bump to recover from. (PR #13 re-review.)
print "\nan undeliverable relay does not consume a round"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_CMD=zsh          # the worker's pane is no longer an agent
settle "$REVIEWER" >/dev/null
unset STUB_PANE_CMD
contains "the stuck ping names the delivery failure" "no reachable coding agent" "$(apex pending)"
eq "the round is rolled back (worker)"   1 "$(mget "$WORKER" pair_round)"
eq "the round is rolled back (reviewer)" 1 "$(mget "$REVIEWER" pair_round)"
eq "and so is the turn" reviewer "$(mget "$WORKER" pair_turn)"
# With the round rolled back, resuming does not need the cap raised.
out=$(apex pair-resume "$WORKER")
contains "resume works without raising the cap" "Resumed the loop" "$out"
contains "and resumes the round that never ran" "round 1 of 3" "$out"

# ── a relay that is typed but never submitted ────────────────────────
# PR #12 taught `_send_to_pane` to distinguish "tmux refused" from "typed
# into the box, Enter never took". `send` reports the second as a distinct
# unconfirmed state because a human can act on it; the loop cannot — an
# unsubmitted relay never wakes the partner — so it must escalate exactly
# like an undeliverable one, round rollback included.
print "\nan unsubmitted relay escalates and does not consume a round"
reset --max=3
verdict --findings 2 >/dev/null
# A static box still showing our own text: the submit check never clears.
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1                     # Enter is swallowed
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN
eq "loop is marked stuck" stuck "$(mget "$REVIEWER" pair_state)"
contains "the stuck ping names the unsent text, not a dead pane" \
	"sitting unsent in the input box" "$(apex pending)"
eq "the round is rolled back" 1 "$(mget "$WORKER" pair_round)"
eq "and so is the turn" reviewer "$(mget "$WORKER" pair_turn)"
# The failure path logs too: the pane-clearing already ran, so whatever it
# discarded is gone whether or not the delivery that displaced it landed.
contains "the failed relay is logged" '"event":"pair-relay-failed"' \
	"$(ev pair-relay-failed)"
contains "with the _deliver return code" '"rc":5' "$(ev pair-relay-failed)"
# NOT a discarded human draft: the box here holds our own relay text, which is
# what makes _box_pending see it as unsubmitted in the first place. What this
# asserts is only that the pre-send box read is carried onto the failure event.
# The draft-plus-rc-5 cross-product is asserted separately below, where the box
# starts foreign and then holds ours.
contains "the pre-send box read is carried onto the event" "PAIRED REVIEW" \
	"$(ev pair-relay-failed)"

# ── a relay the send path could not confirm (issue #49) ──────────────
# The send path no longer retypes into a pane that is visibly working, because
# that is how the same instruction got delivered twice for real. It reports
# delivered-by-inference instead, with APEX_SEND_UNCONFIRMED set.
#
# The loop used to demote that to undelivered and escalate, on the argument
# that advancing pair_turn on inference risks waiting forever on a partner that
# was never woken. The deadlock is real; the deadline was not. "Still busy at
# the ceiling" is the pane working on the very findings we just relayed, so the
# more substantial the review the more certain the false alarm — and every one
# cost three manager actions to undo. So an unconfirmed relay is now deferred:
# no verdict, no escalation, no round spent, and the loop stays armed until the
# pane has something new to say.
print "\nan unconfirmed relay is deferred, not escalated"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1                     # the box never drains…
export STUB_PANE_BUSY=1                         # …but the pane keeps repainting
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS
eq "the loop stays active" active "$(mget "$REVIEWER" pair_state)"
eq "no escalation is written" "" "$(mget "$WORKER" pair_message)"
lacks "and the manager is not woken" "STUCK" "$(apex pending)"
# The pre-written round and turn stay put. On the evidence available the relay
# most likely landed, and rolling back a round that is probably running is the
# same mistake as escalating one — it is what made `pair-resume` re-review
# unchanged code (issue #29). The rollback belongs on the path that concludes
# the relay did *not* land, which is why the pre-relay values are recorded.
eq "the round is not rolled back" 2 "$(mget "$WORKER" pair_round)"
eq "and the turn stays advanced" worker "$(mget "$WORKER" pair_turn)"
eq "the deferral names its target" "$WORKER" "$(mget "$REVIEWER" pair_defer_target)"
eq "and is recorded on the other half too" "$WORKER" "$(mget "$WORKER" pair_defer_target)"
eq "with the round to roll back to if it never lands" 1 \
	"$(mget "$REVIEWER" pair_defer_prev_round)"
contains "and it is logged as deferred, not failed" '"event":"pair-relay-deferred"' \
	"$(ev pair-relay-deferred)"
eq "no relay-failed event is written" "" "$(ev pair-relay-failed)"

# The deferral's happy ending, and the reason deferring is right: the box
# drains, so the busy pane was weak evidence *for* delivery all along. Nothing
# was consumed to find that out.
print "\n…and resolves as delivered once the box drains"
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN         # box is empty on the next read
apex _pair-defer-check "$REVIEWER" "$MGR" >/dev/null
eq "the deferral is cleared" "" "$(mget "$REVIEWER" pair_defer_target)"
eq "on both halves" "" "$(mget "$WORKER" pair_defer_target)"
eq "the loop is still active" active "$(mget "$REVIEWER" pair_state)"
eq "the round still stands" 2 "$(mget "$WORKER" pair_round)"
eq "and the relay is logged as confirmed, late" true \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.confirmed_late // false')"
lacks "with no escalation ever reaching the manager" "STUCK" "$(apex pending)"

# A re-check that finds the pane *still* working is not an answer either. Look
# again rather than guessing — that is the whole point of the deferral.
print "\na re-check on a still-busy pane defers again"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS
export APEX_PAIR_DEFER_IDLE_TICKS=2
apex _pair-defer-check "$REVIEWER" "$MGR" >/dev/null
eq "the deferral survives" "$WORKER" "$(mget "$REVIEWER" pair_defer_target)"
eq "and counts the re-check" 1 "$(mget "$REVIEWER" pair_defer_checks)"
# On both halves, or the counters diverge as the two trigger paths take turns
# and the bound below is quietly worth twice what it says.
eq "on both halves" 1 "$(mget "$WORKER" pair_defer_checks)"
eq "and the record is still whole on the other half" 1 \
	"$(mget "$WORKER" pair_defer_prev_round)"
eq "the loop is still active" active "$(mget "$REVIEWER" pair_state)"
lacks "and still nothing for the manager" "STUCK" "$(apex pending)"

# Bounded, though. #36's fail-safe argument still holds: nothing else in the
# system watches for a partner that was never woken, so a deferral with no
# floor is a silent deadlock. The bound is measured in re-checks, and the
# hand-over says which of the two readings ran out — a pane that never stopped
# working needs a different explanation than one that stalled.
print "\n…but a deferral that never resolves escalates in the end"
export APEX_PAIR_DEFER_MAX_CHECKS=2
apex _pair-defer-check "$REVIEWER" "$MGR" >/dev/null
unset APEX_PAIR_DEFER_MAX_CHECKS APEX_PAIR_DEFER_IDLE_TICKS
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN STUB_PANE_BUSY
eq "the loop is marked stuck" stuck "$(mget "$REVIEWER" pair_state)"
eq "the deferral is cleared" "" "$(mget "$REVIEWER" pair_defer_target)"
contains "the ping says the pane never went quiet" "never went quiet" \
	"$(apex pending)"
contains "and says to read the pane before acting" "read the pane" "$(apex pending)"
contains "and gives the recovery order, not just the symptom" \
	"let it finish and push" "$(apex pending)"
# Still busy means still probably running, so this hand-over is the one
# escalation that must NOT roll the round back — resuming onto live work is
# what issue #29's guard exists to refuse.
eq "the round is left alone, because one is probably running" 2 \
	"$(mget "$WORKER" pair_round)"

# Neither bound knob is trusted, for the reason _send_to_pane clamps its own:
# a value that switches off the bound it exists to tune is worse than a value
# that is ignored. MAX_CHECKS=0 makes the first re-check the last, i.e. the
# deferral off; SECS=0 fires the timer immediately and burns the budget in
# seconds, and a non-numeric value makes `run-shell` error into the `|| true`
# so there is no timer at all — removing the bound on exactly the case that
# has no transitions to ride.
print "\nthe defer bounds are clamped, not trusted"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS
export APEX_PAIR_DEFER_MAX_CHECKS=0
export APEX_PAIR_DEFER_SECS=nope
# The sample length is the third one, and it has to default *up*: clamped to 1
# it makes a single quiet 0.2s frame enough to conclude "nobody took the relay".
export APEX_PAIR_DEFER_IDLE_TICKS=x
out=$(apex _pair-defer-check "$REVIEWER" "$MGR")
unset APEX_PAIR_DEFER_MAX_CHECKS APEX_PAIR_DEFER_SECS APEX_PAIR_DEFER_IDLE_TICKS
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN STUB_PANE_BUSY
contains "a zero check bound is refused out loud" "APEX_PAIR_DEFER_MAX_CHECKS" "$out"
contains "and so is a non-numeric delay" "APEX_PAIR_DEFER_SECS" "$out"
contains "and so is a non-numeric sample length" "APEX_PAIR_DEFER_IDLE_TICKS" "$out"
eq "the deferral still defers on the documented defaults" "$WORKER" \
	"$(mget "$REVIEWER" pair_defer_target)"
eq "rather than escalating on the first re-check" active \
	"$(mget "$REVIEWER" pair_state)"

# The deferral has two independent triggers by design, so adjudicating it is a
# read-modify-write two callers can enter at once. Claiming the record makes
# the decision single-shot: the second caller finds nothing outstanding and
# returns to the normal loop rather than escalating again or rolling a round
# back underneath the first caller's advance.
print "\nadjudicating a deferral is single-shot"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS STUB_PANE_BUSY       # pane quiet, text still there
export APEX_PAIR_DEFER_IDLE_TICKS=2
# Stand in for a trigger already inside the decision by holding its lock from
# outside, on the lockdir path so no second process is needed. The sequential
# case proves only idempotence, which every terminal path had already; what the
# lock is for is the trigger that arrives *during* the sample, and that one must
# not relay and flip the turn while the holder is about to roll the round back.
# The lock is keyed on the deferral's sender, which both halves carry, so it
# excludes this pair's two triggers and not an unrelated pair's.
DEFER_LOCK="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/.pair-defer-${REVIEWER//[^A-Za-z0-9_-]/_}.lock"
# Hold it on the flock path, which is what production takes — the lockdir
# fallback has different semantics (a staleness rule rather than kernel
# liveness), so testing contention only there tests the wrong mechanism. flock
# has to be held by a live process, hence the backgrounded holder.
: > "$XDG_CACHE_HOME/holder-ready"; rm -f "$XDG_CACHE_HOME/holder-ready"
(
	zmodload zsh/system
	: >> "$DEFER_LOCK"
	zsystem flock -f hfd "$DEFER_LOCK"
	: > "$XDG_CACHE_HOME/holder-ready"
	sleep 5
) &
HOLDER=$!
for _i in {1..50}; do [[ -f "$XDG_CACHE_HOME/holder-ready" ]] && break; sleep 0.1; done
export APEX_LOCK_WAIT=1
settle "$WORKER" >/dev/null
eq "a contended trigger does not adjudicate" "$WORKER" \
	"$(mget "$REVIEWER" pair_defer_target)"
eq "and leaves the loop where it was" active "$(mget "$REVIEWER" pair_state)"
eq "and does not advance the turn" worker "$(mget "$WORKER" pair_turn)"
contains "the skip is in the event log, not silent" '"event":"lock_timeout"' \
	"$(ev lock_timeout)"
# The transition is handed back, not spent: settled_seq is cleared so the same
# seq is eligible again. Dropped instead, nothing would re-derive it and the
# loop would sit still.
eq "and the transition is left retryable" "" "$(mget "$WORKER" settled_seq)"
# `wait` on a killed job reports 143, and err_return would take the suite with
# it, so swallow both statuses explicitly.
kill "$HOLDER" 2>/dev/null || true
wait "$HOLDER" 2>/dev/null || true
unset APEX_LOCK_WAIT
# The lockdir fallback is the other acquire path, and a contended one there has
# to reach the same verdict.
export APEX_HAVE_FLOCK=1 APEX_LOCK_WAIT=1
mkdir -p "$DEFER_LOCK.d"
settle "$WORKER" >/dev/null
eq "the lockdir fallback contends the same way" "$WORKER" \
	"$(mget "$REVIEWER" pair_defer_target)"
eq "and still does not advance the turn" worker "$(mget "$WORKER" pair_turn)"
rmdir "$DEFER_LOCK.d"
unset APEX_HAVE_FLOCK APEX_LOCK_WAIT
# Now let the re-armed callback actually fire, with the seq the contended one
# handed back. Asserting settled_seq alone shows the seq was returned but not
# that anything comes of it — and if the hand-back stopped clearing settled_seq,
# the retry would hit the dedupe guard and do nothing, which is a loop that sits
# still while every field still looks right.
SEQ=$(mget "$WORKER" seq)
apex _settle "$WORKER" "$MGR" "$SEQ" >/dev/null
eq "the re-armed transition adjudicates the deferral" stuck \
	"$(mget "$REVIEWER" pair_state)"
eq "and the round rolls back" 1 "$(mget "$WORKER" pair_round)"
# And the decision is single-shot after the fact too: the record is gone from
# both halves, so the losing trigger finds nothing rather than escalating twice.
apex _pair-defer-check "$WORKER" "$MGR" >/dev/null
unset APEX_PAIR_DEFER_IDLE_TICKS STUB_PANE_TEXT STUB_PANE_NO_DRAIN
eq "a later trigger finds nothing to adjudicate" 1 \
	"$(mget "$WORKER" pair_round)"
eq "and does not re-escalate" 1 \
	"$(ev_count pair-relay-deferred-armed)"

# The hand-back needs its own floor, by the argument this file makes for the
# deferral itself. The chain does end on its own in the cases contention
# actually creates — a clamped section, a killed holder whose flock the kernel
# drops, a member taking another turn — but a lock held by a live wedged process
# has none of those, and pair_defer_checks cannot serve as the bound because a
# contended trigger observed nothing and deliberately does not count.
print "\nhanding a transition back is bounded"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS STUB_PANE_BUSY
DEFER_LOCK="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/.pair-defer-${REVIEWER//[^A-Za-z0-9_-]/_}.lock"
export APEX_HAVE_FLOCK=1 APEX_LOCK_WAIT=1 APEX_SETTLE_LOCK_RETRIES=1
mkdir -p "$DEFER_LOCK.d"
SEQ=$(( $(mget "$WORKER" seq) + 1 ))
jq -c --argjson s "$SEQ" '.seq = $s' "$MEMBERS/$WORKER.json" > "$TMPROOT/s" \
	&& mv "$TMPROOT/s" "$MEMBERS/$WORKER.json"
apex _settle "$WORKER" "$MGR" "$SEQ" 1 >/dev/null
rmdir "$DEFER_LOCK.d"
unset APEX_HAVE_FLOCK APEX_LOCK_WAIT APEX_SETTLE_LOCK_RETRIES
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN
contains "past the bound the wedged lock is named as itself" \
	'"event":"pair-defer-lock-wedged"' "$(ev pair-defer-lock-wedged)"
eq "and the transition is spent rather than handed back again" "$SEQ" \
	"$(mget "$WORKER" settled_seq)"
# And it escalates, the way every other exhaustion on this path does. An
# events.jsonl line is not something `pending` says to a human in words, and on
# the timer side nothing else stays armed, so logging alone leaves a loop that
# reads as one that simply went quiet.
eq "the loop is handed over, not left quiet" stuck "$(mget "$REVIEWER" pair_state)"
contains "and the ping names the lock, not the pane" "stuck lock" "$(apex pending)"
contains "saying why the pane was never read" "look at the pane" "$(apex pending)"
eq "the round is left alone, since nothing observed the target" 2 \
	"$(mget "$WORKER" pair_round)"
eq "and the record is cleared, since no trigger will look again" "" \
	"$(mget "$REVIEWER" pair_defer_target)"

# The bound itself is a knob, and it is read into arithmetic where a
# non-numeric, empty or negative value all evaluate as 0 — which would make the
# first ordinary contention report a wedged lock.
print "\n…and its bound is clamped like the rest of the family"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS STUB_PANE_BUSY
export APEX_HAVE_FLOCK=1 APEX_LOCK_WAIT=1 APEX_SETTLE_LOCK_RETRIES=nope
mkdir -p "$DEFER_LOCK.d"
SEQ=$(( $(mget "$WORKER" seq) + 1 ))
jq -c --argjson s "$SEQ" '.seq = $s' "$MEMBERS/$WORKER.json" > "$TMPROOT/s" \
	&& mv "$TMPROOT/s" "$MEMBERS/$WORKER.json"
out=$(apex _settle "$WORKER" "$MGR" "$SEQ")
rmdir "$DEFER_LOCK.d"
unset APEX_HAVE_FLOCK APEX_LOCK_WAIT APEX_SETTLE_LOCK_RETRIES
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN
contains "a non-numeric bound is refused out loud" "APEX_SETTLE_LOCK_RETRIES" "$out"
eq "and the first contention is still handed back" "" \
	"$(mget "$WORKER" settled_seq)"
eq "rather than reported as a wedged lock" active "$(mget "$REVIEWER" pair_state)"

# The other reading, and the only one that means undelivered: our text in the
# box and the pane not repainting a single cell. Nobody took it. This is the
# escalation the old code fired on both readings, now fired on the one where it
# is right — and here the rollback is right too, because no round is running.
print "\na deferred relay on a pane that goes quiet escalates and rolls back"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS STUB_PANE_BUSY      # the pane goes quiet…
export APEX_PAIR_DEFER_IDLE_TICKS=2              # …with our text still in it
apex _pair-defer-check "$REVIEWER" "$MGR" >/dev/null
unset APEX_PAIR_DEFER_IDLE_TICKS STUB_PANE_TEXT STUB_PANE_NO_DRAIN
eq "the loop is marked stuck" stuck "$(mget "$REVIEWER" pair_state)"
contains "the ping says the relay was never submitted" "never submitted" \
	"$(apex pending)"
contains "and names the box to clear" "input box" "$(apex pending)"
eq "the round is rolled back (worker)" 1 "$(mget "$WORKER" pair_round)"
eq "the round is rolled back (reviewer)" 1 "$(mget "$REVIEWER" pair_round)"
eq "and so is the turn" reviewer "$(mget "$WORKER" pair_turn)"

# Riding transitions the loop already gets, rather than a poller of its own
# (#29's `watch` suggestion, done the cheap way): a deferral is recorded on
# both halves, so either member going idle adjudicates it. The target settling
# is the common case — it went quiet because it finished the relayed work — and
# once the deferral resolves as delivered the transition carries on into the
# ordinary loop, which is what makes this free.
print "\neither half's idle transition settles a deferred relay"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
settle "$REVIEWER" >/dev/null
unset APEX_SEND_SETTLE_TICKS STUB_PANE_NO_DRAIN STUB_PANE_BUSY STUB_PANE_TEXT
: > "$STUB_SENT"
settle "$WORKER" >/dev/null
eq "the deferral is resolved by the transition" "" \
	"$(mget "$WORKER" pair_defer_target)"
# Clearing has to reach the *sender*, and the record is the only thing that
# knows which half that is: pair_defer_pair names the target in both files, so
# deriving "the other one" from it clears the settling half twice and leaves the
# sender armed — which then re-checks a relay already confirmed and can roll
# back a round that landed. That is the false escalation this file exists to
# stop, arriving by a different door.
eq "and cleared on the sender half as well" "" \
	"$(mget "$REVIEWER" pair_defer_target)"
eq "the loop is still active" active "$(mget "$WORKER" pair_state)"
eq "and the same transition advances the loop" reviewer "$(mget "$WORKER" pair_turn)"
contains "so the reviewer is asked to re-review" "Re-review" "$(sent_to %2)"

# ── the same pane, watched for longer (issue #29) ─────────────────────
# The give-up above is a ceiling, not a fact about the pane, and the ceiling it
# used was `send`'s: 5s, tuned for a human who can just look at the pane. On the
# relay path nobody looks, so the loop was disarming itself over redraw lag. The
# relay now watches far longer, which costs only observation — the retype is
# still gated on the pane going quiet, so no extra ceiling can produce a
# duplicate turn (issue #24).
print "\na busy pane whose box drains late is delivered, not escalated"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1                     # Enter does not visibly drain it…
export STUB_PANE_BUSY=1                         # …the pane repaints throughout…
export STUB_PANE_DRAIN_AFTER=10                 # …and the box drains on read 11
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN STUB_PANE_BUSY STUB_PANE_DRAIN_AFTER
eq "the loop stays active" active "$(mget "$REVIEWER" pair_state)"
eq "the turn advances to the worker" worker "$(mget "$WORKER" pair_turn)"
eq "the round is consumed, because a round happened" 2 "$(mget "$WORKER" pair_round)"
contains "the findings reach the worker" "PAIRED REVIEW" "$(sent_to %1)"
contains "and it is logged as an ordinary relay" '"event":"pair-relay"' \
	"$(ev pair-relay)"
eq "with no unconfirmed flag" false \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.unconfirmed // false')"
eq "and no escalation was written" "" "$(mget "$WORKER" pair_message)"

# The same pane and the same drain, with the ceiling put back to `send`'s: the
# relay gives up before read 11 and defers instead of delivering. This pair
# shows the behaviour turning on the ceiling and nothing else — an
# explicitly-set APEX_SEND_SETTLE_TICKS still wins, so an operator who tuned it
# does not silently get the relay's default instead.
print "\n…and the explicit ceiling still wins over the relay default"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='[apex from:apex-pair] PAIRED REVIEW'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export STUB_PANE_DRAIN_AFTER=10
export APEX_SEND_SETTLE_TICKS=3                 # gives up before read 11
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN STUB_PANE_BUSY STUB_PANE_DRAIN_AFTER APEX_SEND_SETTLE_TICKS
eq "the relay defers instead of confirming" "$WORKER" \
	"$(mget "$REVIEWER" pair_defer_target)"
eq "the loop stays active either way" active "$(mget "$REVIEWER" pair_state)"
contains "and the deferral is logged" '"event":"pair-relay-deferred"' \
	"$(ev pair-relay-deferred)"

# The same pane, read by a human's `send`: delivered, with the NOTE and the
# flag on the `send` event rather than an escalation.
print "\nsend reports the same pane as delivered-but-unconfirmed"
reset --max=3
export STUB_PANE_TEXT='[apex from:mgr] check the build'
export STUB_PANE_NO_DRAIN=1
export STUB_PANE_BUSY=1
export APEX_SEND_SETTLE_TICKS=6
out=$(apex send "$WORKER" "check the build")
unset STUB_PANE_TEXT STUB_PANE_NO_DRAIN STUB_PANE_BUSY APEX_SEND_SETTLE_TICKS
contains "send reports delivery" "Delivered to" "$out"
contains "and notes that it was never observed" "never drained" "$out"
eq "the send event marks it unconfirmed" true \
	"$(print -r -- "$(ev send)" | jq -r '.unconfirmed // false')"
# The ordinary case must not carry the field at all — an always-present
# "unconfirmed" would be worthless to grep for.
reset --max=3
apex send "$WORKER" "check the build" >/dev/null
eq "a confirmed send has no unconfirmed field" false \
	"$(print -r -- "$(ev send)" | jq -r '.unconfirmed // false')"

# ── the relay records what its pane-clearing discarded ───────────────
# `_send_to_pane` fires C-e/C-u before typing (#12), and the contract for
# that is that nothing vanishes silently: whatever was in the box is
# reported on stderr and stored as cleared_input on the event. A relay is
# the one delivery path where the stderr half is worthless — it runs from
# _cmd_settle under `tmux run-shell -b -d`, with no operator attached — so
# the event is the only record, on the success *and* failure paths: a draft
# destroyed by a relay that then failed is exactly as destroyed.
print "\ndiscarded pane input is recorded on the relay event"
reset --max=3
verdict --findings 2 >/dev/null
# The box drains after the first read, so _send_to_pane confirms submission —
# a successful relay that still discarded a draft to make room for itself.
export STUB_PANE_TEXT='half-written note'
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT
eq "the relay succeeded" 2 "$(mget "$WORKER" pair_round)"
contains "and still recorded the discarded draft" "half-written note" \
	"$(ev pair-relay)"

# A box that will not drain is a *splice*, not a clear: the relay is appended
# to the draft and the partner receives `<draft><relay>` as one garbled
# instruction. cleared_input alone reported that identically to a clean
# discard — the worse outcome reading as the benign one, on the path where the
# stderr line that distinguishes them is unread by design. (PR #13 round 4.)
#
# Note what this case does *not* do: it does not fail. The Enter landed — the
# message went in, garbled onto the draft — and a splice that submits is not a
# delivery failure. Escalating on the splice itself would let unsent text in
# any worker pane halt an autonomous loop, so the splice stays record-only and
# the event is the only place it is visible. A splice whose Enter is *swallowed*
# is a different case, and does escalate — see below (issue #22).
print "\na relay that spliced says so instead of claiming a clear"
reset --max=3
verdict --findings 2 >/dev/null
# A foreign draft that will not clear, so our own text is appended to it. The
# Enter still lands, so the garbled line is genuinely submitted.
export STUB_PANE_TEXT='half-written human note'
export STUB_PANE_NO_CLEAR=1                     # …and it will not clear
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT STUB_PANE_NO_CLEAR
# The relay *succeeds*: the box drained, so the submit check is satisfied and
# rightly so. The round advances, the loop stays healthy, and the worker is now
# acting on a garbled line. Nothing about the delivery's return code can say
# so — which is the whole argument for the event key.
eq "the relay is reported as delivered" 2 "$(mget "$WORKER" pair_round)"
eq "and the loop stays active" active "$(mget "$WORKER" pair_state)"
contains "the event names what it spliced onto" "spliced_onto" \
	"$(ev pair-relay)"
contains "and quotes the draft it garbled" "half-written human note" \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.spliced_onto')"
contains "with the pre-send read recorded too" "half-written human note" \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.cleared_input')"

# A splice whose Enter is swallowed is an unsubmitted relay, and escalates like
# any other. It used to report success: the box read `<draft><relay>`, the
# prefix check saw text that was not ours, concluded ours had been submitted,
# and the round advanced on a message the worker never received (issue #22).
# The residue recorded before typing is stripped before that check, so the
# stall is visible again — and the escalation comes through the existing
# unsubmitted path, not a new splice-specific one.
print "\na spliced relay that never submits escalates like any other"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='half-written human note'
export STUB_PANE_NO_CLEAR=1                     # …will not clear…
export STUB_PANE_NO_DRAIN=1                     # …and the Enter is swallowed
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT STUB_PANE_NO_CLEAR STUB_PANE_NO_DRAIN
eq "the loop is marked stuck" stuck "$(mget "$REVIEWER" pair_state)"
contains "the stuck ping names the unsent text" \
	"sitting unsent in the input box" "$(apex pending)"
eq "the round is rolled back" 1 "$(mget "$WORKER" pair_round)"
contains "the failure is logged" '"event":"pair-relay-failed"' \
	"$(ev pair-relay-failed)"
contains "and still names what it spliced onto" "half-written human note" \
	"$(print -r -- "$(ev pair-relay-failed)" | jq -r '.spliced_onto // ""')"

print "\na drained box reports cleared, never spliced"
reset --max=3
verdict --findings 2 >/dev/null
export STUB_PANE_TEXT='a draft that does drain'
settle "$REVIEWER" >/dev/null
unset STUB_PANE_TEXT
eq "no spliced_onto when the clear took" "" \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.spliced_onto // ""')"

print "\nan uneventful relay records no cleared_input"
reset --max=3
verdict --findings 2 >/dev/null
settle "$REVIEWER" >/dev/null
eq "no cleared_input key when the box was empty" "" \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.cleared_input // ""')"
eq "and no spliced_onto either" "" \
	"$(print -r -- "$(ev pair-relay)" | jq -r '.spliced_onto // ""')"

# ── dead partner ─────────────────────────────────────────────────────
print "\na dead partner escalates"
reset
verdict --findings 2 >/dev/null
printf '%%2\n' > "$STUB_PANES"          # worker's pane is gone
settle "$REVIEWER" >/dev/null
contains "stuck ping names the missing partner" "partner session" "$(apex pending)"
eq "loop is marked stuck" stuck "$(mget "$REVIEWER" pair_state)"

# ── turn discipline / fall-through ───────────────────────────────────
# A worker that idles before the first review has nothing to relay — that
# idle transition belongs to the manager, exactly as before this feature.
print "\nout-of-turn and unlinked idles fall through to the manager"
reset
settle "$WORKER" >/dev/null
out=$(apex pending)
contains "out-of-turn worker idle reaches the manager" "status=idle" "$out"
eq "and relays nothing" "" "$(sent_to %2)"
eq "loop stays active" active "$(mget "$WORKER" pair_state)"

reset --no-link
settle "$WORKER" >/dev/null
contains "an unlinked member reports as before" "status=idle" "$(apex pending)"
eq "and relays nothing" "" "$(cat "$STUB_SENT")"

# ── verdict guard rails ──────────────────────────────────────────────
print "\nverdict guard rails"
reset
out=$(verdict)
contains "verdict needs an argument" "usage: verdict" "$out"
out=$(verdict --findings nope)
contains "verdict rejects a non-integer" "non-negative integer" "$out"

# The worker must not be able to close out its own review.
out=$(worker_verdict --none)
contains "only the reviewer may record a verdict" "only the reviewer" "$out"

# ── verdict refuses to trust findings nobody can read (issue #47) ────
# A reviewer could run `verdict --findings N` having only thought about the
# findings, without ever posting them anywhere outside its own pane — the
# relay would then send the fixer to read comments that don't exist.
print "\nverdict refuses findings with nothing published to back them"
reset
export STUB_GH_COMMENTS=0
out=$(verdict --findings 2 2>&1)
contains "the die names the PR" "PR #42" "$out"
contains "the die says nothing was published" "no comments published since this round started" "$out"
contains "the die names both channels it looked in" "inline 0" "$out"
contains "the die is explicit nothing was recorded" "nothing recorded" "$out"
contains "the die offers --note" "--note" "$out"
contains "the die offers --override" "--override" "$out"
eq "no verdict was recorded" "" "$(mget "$REVIEWER" verdict_findings)"
unset STUB_GH_COMMENTS

print "\n...but a --note is accepted as the evidence instead"
reset
export STUB_GH_COMMENTS=0
out=$(verdict --findings 2 --note 'no network, recording inline' 2>&1)
eq "verdict is recorded" 2 "$(mget "$REVIEWER" verdict_findings)"
contains "the reviewer sees it went through" "recorded for round" "$out"
unset STUB_GH_COMMENTS

print "\n...and --override records it anyway without a note"
reset
export STUB_GH_COMMENTS=0
out=$(verdict --findings 2 --override 2>&1)
eq "verdict is recorded despite no published comments" 2 "$(mget "$REVIEWER" verdict_findings)"
contains "the reviewer sees it went through" "recorded for round" "$out"
eq "the bypass is recorded in member state" 1 "$(mget "$REVIEWER" verdict_override)"
contains "the bypass is emitted as its own event" '"event":"pair-verdict-override"' "$(ev pair-verdict-override)"
contains "the ordinary verdict event also flags it" '"override":true' "$(ev pair-verdict)"
settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "the worker is told the findings were asserted, not published" "asserted via --override" "$relayed"
lacks "and is not sent hunting for PR comments" "gh pr view 42" "$relayed"
unset STUB_GH_COMMENTS

print "\n...and a real published comment satisfies the guard"
export STUB_GH_COMMENTS=0
reset
export STUB_GH_COMMENTS=1
out=$(verdict --findings 3 2>&1)
eq "verdict is recorded" 3 "$(mget "$REVIEWER" verdict_findings)"
unset STUB_GH_COMMENTS

print "\n...and --none never needs published comments"
reset
export STUB_GH_COMMENTS=0
out=$(verdict --none 2>&1)
eq "an empty verdict is recorded" 0 "$(mget "$REVIEWER" verdict_findings)"
unset STUB_GH_COMMENTS

print "\n...and a GitHub query failure refuses rather than assumes"
reset
export STUB_GH_FAIL=1
out=$(verdict --findings 1 2>&1)
contains "the die says it could not confirm" "could not confirm" "$out"
eq "no verdict was recorded" "" "$(mget "$REVIEWER" verdict_findings)"
unset STUB_GH_FAIL

# Inline review comments (`pulls/{n}/comments`) are the channel the relay's
# non-note text actually points the fixer at, but posting one creates a
# COMMENTED review with an *empty* body — `gh pr view --json comments,reviews`
# alone never sees it. The guard has to count that endpoint too.
print "\n...and an inline review comment alone satisfies the guard"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset
export STUB_GH_INLINE=3
out=$(verdict --findings 3 2>&1)
eq "verdict is recorded from inline comments alone" 3 "$(mget "$REVIEWER" verdict_findings)"
eq "the inline channel is recorded" inline "$(mget "$REVIEWER" verdict_channel)"
contains "and named on the verdict event" '"channel":"inline"' "$(ev pair-verdict)"
settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "the fixer is pointed at the inline endpoint" "pulls/42/comments" "$relayed"
lacks "and not at the channel that has nothing this round" "gh pr view 42 --json comments,reviews" "$relayed"
contains "the fixer is told they are inline comments" "inline review comments, anchored to a file and line" "$relayed"
unset STUB_GH_COMMENTS STUB_GH_INLINE

# The defect of issue #60: the guard counted both channels as one total, so a
# lone issue-level summary passed it — while the relay still named
# `pulls/N/comments`, which returns 0 for exactly that review. The fixer was
# sent to an empty endpoint, indistinguishable from #47's unpublished findings.
print "\n...and an issue-level comment alone points the fixer at the channel that has it"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset
export STUB_GH_COMMENTS=1
out=$(verdict --findings 2 2>&1)
eq "verdict is recorded from an issue comment alone" 2 "$(mget "$REVIEWER" verdict_findings)"
eq "the issue channel is recorded" issue "$(mget "$REVIEWER" verdict_channel)"
settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "the fixer is pointed at gh pr view" "gh pr view 42 --json comments,reviews" "$relayed"
contains "and told the inline endpoint is empty by design" "returns nothing for this round" "$relayed"
unset STUB_GH_COMMENTS STUB_GH_INLINE

# Per-channel baselines: a stale inline comment from an earlier round must not
# satisfy a later round either, and the two counts must not cross-satisfy.
print "\n...and a round that used both channels names both"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset
export STUB_GH_COMMENTS=1
export STUB_GH_INLINE=1
out=$(verdict --findings 4 2>&1)
eq "both channels are recorded" both "$(mget "$REVIEWER" verdict_channel)"
settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "the fixer is pointed at the inline endpoint" "pulls/42/comments" "$relayed"
contains "and at the issue-level one" "gh pr view 42 --json comments,reviews" "$relayed"
unset STUB_GH_COMMENTS STUB_GH_INLINE

print "\n...and each channel keeps its own per-round baseline"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset --max=3
export STUB_GH_INLINE=2
verdict --findings 1 >/dev/null
eq "round 1 passes on inline evidence" inline "$(mget "$REVIEWER" verdict_channel)"
settle "$REVIEWER" >/dev/null
settle "$WORKER" >/dev/null    # round 2; baselines stamped at issue=0, inline=2
: > "$STUB_SENT"
out=$(verdict --findings 1 2>&1)
contains "round 2 with no new comment in either channel is refused" "no comments published since this round started" "$out"
export STUB_GH_INLINE=3        # one new inline comment for round 2
out=$(verdict --findings 1 2>&1)
eq "round 2 passes once the inline count rises" 1 "$(mget "$REVIEWER" verdict_findings)"
eq "and is still attributed to inline" inline "$(mget "$REVIEWER" verdict_channel)"
unset STUB_GH_COMMENTS STUB_GH_INLINE

# A stale comment from round 1 must not keep satisfying every later round's
# guard — each round needs its own evidence, or the same #47 failure mode
# just resurfaces from round 2 onward.
print "\n...and a round cannot coast on a prior round's comment"
export STUB_GH_COMMENTS=0
reset --max=3
export STUB_GH_COMMENTS=1
out=$(verdict --findings 1 2>&1)
eq "round 1 verdict is recorded" 1 "$(mget "$REVIEWER" verdict_findings)"
settle "$REVIEWER" >/dev/null   # relays to the worker, round -> 2
settle "$WORKER" >/dev/null     # worker "pushes", reviewer re-invoked for round 2, baseline stamped at 1
: > "$STUB_SENT"
out=$(verdict --findings 1 2>&1)
contains "round 2 with no new comment is refused" "no comments published since this round started" "$out"
eq "round 2 verdict was not recorded" 1 "$(mget "$REVIEWER" verdict_round)"
settle "$REVIEWER" >/dev/null
eq "no findings are relayed on a refused verdict" "" "$(sent_to %1)"
eq "the reviewer is escalated, not believed" stuck "$(mget "$REVIEWER" pair_state)"
unset STUB_GH_COMMENTS

print "\n...but a fresh comment in round 2 clears the new baseline"
export STUB_GH_COMMENTS=0
reset --max=3
export STUB_GH_COMMENTS=1
verdict --findings 1 >/dev/null
settle "$REVIEWER" >/dev/null
settle "$WORKER" >/dev/null
export STUB_GH_COMMENTS=2       # a new comment landed for round 2
out=$(verdict --findings 1 2>&1)
eq "round 2 verdict is recorded" 1 "$(mget "$REVIEWER" verdict_findings)"
unset STUB_GH_COMMENTS

# ── the live-upgrade window ──────────────────────────────────────────
# A pair linked *before* per-channel evidence existed has neither a
# verdict_channel nor a pair_inline_baseline in its member file, and this
# repo is reloaded in place (`tmux source`) while loops are mid-flight. Both
# states have to behave, and both are where a relocated #60/#47 would hide.
mdrop() { jq -c --arg k "$2" 'del(.[$k])' "$MEMBERS/$1.json" > "$TMPROOT/md" && mv "$TMPROOT/md" "$MEMBERS/$1.json" }

print "\n...and a verdict with no channel recorded names both endpoints"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset
export STUB_GH_INLINE=1
verdict --findings 2 >/dev/null
mdrop "$REVIEWER" verdict_channel      # as a pre-upgrade member file would be
settle "$REVIEWER" >/dev/null
relayed=$(sent_to %1)
contains "the fixer is pointed at the issue-level channel" "gh pr view 42 --json comments,reviews" "$relayed"
contains "and at the inline one" "pulls/42/comments" "$relayed"
contains "and told the channel is unknown" "was not recorded" "$relayed"
unset STUB_GH_COMMENTS STUB_GH_INLINE

# `gh pr view --comments` does not surface inline review comments, so an
# unknown channel must not be described as covered by it alone.
lacks "no claim that one endpoint covers both" "covers both" "$relayed"

print "\n...and a missing inline baseline fails closed rather than passing"
export STUB_GH_COMMENTS=0
export STUB_GH_INLINE=0
reset
mdrop "$REVIEWER" pair_inline_baseline # linked before the field existed
export STUB_GH_INLINE=3                # inline comments from earlier rounds
out=$(verdict --findings 1 2>&1)
contains "the verdict is refused" "no comments published since this round started" "$out"
eq "and nothing is recorded" "" "$(mget "$REVIEWER" verdict_findings)"
export STUB_GH_COMMENTS=1              # a real issue-level comment this round
out=$(verdict --findings 1 2>&1)
eq "the channel with a real baseline still satisfies it" issue "$(mget "$REVIEWER" verdict_channel)"
unset STUB_GH_COMMENTS STUB_GH_INLINE

# ── a relay that is refused (issue #184) ─────────────────────────────
# Nothing was typed, because the partner's pane is in copy mode or at a dialog. That
# passes, so the relay is kept and sent once it can be, and only after a while is the
# loop stuck. Nobody else would send it: a pane that leaves copy mode is no
# transition.
# mset <member> <jq-filter> — edit a record.
mset() { jq -c "$2" "$MEMBERS/$1.json" > "$TMPROOT/ms" && mv "$TMPROOT/ms" "$MEMBERS/$1.json" }
timers() { grep -c '_pair-defer-check' "$STUB_TIMERS" || true }
sends() { sent_to "$1" | wc -l | tr -d ' ' }
# check — the timer of the relay that <member> sent, the reviewer unless given.
check() { apex _pair-defer-check "${1:-$REVIEWER}" "$MGR" }
# refused — the reviewer's 2 findings, and a worker whose pane is in copy mode. What
# it has pushed stays the same until a test says otherwise.
refused() {
	unset STUB_PANE_MODE STUB_PANE_SCREEN
	reset --max=3
	export STUB_GIT_HEAD=aaaa
	verdict --findings 2 >/dev/null
	export STUB_PANE_MODE=1
	: > "$STUB_TIMERS"
	settle "$REVIEWER" >/dev/null
}

print "\na relay refused by copy mode is sent once the pane is out of it"
refused
eq "nothing is typed" 0 "$(sends %1)"
eq "the loop stays active" "active active" "$(mget "$REVIEWER" pair_state) $(mget "$WORKER" pair_state)"
lacks "the manager is not woken" "STUCK" "$(apex pending)"
eq "the worker's turn has come" "worker 2" "$(mget "$WORKER" pair_turn) $(mget "$WORKER" pair_round)"
eq "both halves have the relay" "untyped untyped" "$(mget "$REVIEWER" pair_defer_kind) $(mget "$WORKER" pair_defer_kind)"
contains "the log says what was in the way" "copy mode or another tmux mode" "$(ev pair-relay-refused)"
eq "…and does not call it failed" "" "$(ev pair-relay-failed)"
eq "one timer is set" 1 "$(timers)"
check >/dev/null
eq "a try while it is still in the mode types nothing" 0 "$(sends %1)"
eq "…and sets the next" 2 "$(timers)"
eq "…and is counted on both halves" "1 1" "$(mget "$REVIEWER" pair_defer_checks) $(mget "$WORKER" pair_defer_checks)"
unset STUB_PANE_MODE
check >/dev/null
eq "after it the findings are sent" 1 "$(sends %1)"
contains "…as they were" "recorded 2 finding(s)" "$(sent_to %1)"
eq "…and nothing waits any more" "//" "$(mget "$REVIEWER" pair_defer_kind)/$(mget "$WORKER" pair_defer_target)/$(mget "$WORKER" pair_defer_kind)"
eq "…nor is another timer set" 2 "$(timers)"
check >/dev/null; check "$WORKER" >/dev/null
eq "a timer that comes late does not send them again" 1 "$(sends %1)"
eq "the loop goes on" "active worker 2" "$(mget "$WORKER" pair_state) $(mget "$WORKER" pair_turn) $(mget "$WORKER" pair_round)"
export STUB_GIT_HEAD=bbbb; settle "$WORKER" >/dev/null
contains "…to the next review" "re-review" "${(L)$(sent_to %2)}"

print "\n…and one that stays in it is reported as stuck, with the reason"
refused
mset "$REVIEWER" '.pair_defer_at -= 620'
export APEX_PAIR_DEFER_MAX_CHECKS=2
check >/dev/null
eq "not before the limit" active "$(mget "$REVIEWER" pair_state)"
: > "$STUB_TIMERS"
check >/dev/null
unset APEX_PAIR_DEFER_MAX_CHECKS
eq "at the limit the loop is stuck" "stuck stuck" "$(mget "$REVIEWER" pair_state) $(mget "$WORKER" pair_state)"
eq "…with no more timers" 0 "$(timers)"
out=$(apex pending --mark-delivered)
contains "the manager is told" "PAIRED REVIEW STUCK" "$out"
contains "…what is in the way" "copy mode or another tmux mode" "$out"
contains "…for how long it was tried" "tried again for 10 min" "$out"
contains "…what the worker did not get" "2 finding(s)" "$out"
contains "…and what to do" "pair-resume $REVIEWER" "$out"
lacks "…once" "STUCK" "$(apex pending)"
contains "the log has the failure and the text" "recorded 2 finding(s)" "$(ev pair-relay-failed)"
eq "the round that did not happen is not counted" "1 reviewer" "$(mget "$WORKER" pair_round) $(mget "$WORKER" pair_turn)"

print "\npair-resume then sends the findings, and asks for no second review"
mset "$WORKER" '.status = "working"'
unset STUB_PANE_MODE
: > "$STUB_SENT"
out=$(apex pair-resume "$REVIEWER")
eq "the worker gets them" 1 "$(sends %1)"
contains "…" "recorded 2 finding(s)" "$(sent_to %1)"
eq "the reviewer is not asked again" 0 "$(sends %2)"
contains "…and it says so" "the worker was sent the 2 finding(s) of round 1, without another review" "$out"
eq "the loop goes on" "active worker 2" "$(mget "$WORKER" pair_state) $(mget "$WORKER" pair_turn) $(mget "$WORKER" pair_round)"
eq "…with nothing left undelivered" "/" "$(mget "$WORKER" pair_undelivered)/$(mget "$REVIEWER" pair_undelivered)"

# stuck_at_mode — as above, up to pair-resume.
stuck_at_mode() {
	refused
	export APEX_PAIR_DEFER_MAX_CHECKS=1
	check >/dev/null
	unset APEX_PAIR_DEFER_MAX_CHECKS
	: > "$STUB_SENT"; : > "$STUB_TIMERS"
}
stuck_at_mode
out=$(apex pair-resume "$WORKER")
eq "with the pane still in the mode nothing is typed" "0 0" "$(sends %1) $(sends %2)"
contains "…it says what is in the way" "copy mode or another tmux mode" "$out"
contains "…and that it will be tried" "It is tried for" "$out"
eq "…and it is" "untyped 1 active" "$(mget "$REVIEWER" pair_defer_kind) $(timers) $(mget "$WORKER" pair_state)"
unset STUB_PANE_MODE; check >/dev/null
eq "…until it gets there" 1 "$(sends %1)"

# The findings are of a commit that is not the last any more.
stuck_at_mode
export STUB_GIT_HEAD=bbbb
unset STUB_PANE_MODE
apex pair-resume "$REVIEWER" >/dev/null
eq "a worker that has pushed since gets a review instead" "0 1" "$(sends %1) $(sends %2)"
# Typed and never submitted: a human may have pressed Enter on it since.
unset STUB_PANE_MODE; reset --max=3; export STUB_GIT_HEAD=aaaa
verdict --findings 2 >/dev/null
export STUB_PANE_NO_DRAIN=1 APEX_SEND_SETTLE_TICKS=3 APEX_SEND_IDLE_TICKS=1
settle "$REVIEWER" >/dev/null
unset STUB_PANE_NO_DRAIN APEX_SEND_SETTLE_TICKS APEX_SEND_IDLE_TICKS
eq "with the findings left in the box the loop is stuck" "stuck typed" "$(mget "$WORKER" pair_state) $(mget "$WORKER" pair_undelivered)"
: > "$STUB_SENT"; mset "$WORKER" '.status = "working"'
contains "…and with the worker at it they are not sent again" "it may have the findings after all" "$(apex pair-resume "$REVIEWER")"
eq "…" "0 0" "$(sends %1) $(sends %2)"
mset "$WORKER" '.status = "idle"'; apex pair-resume "$REVIEWER" >/dev/null
eq "…but once it is idle, having pushed nothing" "1 0" "$(sends %1) $(sends %2)"

# What is stuck for another reason needs the reviewer, as before.
reset --max=3
settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"
apex pair-resume "$REVIEWER" >/dev/null
eq "without a verdict it is the reviewer who is asked" "0 1" "$(sends %1) $(sends %2)"

print "\npair-resume while the relay still waits"
refused
unset STUB_PANE_MODE
out=$(apex pair-resume "$REVIEWER")
eq "sends it at once, and no review is asked for" "1 0" "$(sends %1) $(sends %2)"
eq "…for the same round" 2 "$(mget "$WORKER" pair_round)"
check >/dev/null
eq "…and the timer does not send it again" 1 "$(sends %1)"

# While one is on its way neither command may cut in: the lock is that of its sender.
refused
hold="$XDG_CACHE_HOME/tmux-delta/apex/$MGR/.pair-defer-${REVIEWER//[^A-Za-z0-9_-]/_}.lock"
( zmodload zsh/system; : >> "$hold"; zsystem flock -f fd "$hold"; : > "$TMPROOT/held"; repeat 300; do sleep 0.1; done ) &
holder=$!
while [[ ! -e $TMPROOT/held ]]; do sleep 0.1; done
unset STUB_PANE_MODE
out=$(APEX_LOCK_WAIT=1 apex pair-resume "$REVIEWER")
contains "pair-resume does not cut in on a relay that is being sent" "Try again in a minute" "$out"
eq "…and sends nothing" "0 0" "$(sends %1) $(sends %2)"
eq "…and leaves the relay" untyped "$(mget "$WORKER" pair_defer_kind)"
APEX_LOCK_WAIT=1 apex unlink "$REVIEWER" >/dev/null
eq "unlink is done all the same" "/" "$(mget "$WORKER" pair)/$(mget "$WORKER" pair_defer_kind)"
kill $holder 2>/dev/null || true; wait $holder 2>/dev/null || true; rm -f "$TMPROOT/held"

print "\na dialog is waited for too, and never answered"
unset STUB_PANE_MODE; reset --max=3; verdict --findings 2 >/dev/null
export STUB_PANE_SCREEN="$ROOT/tests/fixtures/claude-2.1.358-permission.txt"
settle "$REVIEWER" >/dev/null
eq "nothing is typed" 0 "$(sends %1)"
contains "…and the log says why" "a dialog is open there" "$(ev pair-relay-refused)"
check >/dev/null
eq "…nor on the next try" 0 "$(sends %1)"
unset STUB_PANE_SCREEN; check >/dev/null
eq "once it is answered the findings are sent" 1 "$(sends %1)"

print "\na relay that nobody wants any more is not sent"
# after <what> — with the pane free again, the timer.
after() {
	unset STUB_PANE_MODE
	check "${2:-$REVIEWER}" >/dev/null
	eq "$1: nothing is sent" "0 0" "$(sends %1) $(sends %2)"
	eq "…and nothing waits" "" "$(jq -r '.pair_defer_kind // ""' "$MEMBERS"/*.json | tr -d '\n')"
}
refused; apex unlink "$REVIEWER" >/dev/null; after "unlinked"
lacks "…with nothing to report" "PAIRED" "$(apex pending)"
refused; mset "$WORKER" '.pair_round = 3'; mset "$REVIEWER" '.pair_round = 3'; after "the round has moved on"
contains "…which is logged" "moved on" "$(ev pair-relay-dropped)"
refused; mset "$WORKER" '.pair_state = "stuck"'; after "the loop has ended"
for state in MERGED CLOSED; do
	refused; export STUB_GH_PR_STATE=$state; after "the PR was ${(L)state}"; unset STUB_GH_PR_STATE
	eq "…and the loop is over" "complete complete" "$(mget "$WORKER" pair_state) $(mget "$REVIEWER" pair_state)"
	out=$(apex pending)
	contains "…which the manager hears" "PR #42 was ${(L)state} while the reviewer's findings waited" "$out"
	lacks "…not as a loop that is stuck" "STUCK" "$out"
done
refused; export STUB_GH_FAIL=1; unset STUB_PANE_MODE; check >/dev/null; unset STUB_GH_FAIL
eq "with GitHub not answering it is sent all the same" 1 "$(sends %1)"
refused; rm "$MEMBERS/$REVIEWER.json"; after "the sender was reaped"
contains "…and the manager is told" "$REVIEWER is no longer a member" "$(apex pending)"
refused; rm "$MEMBERS/$WORKER.json"; after "the target was reaped"
contains "…and the manager is told" "$WORKER is no longer a member" "$(apex pending)"
eq "…with no record made for it" "" "$(ls "$MEMBERS" | grep -F "$WORKER" || true)"
refused; mset "$WORKER" ".reaping = $(date +%s)"; unset STUB_PANE_MODE; check >/dev/null
eq "to one that is being reaped nothing is sent" 0 "$(sends %1)"
eq "…but it still waits, as a reap can be called off" untyped "$(mget "$REVIEWER" pair_defer_kind)"

print "\nthe end of a turn is a try as well"
refused; unset STUB_PANE_MODE; : > "$STUB_TIMERS"
settle "$WORKER" >/dev/null
eq "the worker's own sends it" 1 "$(sends %1)"
eq "…and is not taken for the turn it is about" "worker 2" "$(mget "$WORKER" pair_turn) $(mget "$WORKER" pair_round)"
lacks "…nor reported" "went idle" "$(apex pending)"
refused; : > "$STUB_TIMERS"; settle "$WORKER" >/dev/null
eq "one in the mode is not counted, and sets no second timer" "0 0" "$(mget "$WORKER" pair_defer_checks) $(timers)"
# The relay wakes it, and it is at a question before the send has returned.
refused; unset STUB_PANE_MODE
export STUB_ON_ENTER='f="$XDG_CACHE_HOME/tmux-delta/apex/mgr/members/wt:%1.json"
	jq -c ".seq = 50 | .status = \"attention\"" "$f" > "$f.new" && mv "$f.new" "$f"'
settle "$WORKER" >/dev/null
unset STUB_ON_ENTER
contains "what it does after the relay is still reported" "$WORKER" "$(apex pending)"

print "\na send that was cut short is not repeated"
refused; mset "$REVIEWER" '.pair_defer_kind = "sending"'; mset "$WORKER" '.pair_defer_kind = "sending"'
unset STUB_PANE_MODE; check >/dev/null
eq "nothing is sent" 0 "$(sends %1)"
out=$(apex pending)
contains "the manager is told that it may have arrived" "PAIRED REVIEW UNCONFIRMED: apex was interrupted" "$out"
contains "…and the log has the text" "recorded 2 finding(s)" "$(ev pair-relay-unanswered)"
eq "…and the loop stays armed" active "$(mget "$WORKER" pair_state)"

print "\nwhat comes of a later try"
refused; unset STUB_PANE_MODE; : > "$STUB_PANES"; print -r -- '%2' > "$STUB_PANES"; check >/dev/null
eq "a pane that has gone ends it" stuck "$(mget "$REVIEWER" pair_state)"
lacks "…with its own reason" "copy mode" "$(apex pending)"
refused; unset STUB_PANE_MODE
export STUB_PANE_NO_DRAIN=1 STUB_PANE_BUSY=1 APEX_SEND_SETTLE_TICKS=6
check >/dev/null
unset STUB_PANE_NO_DRAIN STUB_PANE_BUSY APEX_SEND_SETTLE_TICKS
eq "one that is typed and not confirmed is watched as any other" "/$WORKER" \
	"$(mget "$REVIEWER" pair_defer_kind)/$(mget "$REVIEWER" pair_defer_target)"

print "\nthe request for a review, refused"
reset --max=3; verdict --findings 2 >/dev/null; settle "$REVIEWER" >/dev/null
: > "$STUB_SENT"; export STUB_PANE_MODE=1
settle "$WORKER" >/dev/null
eq "waits as well" "0 untyped active" "$(sends %2) $(mget "$WORKER" pair_defer_kind) $(mget "$WORKER" pair_state)"
unset STUB_PANE_MODE; check "$WORKER" >/dev/null
eq "…and is sent once" 1 "$(sends %2)"
reset --max=3; verdict --findings 2 >/dev/null; settle "$REVIEWER" >/dev/null
export STUB_PANE_MODE=1 APEX_PAIR_DEFER_MAX_CHECKS=1
settle "$WORKER" >/dev/null; check "$WORKER" >/dev/null
unset STUB_PANE_MODE APEX_PAIR_DEFER_MAX_CHECKS
contains "…or is reported with the reason" "the reviewer ($REVIEWER) could not be reached for round 2 on PR #42 — nothing was typed into that pane: that pane is in copy mode" "$(apex pending)"
: > "$STUB_SENT"; apex pair-resume "$WORKER" >/dev/null
eq "…and there pair-resume asks the reviewer" "0 1" "$(sends %1) $(sends %2)"

print "\nthe briefing of link, and pair-resume's request, refused"
reset --no-link; export STUB_PANE_MODE=1
out=$(apex link --worker "$WORKER" --reviewer "$REVIEWER" --pr 42)
contains "link says that it is still to come" "the reviewer has yet to get its briefing" "$out"
contains "…and why" "copy mode or another tmux mode" "$out"
unset STUB_PANE_MODE; check "$WORKER" >/dev/null
eq "…and it is sent" 1 "$(sends %2)"
reset --max=3; settle "$REVIEWER" >/dev/null; : > "$STUB_SENT"; export STUB_PANE_MODE=1
out=$(apex pair-resume "$REVIEWER")
contains "pair-resume says so too" "the request for a review will be sent once that has passed" "$out"
unset STUB_PANE_MODE; check "$WORKER" >/dev/null
eq "…and it is sent" "0 1" "$(sends %1) $(sends %2)"
refused; : > "$STUB_SENT"; unset STUB_PANE_MODE
apex link --worker "$WORKER" --reviewer "$REVIEWER" --pr 43 >/dev/null
check >/dev/null
eq "a new link drops what the old one had waiting" "0 1" "$(sends %1) $(sends %2)"

# ── two-argument option guards ───────────────────────────────────────
# zsh's `shift 2` with one positional left fails *and leaves $# unchanged*, so
# an unguarded `while (( $# ))` parser spins forever. `verdict` is run by the
# reviewer agent unattended, and a wedged pane never reaches its Stop hook — so
# the loop's own "idle without a verdict" escalation never fires either, and the
# pair hangs with nobody notified. (PR #13 review.)
print "\nmissing option values fail fast instead of spinning"

for cmd in \
	'verdict --findings' 'verdict --note' \
	'link --worker' 'link --reviewer' 'link --pr' 'link --max-rounds' \
	'pair-resume --max-rounds' \
	'spawn --issue' 'spawn --review-pr' 'spawn --role' 'spawn --agent' \
	'spawn --model' 'spawn --profile' 'spawn --mode' 'spawn --agent-flags'
do
	# Capture the status outside a command substitution: err_return aborts the
	# subshell on the failure itself, before a trailing `print $?` can run.
	timeout 5 zsh "$APEX" ${=cmd} > "$TMPROOT/out" 2>&1 && rc=0 || rc=$?
	eq "'${cmd}' with no value exits, not 124/timeout" 1 "$rc"
	contains "'${cmd}' says which flag needs a value" \
		"${cmd##* } needs a value" "$(cat "$TMPROOT/out")"
done

# An intentionally empty value is still a value.
reset
verdict --findings 2 --note '' >/dev/null
eq "an empty --note is accepted" 2 "$(mget "$REVIEWER" verdict_findings)"

# ── escalations are not gated on the status field ────────────────────
# A relay wakes the partner, whose own `event set` overwrites status to
# `working` and bumps seq. Gating `pending` on status would defer a terminal
# ping by a whole agent turn — likeliest in exactly the cases that need it
# soonest. (PR #13 review.)
print "\na terminal escalation reaches the manager even mid-turn"
reset
verdict --none >/dev/null
settle "$REVIEWER" >/dev/null
jq -c '.status = "working" | .seq = 99' "$MEMBERS/$WORKER.json" > "$TMPROOT/w" \
	&& mv "$TMPROOT/w" "$MEMBERS/$WORKER.json"
out=$(apex pending)
contains "the ready ping is not withheld while the worker is busy" \
	"READY FOR HUMAN REVIEW" "$out"

# ── unlink ───────────────────────────────────────────────────────────
print "\nunlink"
reset
apex unlink "$WORKER" >/dev/null
eq "worker pairing cleared"   "" "$(mget "$WORKER" pair)"
eq "reviewer pairing cleared" "" "$(mget "$REVIEWER" pair)"
settle "$REVIEWER" >/dev/null
contains "an unlinked reviewer reports to the manager" "status=idle" "$(apex pending)"

print "\n${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
