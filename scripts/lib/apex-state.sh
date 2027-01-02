# apex-state.sh — on-disk state for apex mode.
#
# Layout:
#   $APEX_ROOT/<manager-session>/
#     apex.json            manager metadata
#     members/<session>.json  one per managed session
#     events.jsonl            append-only transition log
#     inbox/<member>.jsonl    messages for an in-process member (see `check`
#                             in tmux-apex.sh for the format)
#     moved/<member>          the key that member has now (see apex_member_rekey)
#
# Sourced by tmux-apex.sh (zsh). Writes are atomic (mktemp in-dir + mv),
# matching the convention in lib/pr-cache.sh.

APEX_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/tmux-delta/apex"

apex_dir()          { printf '%s/%s' "$APEX_ROOT" "$1"; }
apex_file() { printf '%s/%s/apex.json' "$APEX_ROOT" "$1"; }
apex_members_dir()  { printf '%s/%s/members' "$APEX_ROOT" "$1"; }
apex_member_file()  { printf '%s/%s/members/%s.json' "$APEX_ROOT" "$1" "$2"; }
apex_events_file()  { printf '%s/%s/events.jsonl' "$APEX_ROOT" "$1"; }
apex_inbox_file()   { printf '%s/%s/inbox/%s.jsonl' "$APEX_ROOT" "$1" "$2"; }
apex_moved_file()   { printf '%s/%s/moved/%s' "$APEX_ROOT" "$1" "$2"; }

apex_init_dirs() {
	mkdir -p "$(apex_members_dir "$1")"
}

# apex_write_atomic <file> <content> — all of it, or, when it cannot be written (a
# full disk), the file as it was and 1.
apex_write_atomic() {
	local file="$1" content="$2" dir tmp
	dir="${file%/*}"
	mkdir -p "$dir"
	tmp=$(mktemp "${dir}/.tmp.XXXXXX") || return 1
	printf '%s\n' "$content" > "$tmp" && mv "$tmp" "$file" && return 0
	rm -f "$tmp"
	return 1
}

# ─── per-member mutex ────────────────────────────────────────────────
#
# Every write to a member record is a read-modify-write: read the file, merge a
# patch, mv the result into place. The mv is atomic so a record is never torn,
# but two processes that read the same starting state each write a result
# missing the other's fields and the last mv silently wins. That was harmless
# while every writer only touched its own member record; the paired fix/review
# loop broke that assumption — `_pair_advance` writes {pair_round, pair_turn}
# onto the *partner's* record while the partner's own hooks merge {status, seq}
# into it. A lost pair_turn flip stalls the round with nothing logged.
#
# The mutex is `zsystem flock` from zsh/system: a real advisory lock, held on an
# open descriptor, which the kernel drops when the holder exits. That last part
# is why it is worth reaching for rather than rolling our own. Hook processes are
# killed freely — tmux teardown, ^C, a crash mid-write — so any lock we have to
# release ourselves needs a staleness rule, and a staleness rule has no safe
# implementation on top of mkdir. Stealing a lock means removing it and creating
# your own, and two waiters that saw the same stale lock will each do that and
# each believe they won; adding a pid file does not settle it, because $$ is
# shared by every zsh subshell forked from one shell. The kernel has the
# liveness information we would be guessing at.
APEX_LOCK_WAIT="${APEX_LOCK_WAIT:-5}"     # seconds to wait before giving up
APEX_LOCK_POLL="${APEX_LOCK_POLL:-0.02}"  # how often a waiter retries
APEX_LOCK_STALE="${APEX_LOCK_STALE:-30}"  # fallback only: when a lockdir is junk

typeset -gA APEX_LOCK_FD                  # lockpath -> descriptor we hold it on

# _apex_have_flock — 0 when zsh/system can lock for us. Answer is cached.
_apex_have_flock() {
	setopt localoptions no_err_return
	if [[ -z ${APEX_HAVE_FLOCK-} ]]; then
		APEX_HAVE_FLOCK=1
		if zmodload zsh/system 2>/dev/null && zsystem supports flock 2>/dev/null; then
			APEX_HAVE_FLOCK=0
		fi
	fi
	return $APEX_HAVE_FLOCK
}

# _apex_mtime <path> — prints the file's mtime as a unix timestamp, or nothing.
_apex_mtime() {
	local -a st
	zmodload -F zsh/stat b:zstat 2>/dev/null || return 1
	zstat -A st +mtime "$1" 2>/dev/null || return 1
	printf '%s' "$st[1]"
}

# apex_lock_acquire <lockpath> — 0 when held, 1 when it gave up waiting.
#
# The lock lives on a descriptor, so acquire, critical section and release must
# all run in the SAME shell. A subshell is fine as long as it contains all three
# — `seq=$(apex_member_merge_bump …)` is correct, because the whole section
# happens inside that command substitution. What is not fine is taking the lock
# in a subshell and doing the work outside it: the descriptor closes when the
# subshell exits, so the lock is gone before the section starts.
#
# One acquire per path per shell, too. APEX_LOCK_FD[$lock] is overwritten rather
# than guarded, and flock does not self-conflict across two descriptors in one
# process, so a nested acquire of the same path would leak the first descriptor
# and silently fail to exclude. No caller does this today.
#
# -i matters as much as -t here. zsystem flock retries once a second by default,
# and a critical section is two jq forks — tens of milliseconds. A waiter polling
# on that cadence is running a lottery it mostly loses, which showed up as most
# of a 16-writer fan-out timing out and writing unlocked.
#
# The lock is on the file that was opened, not on its path. If that was removed
# meanwhile (apex_lock_retire) and the path is in use again, as when a session is
# renamed and renamed back, this has locked nothing that anyone else looks at. So
# it starts over on the new file. Likewise when the file is gone before it could
# be opened, which zsystem reports at once and as it does a timeout.
apex_lock_acquire() {
	setopt localoptions no_err_return
	local lock="$1" fd i
	mkdir -p "${lock%/*}" 2>/dev/null
	if _apex_have_flock; then
		for i in {1..20}; do
			: >> "$lock" 2>/dev/null || return 1
			if ! zsystem flock -t "$APEX_LOCK_WAIT" -i "$APEX_LOCK_POLL" -f fd "$lock" 2>/dev/null; then
				[[ ! -e $lock ]] || return 1
				continue
			fi
			if _apex_lock_current "$lock" "$fd"; then
				APEX_LOCK_FD[$lock]=$fd
				return 0
			fi
			zsystem flock -u "$fd" 2>/dev/null
		done
		return 1
	fi
	_apex_lockdir_acquire "$lock.d"
}

# _apex_lock_current <lockpath> <descriptor> — is the file at that path the one
# the descriptor has open? Yes where zsh cannot tell.
_apex_lock_current() {
	setopt localoptions no_err_return
	local -a there=() ours=()
	zmodload -F zsh/stat b:zstat 2>/dev/null || return 0
	zstat -A ours -f "$2" +inode 2>/dev/null || return 0
	zstat -A there +inode "$1" 2>/dev/null || return 1
	[[ $there[1] == "$ours[1]" ]]
}

# apex_lock_release <lockpath>
apex_lock_release() {
	setopt localoptions no_err_return
	local lock="$1" fd="${APEX_LOCK_FD[$1]-}"
	if [[ -n "$fd" ]]; then
		unset "APEX_LOCK_FD[$lock]"
		zsystem flock -u "$fd" 2>/dev/null
		return 0
	fi
	rmdir "$lock.d" 2>/dev/null
}

# apex_lock_retire <lockpath> — release a lock that is held, and remove its file:
# the key it guards is going away, because its record was destroyed or moved to
# another key. In this order, and only by the holder. Removed after the release,
# the file could be one that somebody has just locked, and the next to come would
# lock another beside it.
apex_lock_retire() {
	setopt localoptions no_err_return
	rm -f "$1"
	apex_lock_release "$1"
}

# _apex_lockdir_acquire <lockdir> — fallback for a zsh built without zsh/system.
#
# mkdir is an atomic create-exclusive, so the acquire itself is sound (but not with
# the one of uutils coreutils 0.10.0, which can succeed for two, issue #143); what it
# cannot do safely is recover a lock whose holder died, for the reason in the
# block comment above. So it never steals one. A wedged lock therefore costs
# each later writer one $APEX_LOCK_WAIT stall and then an unlocked write with a
# `lock_timeout` event (see _apex_member_lock) — degraded and noisy, never
# wedged. Only once we have already given up, and only if the directory has sat
# there far longer than any real critical section, is it cleared so the *next*
# writer starts clean; we do not claim it ourselves, which is precisely the step
# that cannot be made single-winner. That clear is the one remaining way to get
# two holders here: a live-but-stalled holder past $APEX_LOCK_STALE has its
# directory removed under it, and the next writer then mkdirs alongside it. It
# needs a critical section two jq forks long to hang for 30s, so it trades the
# ordinary crash path for a pathological one.
_apex_lockdir_acquire() {
	setopt localoptions no_err_return
	local lock="$1" deadline now mt
	deadline=$(( $(date +%s) + APEX_LOCK_WAIT ))
	while true; do
		mkdir "$lock" 2>/dev/null && return 0
		now=$(date +%s)
		if (( now >= deadline )); then
			mt=$(_apex_mtime "$lock") || mt=""
			if [[ -n "$mt" ]] && (( now - mt > APEX_LOCK_STALE )); then
				rmdir "$lock" 2>/dev/null
			fi
			return 1
		fi
		sleep "$APEX_LOCK_POLL"
	done
}

# apex_member_lockpath <manager> <session>
apex_member_lockpath() { printf '%s/%s/members/.%s.lock' "$APEX_ROOT" "$1" "$2"; }

# _apex_member_lock <manager> <session>
# Acquires the record's lock, or logs the timeout and lets the caller proceed
# unlocked — a dropped state update is worse than a racy one, and the whole
# point of this issue is that losing a write must not be silent.
#
# The caller must release in the same shell that called this: see apex_lock_acquire.
_apex_member_lock() {
	setopt localoptions no_err_return
	apex_lock_acquire "$(apex_member_lockpath "$1" "$2")" && return 0
	apex_event "$1" "$(jq -nc --arg s "$2" \
		'{event:"lock_timeout", session:$s}')" 2>/dev/null
	return 1
}

# apex_member_key <manager> <key> — the key that member has now (issue #119).
#
# A member that gets another key leaves a note of it under the old one, for
# whoever still goes by that: a timer, a partner half way through a relay, a
# manager that remembers it. Prints <key> itself for a member that never moved,
# and for one that is gone. Cheap: it reads no record.
#
# One note is enough to get there (apex_member_rekey sees to that), but another
# move can be under way, so a few more are followed. A record beside the note is the
# member's, as a move can have been killed, unless it was put back there
# (_apex_member_put_back).
apex_member_key() {
	local APEX_FOUND
	_apex_member_find "$1" "$2" || true
	printf '%s' "$APEX_FOUND"
}

# apex_member_exists <manager> <session> — is there a record of that member, under
# whatever key it has now?
#
# One lookup, and not a key first and then a look at its file: a member that moved
# in between would be taken for gone, and "gone" is what a caller drops a message
# or a write for.
apex_member_exists() {
	local APEX_FOUND
	_apex_member_find "$1" "$2"
}

# _apex_member_find <manager> <key> — look for the record. Sets APEX_FOUND to the
# key it was seen under, or to <key>, returning 1, when there is none.
#
# A record is always under one key, but this looks at one after the other, and a
# session renamed and renamed back can have it pass by on the other side. So "none"
# has to hold for a few rounds. Those cost little: they start no process.
_apex_member_find() {
	setopt localoptions no_err_return
	local key note i round
	for round in {1..5}; do
		key="$2"
		for i in {1..10}; do
			if _apex_member_at "$1" "$key"; then
				APEX_FOUND=$key
				return 0
			fi
			note="$APEX_ROOT/$1/moved/$key"
			[[ -f $note ]] || break
			{ key=$(<"$note") } 2>/dev/null
		done
	done
	APEX_FOUND=$2
	return 1
}

# _apex_member_put_back <manager> <key> — is the record under <key> an old one, put
# back after its member had moved (issue #158)?
#
# A writer that gave up on the lock reads the record and then puts a new one in its
# place. When a move is completed in between, that is a second record of the member,
# under the key it left. To take it for the member would set the real one aside, and
# its inbox with it. It is told by the note, which leads to a record of the same
# registration: what has that key by right has no note, or the note of a move that was
# killed, which leads to no record, or to another member's.
#
# For nearly every key there is no note, and then this costs nothing.
_apex_member_put_back() {
	setopt localoptions no_err_return
	local dir="$APEX_ROOT/$1" key="$2" i
	[[ -f $dir/moved/$key && -f $dir/members/$key.json ]] || return 1
	for i in {1..10}; do
		{ key=$(<"$dir/moved/$key") } 2>/dev/null
		# Back where it began: a move there and a move back, one of them killed.
		[[ -n $key && $key != "$2" ]] || return 1
		[[ ! -f $dir/members/$key.json ]] || break
		[[ -f $dir/moved/$key ]] || return 1
	done
	[[ ! -f $dir/moved/$key || $(cat "$dir/moved/$key" 2>/dev/null) != "$2" ]] || return 1
	_apex_same_registration "$1" "$2" "$key"
}

# _apex_same_registration <manager> <key> <key> — are both records there, and of one
# member?
_apex_same_registration() {
	jq -es 'map([.spawned_at, .role, .issue, .review_pr, .worktree]) | length == 2 and .[0] == .[1]' \
		"$(apex_member_file "$1" "$2")" "$(apex_member_file "$1" "$3")" >/dev/null 2>&1
}

# _apex_member_at <manager> <key> — is the member's record under <key>? Looked at once
# more in the end, as one that was put back can be removed meanwhile.
_apex_member_at() {
	[[ -f $APEX_ROOT/$1/members/$2.json ]] && ! _apex_member_put_back "$1" "$2" \
		&& [[ -f $APEX_ROOT/$1/members/$2.json ]]
}

# _apex_member_sweep <manager> [<seconds>] — remove every record that was put back.
# Under its lock, which a move to or from that key needs too. One that is still locked
# after that time (0) stays: nothing is found by it, and the next list of the members
# comes here again.
_apex_member_sweep() {
	setopt localoptions no_err_return
	local key lock APEX_LOCK_WAIT="${2:-0}"
	for key in "$APEX_ROOT/$1/moved"/*(N:t); do
		_apex_member_put_back "$1" "$key" || continue
		lock=$(apex_member_lockpath "$1" "$key")
		apex_lock_acquire "$lock" || continue
		if _apex_member_put_back "$1" "$key"; then
			rm -f "$(apex_member_file "$1" "$key")"
			apex_lock_retire "$lock"
		else
			apex_lock_release "$lock"
		fi
	done
}

# _apex_member_take <manager> <session> — lock a member's record, under the key
# it has now. It can move while this waits, so that is looked up again once the
# lock is held. Sets APEX_KEY, and APEX_HELD to the lock to release, "" when it
# timed out (see _apex_member_lock); the caller has both as locals.
_apex_member_take() {
	setopt localoptions no_err_return
	local now
	APEX_KEY=$(apex_member_key "$1" "$2")
	while true; do
		APEX_HELD=$(apex_member_lockpath "$1" "$APEX_KEY")
		_apex_member_lock "$1" "$APEX_KEY" || APEX_HELD=""
		now=$(apex_member_key "$1" "$APEX_KEY")
		[[ $now != "$APEX_KEY" ]] || return 0
		[[ -z $APEX_HELD ]] || apex_lock_release "$APEX_HELD"
		APEX_KEY=$now
	done
}

# _apex_member_done <manager> — the end of a write that _apex_member_take began. 1
# when it has to be done again: it went ahead without the lock, and the member has
# another key now. What was written may have gone along, or be in a record that this
# has put back. Twice is better than not at all, as for a message (_inbox_put).
_apex_member_done() {
	setopt localoptions no_err_return
	if [[ -n $APEX_HELD ]]; then
		apex_lock_release "$APEX_HELD"
		return 0
	fi
	[[ $(apex_member_key "$1" "$APEX_KEY") != "$APEX_KEY" ]] || return 0
	_apex_member_sweep "$1"
	return 1
}

# _apex_member_write <file> <patch> [<extra-jq-filter>] [<record>]
# Read-merge-write of an already-locked member file. 1 when there is none, unless
# <record> is given, to start from: without the lock it can have just moved. Sets
# APEX_WROTE to the new record, for a caller that has it as a local.
_apex_member_write() {
	setopt localoptions no_err_return
	local file="$1" patch="$2" filter="${3:-.}" base merged
	base=$(cat "$file" 2>/dev/null) || base="${4:-}"
	[[ -n $base ]] || return 1
	merged=$(printf '%s\n%s\n' "$base" "$patch" | jq -s ".[0] * .[1] | ${filter}") || return 1
	(( ! ${+APEX_WROTE} )) || APEX_WROTE=$merged
	apex_write_atomic "$file" "$merged"
}

# apex_member_create <manager> <session> <json-object> [<jq-filter>]
# Shallow-merges the object into the member record, creating it if absent, and
# then runs the filter over the result, for a change that depends on what is there.
# The only writer that creates a record: everything else may run after one was
# removed (reap) and must not bring it back. Everything else also finds a member
# that has another key by now, and this does not: a key given to a new member is
# no longer the old one's.
apex_member_create() {
	setopt localoptions no_err_return
	local manager="$1" session="$2" patch="$3" file lock rc held
	file=$(apex_member_file "$manager" "$session")
	lock=$(apex_member_lockpath "$manager" "$session")
	_apex_member_lock "$manager" "$session" && held=0 || held=1
	_apex_member_write "$file" "$patch" "${4:-.}" '{}'
	rc=$?
	if (( rc == 0 )); then rm -f "$(apex_moved_file "$manager" "$session")"; fi
	if (( held == 0 )); then apex_lock_release "$lock"; fi
	return $rc
}

# apex_member_merge <manager> <session> <json-object> [<jq-filter>]
# apex_member_create for a record that is there. One that is not is left so, and
# that is no failure.
apex_member_merge() {
	setopt localoptions no_err_return
	apex_member_merge_existing "$@" && return 0
	! apex_member_exists "$1" "$2"
}

# apex_member_merge_existing <manager> <session> <json-object> [<jq-filter>]
# apex_member_merge, for a caller that needs to know: returns 1 without a record.
apex_member_merge_existing() {
	setopt localoptions no_err_return
	local file rc=1 APEX_KEY APEX_HELD
	apex_member_exists "$1" "$2" || return 1
	_apex_member_take "$1" "$2"
	file=$(apex_member_file "$1" "$APEX_KEY")
	if [[ -f $file ]]; then
		_apex_member_write "$file" "$3" "${4:-.}"
		rc=$?
	fi
	_apex_member_done "$1" || { apex_member_merge_existing "$@"; return }
	return $rc
}

# apex_member_merge_here <manager> <session> <json-object> [<jq-filter>]
# apex_member_merge_existing for something learned about this very key, such as
# that its pane is gone. Of no use to a member that has another one by now.
apex_member_merge_here() {
	setopt localoptions no_err_return
	local file lock rc=1 held
	file=$(apex_member_file "$1" "$2")
	[[ -f $file ]] || return 1
	lock=$(apex_member_lockpath "$1" "$2")
	_apex_member_lock "$1" "$2" && held=0 || held=1
	if [[ -f $file ]]; then
		_apex_member_write "$file" "$3" "${4:-.}"
		rc=$?
	fi
	if (( held == 0 )); then
		apex_lock_release "$lock"
	elif _apex_member_put_back "$1" "$2"; then
		_apex_member_sweep "$1"
		rc=1
	fi
	return $rc
}

# apex_member_claim <manager> <key> — from now on this key is that of whoever is
# about to be registered or moved there. The member that had it before is no
# longer found by it. To be called before the pane says that it has the key: with
# the note still there, the pane would pass for that other member, and have its
# record moved here.
apex_member_claim() { rm -f "$(apex_moved_file "$1" "$2")"; }

# apex_member_remove <manager> <session> — the record, under the lock so that no
# merge_existing can land between its check and its write, and what goes with it:
# the inbox, which is not for the next member on this key, and the notes of the
# keys it had before, and one here that no move followed up. A move leaves the
# lock of an inbox there was none of, so that goes without one too. Whoever waits
# for it then starts over on a new file (apex_lock_acquire).
apex_member_remove() {
	setopt localoptions no_err_return
	local held inbox note
	# While there is still the note to tell one that was put back by.
	_apex_member_sweep "$1"
	local -a notes=("$(apex_moved_file "$1" "$2")")
	for note in "$APEX_ROOT/$1/moved"/*(N); do
		[[ $(<"$note") != "$2" ]] || notes+=("$note")
	done
	_apex_member_lock "$1" "$2" && held=0 || held=1
	rm -f "$(apex_member_file "$1" "$2")" $notes
	if (( held == 0 )); then apex_lock_retire "$(apex_member_lockpath "$1" "$2")"; fi
	inbox=$(apex_inbox_file "$1" "$2")
	[[ -f $inbox || -f $inbox.lock ]] || return 0
	apex_lock_acquire "$inbox.lock" && held=0 || held=1
	rm -f "$inbox" "$inbox.handled"
	if (( held == 0 )); then apex_lock_retire "$inbox.lock"; fi
}

# _apex_move_timeout <manager> <key> <lockpath> — log that a member was not moved,
# because this lock could not be had.
_apex_move_timeout() {
	apex_event "$1" "$(jq -nc --arg s "$2" --arg f "${3:t}" \
		'{event:"lock_timeout", session:$s, file:$f, move:true}')" 2>/dev/null
}

# apex_member_rekey <manager> <old> <new> [<json-object>] [<jq-filter>]
# Moves a member's own state from one key to another: its record, merged with the
# object and run through the filter on the way, and its inbox with the position
# up to which it was read. Returns 1 when there is no record under <old>, which is
# also what the second of two callers finds, and when it could not be moved.
# Whatever is under <new> is replaced.
#
# For _apex_member_move in tmux-apex.sh, which also does what other records say
# about the member, and sees to it that <new> is free.
#
# No write may land beside the move, so it holds every lock a writer of either
# would take: both inboxes, then both records. `check` takes two as well, its
# inbox and then the record, so keep that order. Unlike a writer, it does not go on
# after a timeout: of two moves side by side, one clears what the other has just
# made, and the messages are gone (issue #143). Nothing is lost by not moving, and
# the member's next hook tries again.
#
# The writers do go on, so the inbox is not copied but gets a second name, and is
# made first when there is none. Then what a sender appends under the old one, while
# this hangs, is under the new one too. A copy is for a file system without hard links,
# and what comes to the old one after it is added in the end.
#
# The `mv` of the record is the whole move, and everything else only prepares it or
# cleans up after it, because a hook process can be killed at any point. A note
# counts only without a record beside it, and an inbox only at the key of its
# member. So until the `mv` the member has all it had under <old>, and what is under
# <new> is only what the next attempt replaces. After it the member has all of it
# under <new>, and what is left under <old> is nobody's, until a registration or
# another move clears it. At every moment it has one key, and a writer that waited
# for a lock finds out which by asking again (_apex_member_take, _inbox_take).
apex_member_rekey() {
	setopt localoptions no_err_return
	local manager="$1" old="$2" new="$3" patch="${4:-}" filter="${5:-.}" rc=1 lock
	local from to note inbox goes copied=""
	[[ -n $patch ]] || patch='{}'
	if [[ $old == "$new" ]]; then
		apex_member_merge_here "$manager" "$old" "$patch" "$filter"
		return
	fi
	from=$(apex_member_file "$manager" "$old") to=$(apex_member_file "$manager" "$new")
	inbox=$(apex_inbox_file "$manager" "$old") goes=$(apex_inbox_file "$manager" "$new")
	note=$(apex_moved_file "$manager" "$old")
	local -a held=()
	for lock in "$inbox.lock" "$goes.lock" \
		"$(apex_member_lockpath "$manager" "$old")" "$(apex_member_lockpath "$manager" "$new")"; do
		if ! apex_lock_acquire "$lock"; then
			_apex_move_timeout "$manager" "$old" "$lock"
			for lock in $held; do apex_lock_release "$lock"; done
			return 1
		fi
		held=("$lock" $held)
	done
	if [[ -f $from ]]; then
		rm -f "$goes" "$goes.handled"
		rc=0
		[[ -f $inbox ]] || { : >> "$inbox" } 2>/dev/null || rc=1
		(( rc )) || ln "$inbox" "$goes" 2>/dev/null || { cp "$inbox" "$goes" && copied=$(wc -c < "$goes") } || rc=1
		[[ ! -f $inbox.handled ]] || cp "$inbox.handled" "$goes.handled" || rc=1
		# A full disk: the member stays where it is, whole.
		(( rc )) || apex_write_atomic "$note" "$new" || rc=1
		(( rc )) || [[ $patch == '{}' && $filter == . ]] \
			|| _apex_member_write "$from" "$patch" "$filter" || rc=1
		if (( rc == 0 )); then
			mv -f "$from" "$to"
			rc=$?
		fi
	fi
	if (( rc == 0 )); then
		# What a sender put in the old one since it was copied. One that comes later
		# still sees that the member has moved (_inbox_put).
		[[ -z $copied ]] || tail -c "+$(( copied + 1 ))" "$inbox" >> "$goes"
		rm -f "$inbox" "$inbox.handled" "$(apex_moved_file "$manager" "$new")"
		# The keys it had before <old> lead straight to <new>, not by way of a key
		# that can be given to another member.
		for note in "$APEX_ROOT/$manager/moved"/*(N); do
			[[ $(<"$note") != "$old" ]] || apex_write_atomic "$note" "$new"
		done
	elif [[ -f $from ]]; then
		# It failed. The inbox goes from the new key, where an integration would take
		# each attempt for a new message and `check` again at once (issue #123).
		rm -f "$goes" "$goes.handled"
	fi
	for lock in $held; do
		if (( rc == 0 )) && [[ $lock == "$inbox.lock" || $lock == "$(apex_member_lockpath "$manager" "$old")" ]]; then
			apex_lock_retire "$lock"
		else
			apex_lock_release "$lock"
		fi
	done
	return $rc
}

# apex_member_merge_bump <manager> <session> <json-object> [<jq-filter>]
# Merges the patch and increments seq in the same critical section, printing the
# new seq. Bumping outside the lock let two hook processes read the same seq and
# both claim it, so a settle callback armed for one turn could match another's.
# Returns 1 without a record.
#
# A write without the lock is done again (_apex_member_done) only while seq is what it
# was before: else this one went along with the move, or there is news since, and an
# old status would go over a newer one. The seq it claimed is printed all the same. If
# there is news, a timer for it finds another seq.
apex_member_merge_bump() {
	setopt localoptions no_err_return
	local file rc=1 seq was="" APEX_KEY APEX_HELD APEX_WROTE=""
	apex_member_exists "$1" "$2" || return 1
	_apex_member_take "$1" "$2"
	[[ -n $APEX_HELD ]] || was=$(apex_member_get "$1" "$APEX_KEY" seq)
	file=$(apex_member_file "$1" "$APEX_KEY")
	if [[ -f $file ]] \
		&& _apex_member_write "$file" "$3" "${4:-.} | .seq = ((.seq // 0) + 1)"; then
		rc=0
		# From what was written, not from the file: a concurrent bump could land first,
		# and we would report a seq we do not own, or a move, and there would be none.
		seq=$(printf '%s\n' "$APEX_WROTE" | jq -r '.seq' 2>/dev/null)
	fi
	if ! _apex_member_done "$1" && [[ $(apex_member_get "$1" "$2" seq) == "$was" ]]; then
		apex_member_merge_bump "$@"
		return
	fi
	if (( rc == 0 )); then printf %s "$seq"; fi
	return $rc
}

# apex_member_merge_cas <manager> <session> <json-object> <key> <expected>
# Merges only while <key> still holds <expected>, re-read under the lock.
# Returns 1 without writing when it has changed, or the record is gone — for writers whose correctness
# depends on a value they read earlier (`pending --mark-delivered` advancing
# pinged_seq to a seq that may already be stale).
apex_member_merge_cas() {
	setopt localoptions no_err_return
	local patch="$3" key="$4" want="$5" file rc=1 cur APEX_KEY APEX_HELD
	_apex_member_take "$1" "$2"
	file=$(apex_member_file "$1" "$APEX_KEY")
	cur=$(jq -r --arg k "$key" '.[$k] // "" | tostring' "$file" 2>/dev/null)
	if [[ -f $file && "$cur" == "$want" ]]; then
		_apex_member_write "$file" "$patch"
		rc=$?
	fi
	_apex_member_done "$1" || { apex_member_merge_cas "$@"; return }
	return $rc
}

# apex_member_jq <manager> <session> <jq-arg>… — run jq on a member's record,
# wherever that is now. Prints nothing and returns 1 without a record.
#
# For every read by a key that was looked up earlier. The record can move between
# finding the file and opening it, and then jq says nothing, which a caller would
# take for an empty field: no agent, no partner, nothing to settle. So that read
# is done again, under the new key. 2 is what jq returns for a file it could not
# open; any other status is its answer, and is passed on.
apex_member_jq() {
	setopt localoptions no_err_return
	local file out rc i manager="$1" key="$2"
	shift 2
	for i in {1..10}; do
		file=$(apex_member_file "$manager" "$(apex_member_key "$manager" "$key")")
		out=$(jq "$@" "$file" 2>/dev/null)
		rc=$?
		if (( rc != 2 )); then
			[[ -z $out ]] || print -r -- "$out"
			return $rc
		fi
		apex_member_exists "$manager" "$key" || return 1
	done
	return 2
}

# apex_member_get <manager> <session> <key>
# Prints the raw value ("" when absent or null).
apex_member_get() {
	apex_member_jq "$1" "$2" -r --arg k "$3" '.[$k] // "" | tostring'
}

# apex_event <manager> <json-object>
# Appends one event, stamped with wall-clock time.
apex_event() {
	local manager="$1" obj="$2" file line
	file=$(apex_events_file "$manager")
	mkdir -p "${file%/*}"
	line=$(printf '%s' "$obj" | jq -c --argjson t "$(date +%s)" '. + {at: $t}') || return 1
	printf '%s\n' "$line" >> "$file"
}

# apex_members <manager> — prints one session name per line
apex_members() {
	local dir f
	dir=$(apex_members_dir "$1")
	[[ -d "$dir" ]] || return 0
	_apex_member_sweep "$1"
	for f in "$dir"/*.json(N); do
		f="${f##*/}"
		printf '%s\n' "${f%.json}"
	done
}

# apex_manager_of <session> — the manager session governing <session>, via tmux option
apex_manager_of() {
	tmux show-option -t "$1" -qv @apex_session 2>/dev/null
}
