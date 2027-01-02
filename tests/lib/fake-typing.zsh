# For a fake tmux: what apex types goes in behind a check that the pane is in no
# tmux mode (_type_unless_mode). Sourced with the fake's arguments in $@, this
# runs the fake again with the `send-keys` that amounts to, as its pane is in none.
#
#   if-shell -F -t <pane> <condition> <command> <else>
#   load-buffer -b <buffer> - ; if-shell -F -t <pane> <condition> <paste> <else>
case ${1:-} in
	if-shell)
		"$ZSH_ARGZERO" ${=${@[-2]%% \;*}}
		print typed
		exit 0 ;;
	load-buffer)
		"$ZSH_ARGZERO" send-keys -t "${@[-4]}" -l -- "$(cat)"
		print typed
		exit 0 ;;
esac
