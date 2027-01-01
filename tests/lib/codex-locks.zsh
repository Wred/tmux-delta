# Sourced by the suites that need codex's lock files: codex holds a flock on
# $CODEX_HOME/thread-writer-locks/<conversation>.lock while that is open, and when it is
# killed the file stays behind.

typeset -gA _holders=()
# open_lock <conversation> — something holds it. Does nothing when it already does.
open_lock() {
	local f="$CODEX_HOME/thread-writer-locks/$1.lock" ready
	local -i i
	(( ${+_holders[$1]} )) && return 0
	mkdir -p "${f:h}"
	ready=$(mktemp "${TMPDIR:-/tmp}/cl.XXXXXX")
	perl -MFcntl=:flock -e 'open(F, ">>", $ARGV[0]) or die; flock(F, LOCK_EX | LOCK_NB) or die;
		open(R, ">", $ARGV[1]) or die; print R $$; close R; sleep 600' "$f" "$ready" >/dev/null 2>&1 &!
	for (( i = 0; i < 250; i++ )); do [[ -s $ready ]] && break; sleep 0.02; done
	_holders[$1]=$(<"$ready")
	command rm -f "$ready"
}
# kill_lock <conversation> — what held it was killed. close_lock: it was closed.
kill_lock() {
	local -i i
	(( ${+_holders[$1]} )) || return 0
	kill -9 $_holders[$1] 2>/dev/null || true # a subshell may have
	unset "_holders[$1]"
	# A suite can have removed the directory, with nothing left to wait for.
	[[ -e "$CODEX_HOME/thread-writer-locks/$1.lock" ]] || return 0
	# Its end is not waited for otherwise.
	for (( i = 0; i < 100; i++ )); do
		perl -MFcntl=:flock -e 'open(F, ">>", $ARGV[0]) or die; exit(flock(F, LOCK_EX | LOCK_NB) ? 0 : 1)' \
			"$CODEX_HOME/thread-writer-locks/$1.lock" && return 0
		sleep 0.02
	done
}
close_lock() { kill_lock "$1"; command rm -f "$CODEX_HOME/thread-writer-locks/$1.lock" }
close_locks() { local id; for id in ${(k)_holders}; do close_lock "$id"; done; return 0 }
