#!/bin/bash
# Rebuilds mustr from this checkout and installs it afresh: the app goes to
# /Applications, the `mustr` command to ~/.local/bin, the skill to the agents.
#   ./install.sh          asks before it stops agents that run in the app
#   ./install.sh --yes    does not ask
# Your data in ~/.mustr is not touched, and sessions resume in the new app.
set -euo pipefail
cd "$(dirname "$0")"
DEST=/Applications/mustr.app
COPIES='/mustr\.app' # any installed or built one, but not the debug one
# For trying this script out: install there, and leave all other copies alone.
if [[ -n "${MUSTR_INSTALL_DIR:-}" ]]; then
  DEST="$MUSTR_INSTALL_DIR/mustr.app"
  COPIES="^$DEST"
fi
NEW="$PWD/build/install/mustr.app"
LOG="$PWD/build/install.log"

# -a: pgrep leaves out its own ancestors otherwise, and this may run inside mustr.
running() { pgrep -af "$COPIES/Contents/MacOS/mustr-app\$"; }
agents() { pgrep -af "$COPIES/Contents/Helpers/mustr agent .* --track"; }

swap() {
  local old="$PWD/build/install/old.app" pids
  trap 'echo "failed, see above"' ERR
  if pids="$(running)"; then
    # Not a polite quit, which would ask about the agents once more.
    kill $pids
    for _ in {1..50}; do running >/dev/null || break; sleep 0.1; done
    if running >/dev/null; then echo "failed: mustr does not quit"; exit 1; fi
    for _ in {1..30}; do agents >/dev/null || break; sleep 0.1; done
  fi
  rm -rf "$old"
  if [[ -e "$DEST" ]]; then mv "$DEST" "$old"; fi
  if ! mv "$NEW" "$DEST"; then
    if [[ -e "$old" ]]; then mv "$old" "$DEST"; fi
    echo "failed: cannot write to $DEST"
    exit 1
  fi
  rm -rf "$PWD/build/install"
  "$DEST/Contents/Helpers/mustr" setup
  if [[ -z "${MUSTR_INSTALL_DIR:-}" ]]; then
    # A second copy would confuse macOS about which one to open.
    rm -rf "$PWD/build/mustr.app"
    # open hands its environment to the app, and the app to every agent in it.
    env -i HOME="$HOME" USER="$USER" PATH=/usr/bin:/bin:/usr/sbin:/sbin open "$DEST"
  fi
  echo "installed $DEST"
}

if [[ "${1:-}" == --swap ]]; then swap; exit; fi

rm -rf build/install
mkdir -p build/install
APP="$NEW" ./build.sh

if running >/dev/null && count="$(agents | wc -l | tr -d ' ')" && [[ "$count" != 0 && "${1:-}" != --yes ]]; then
  echo "mustr is open, and installing stops its agents: $count. Their sessions are kept."
  if [[ ! -t 0 ]]; then echo "Run again with --yes to go on." >&2; exit 1; fi
  read -rp "Go on? [y/N] " answer
  [[ "$answer" == [yY]* ]] || exit 1
fi

# This script may run in the very app it replaces, so the rest happens in a
# session of its own and outlives the terminal.
: >"$LOG"
perl -MPOSIX=setsid -e 'exit if fork; setsid; exec @ARGV or die "$!\n"' \
  /bin/bash "$PWD/install.sh" --swap >>"$LOG" 2>&1 </dev/null
for _ in {1..300}; do
  if grep -qE '^(installed|failed)' "$LOG"; then break; fi
  sleep 0.1
done
cat "$LOG"
grep -q '^installed' "$LOG"
