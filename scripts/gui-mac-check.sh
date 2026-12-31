#!/usr/bin/env bash
# Build and check the macOS app on the mac, from this tree. A maintainer tool,
# never run by an installer. It copies gui/ (without build output) and
# docs/images/logo.png to ~/nice-dns-gui-build/ there and runs one of:
#
#   check             swift build, then KitCheck
#   app               assemble and sign build/nice-dns.app (make)
#   screenshot <dir>  build the app, draw its window, Settings and its menu
#                     panel once per status fixture (no Settings where nothing
#                     is installed), and copy the pictures into <dir>
#
# It touches nothing else on the mac, and refuses while nice-dns is being
# installed or rebuilt there: a build then takes the memory the stack needs.
#
# Usage: scripts/gui-mac-check.sh check|app|screenshot <dir>
# Environment: NICE_DNS_MAC, the ssh name of the mac (default: mac).
# Exit: 0 passed; 1 a build or a check failed; 2 usage, or the mac does not
#       answer; 3 an install or a rebuild runs there.
# Needs: ssh and rsync; on the mac, the Command Line Tools.

set -euo pipefail

usage() { echo "usage: ${0##*/} check|app|screenshot <dir>" >&2; exit 2; }
MODE="${1:-}" OUT=""
case "$MODE" in
  check|app) [ $# -eq 1 ] || usage ;;
  screenshot) [ $# -eq 2 ] && [ -n "$2" ] || usage; OUT="$2" ;;
  *) usage ;;
esac
MAC="${NICE_DNS_MAC:-mac}"
case "$MAC" in -*) echo "not an ssh name: '$MAC'" >&2; exit 2 ;; esac
TREE="$(cd "$(dirname "$0")/.." && pwd)"
DEST=nice-dns-gui-build

on_mac() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$MAC" "$@"; }

# The bracketed letters keep the pattern from matching the shell that asks.
busy="$(on_mac 'pgrep -fl "[i]nstall-mac\.sh|[s]tart-container(-root)?\.sh|/[n]ice-dns (install|reinstall|update|switch|restart|uninstall|bridges)" || [ $? -eq 1 ]')" \
  || { echo "$MAC does not answer over ssh" >&2; exit 2; }
if [ -n "$busy" ]; then
  echo "nice-dns is being installed or rebuilt on $MAC; try again when it is done:" >&2
  printf '%s\n' "$busy" >&2
  exit 3
fi

on_mac "mkdir -p $DEST/gui $DEST/docs/images"
# --delete keeps what is excluded, so the build output there is reused.
rsync -a --delete --exclude target/ --exclude .build/ --exclude /mac/build/ \
  -e 'ssh -o BatchMode=yes' "$TREE/gui/" "$MAC:$DEST/gui/"
rsync -a -e 'ssh -o BatchMode=yes' "$TREE/docs/images/logo.png" "$MAC:$DEST/docs/images/"

case "$MODE" in
  check) on_mac "cd $DEST/gui/mac && swift build && make check" || exit 1 ;;
  app) on_mac "cd $DEST/gui/mac && make" || exit 1 ;;
  screenshot)
    mkdir -p "$OUT"
    # The app draws only inside the gui session (DEC-024). The `nice-dns` it
    # finds prints a fixture, so no picture shows the mac's own status.
    on_mac "cd $DEST/gui/mac && make" || exit 1
    on_mac "cd $DEST/gui/mac && bash -s" <<'SHOTS' || exit 1
set -euo pipefail
rm -rf build/shots build/shots-bin
mkdir -p build/shots build/shots-bin
fixtures="$(cd ../share/fixtures && pwd)"
printf '#!/bin/sh\ncat "$SHOT_FIXTURE"\nexit "$SHOT_EXIT"\n' >build/shots-bin/nice-dns
chmod 755 build/shots-bin/nice-dns
shot() {
  sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" env HOME="$HOME" \
    PATH="$PWD/build/shots-bin:/usr/bin:/bin" SHOT_FIXTURE="$1" SHOT_EXIT="$2" \
    NICE_DNS_GUI_NOW=1794251940 \
    build/nice-dns.app/Contents/MacOS/NiceDNSGUI "$3" "$PWD/build/shots/$4" "${@:5}" </dev/null
}
for f in "$fixtures"/status-*.tsv; do
  n="$(basename "$f" .tsv)"
  code=0
  if grep -q "^install$(printf '\t')installed$(printf '\t')no$" "$f"; then code=1; fi
  shot "$f" "$code" --screenshot "$n-window.png"
  shot "$f" "$code" --screenshot-panel "$n-panel.png"
  if [ "$code" -eq 0 ]; then shot "$f" "$code" --screenshot "$n-settings.png" --view settings; fi
done
SHOTS
    rsync -a -e 'ssh -o BatchMode=yes' "$MAC:$DEST/gui/mac/build/shots/" "$OUT/"
    ls "$OUT" ;;
esac
