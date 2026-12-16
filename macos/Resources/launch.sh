#!/bin/sh
# Starts one agent in a terminal. Runs under the user's login shell, so PATH has
# everything their own terminal has. Arguments come through the environment, which
# needs no quoting, and are dropped before the agent starts.
bin=$MUSTR_APP_BIN project=$MUSTR_APP_PROJECT workspace=$MUSTR_APP_WORKSPACE
agent=$MUSTR_APP_AGENT prompt=$MUSTR_APP_PROMPT
unset MUSTR_APP_BIN MUSTR_APP_PROJECT MUSTR_APP_WORKSPACE MUSTR_APP_AGENT MUSTR_APP_PROMPT MUSTR_APP_LAUNCH

# The command that matches this app, for the agent and whatever it runs.
PATH=$(dirname "$bin"):$PATH
export PATH

set -- agent -p "$project" -w "$workspace" open --id "$agent" --track
[ -n "$prompt" ] && set -- "$@" "--prompt=$prompt"
"$bin" "$@" && exit
# The terminal closes when this script ends, and macOS's login(1) in between drops
# the exit code, so a failure has to be held on screen here.
stty sane 2>/dev/null  # an agent that crashed leaves the terminal in raw mode
printf '\nThe agent failed. Press Return to close.\n'
read -r _
