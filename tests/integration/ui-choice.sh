# shellcheck shell=bash
# Group integration/ui-choice (terminal UI plan, Stage 2; ARCH-03, WF-DNS-003).
# Which UI an install picks, records and publishes: the window on a machine
# with a desktop, the terminal UI on one without, or what the owner said with
# `--ui` (NICE_DNS_UI). The real entrypoints and the real `nice-dns` command
# run in the installer fixture; nothing touches the host.
#
# Sourced by tests/run.sh (assert_* helpers; NICE_DNS_ROOT, CASE_DIR).

. "$NICE_DNS_ROOT/tests/fixtures/install-fakes.sh"

# ui_row <key>: that row of the current generation's record.
ui_row() { ip_row "$(ip_manifest "$(ip_gen_current)")" "$1"; }
# ui_status <key>: the `install` row <key> of the installed command's status.
ui_status() {
  ip_run "$IP_HOME/.local/bin/nice-dns" status --tsv
  printf '%s\n' "$IP_OUT" | awk -F '\t' -v k="$1" '$1 == "install" && $2 == k { print $3 }'
}
# ui_install <NICE_DNS_UI> [entrypoint]
ui_install() {
  IP_UI="$1" ip_install "${2:-install-deb}" haproxy
  assert_rc 0 "$IP_RC" "the install with '$1': $IP_OUT"
}
# ui_headless: this world has no desktop session.
ui_headless() { rm -rf "${IP_SHARE:?}"; }

# ─────────────────────────── Task 2.2: detect, choose, record ───────────────

t_a_session_file_is_a_desktop() {
  dt_world install-deb resolved
  ui_install ""
  assert_eq auto "$(ui_row ui)" "nothing was chosen"
  assert_match 'UI: the window \(this machine has a desktop\)' "$IP_OUT" "a session file: the window"
  dt_world install-deb resolved
  rm -rf "$IP_SHARE/xsessions"; mkdir -p "$IP_SHARE/wayland-sessions"; : >"$IP_SHARE/wayland-sessions/w.desktop"
  ui_install ""
  assert_match 'UI: the window' "$IP_OUT" "a Wayland session counts too"
  # Directories with no session file, as a server package may leave them.
  dt_world install-deb resolved
  ui_headless; mkdir -p "$IP_SHARE/xsessions" "$IP_SHARE/wayland-sessions"; : >"$IP_SHARE/xsessions/README"
  ui_install ""
  assert_eq auto "$(ui_row ui)" "still nothing chosen"
  assert_match 'UI: the terminal UI \(this machine has no desktop\)' "$IP_OUT" "no session file: the terminal UI"
}

t_a_choice_wins_over_the_detection_and_is_recorded() {
  local d c want
  for d in desktop headless; do
    for c in window terminal none; do
      dt_world install-deb resolved
      [ "$d" = desktop ] || ui_headless
      ui_install "$c"
      assert_eq "$c" "$(ui_row ui)" "$d: '$c' is recorded"
      case "$c" in window) want='the window' ;; terminal) want='the terminal UI' ;; none) want=none ;; esac
      assert_match "UI: $want \\(chosen with --ui $c\\)" "$IP_OUT" "$d: '$c' is what is installed"
    done
  done
}

t_an_explicit_choice_is_kept_until_auto() {
  local step
  dt_world install-deb resolved
  ui_install terminal
  for step in "switch proxy socat" "switch pihole hardened" "reinstall --local" "reinstall --local --standard"; do
    # shellcheck disable=SC2086  # each step is a word list
    ip_run "$IP_HOME/.local/bin/nice-dns" $step
    assert_rc 0 "$IP_RC" "$step: $IP_OUT"
    assert_eq terminal "$(ui_row ui)" "'$step' keeps the choice"
    assert_match 'UI: the terminal UI \(chosen with --ui terminal\)' "$IP_OUT" "'$step' installs by it"
  done
  # The README's curl line again, with nothing said about the UI.
  ui_install ""
  assert_eq terminal "$(ui_row ui)" "a repeated install keeps it"
  ip_run "$IP_HOME/.local/bin/nice-dns" reinstall --local --ui auto
  assert_rc 0 "$IP_RC" "--ui auto: $IP_OUT"
  assert_eq auto "$(ui_row ui)" "auto goes back to detecting"
  assert_match 'UI: the window \(this machine has a desktop\)' "$IP_OUT" "and detects"
}

t_a_failed_install_leaves_the_recorded_choice() {
  dt_world install-deb resolved
  ui_install terminal
  : >"$FAKE/selfcheck_fail"
  IP_UI=none ip_install install-deb haproxy
  assert_nonzero "$IP_RC" "the install fails: $IP_OUT"
  rm -f "$FAKE/selfcheck_fail"
  assert_eq terminal "$(ui_row ui)" "the record is the one of the stack that runs"
}

t_a_record_from_before_means_auto() {
  local m
  dt_world install-deb resolved
  ui_install terminal
  m="$(ip_manifest "$(ip_gen_current)")"
  grep -v '^ui' "$m" >"$m.new" && mv "$m.new" "$m"
  assert_eq "" "$(ui_status ui)" "status says nothing it does not know"
  ip_run "$IP_HOME/.local/bin/nice-dns" reinstall --local
  assert_rc 0 "$IP_RC" "a reinstall over an old record: $IP_OUT"
  assert_eq auto "$(ui_row ui)" "it means auto"
}

t_another_word_changes_nothing() {
  local v
  dt_world install-deb resolved
  for v in screen "window terminal" WINDOW; do
    IP_UI="$v" ip_install install-deb haproxy
    assert_rc 2 "$IP_RC" "NICE_DNS_UI='$v' is refused: $IP_OUT"
    assert_match "NICE_DNS_UI takes auto, window, terminal or none" "$IP_OUT" "'$v': says what it takes"
    ip_assert_untouched "'$v'"
    assert_no_path "$IP_STATE" "'$v': no record"
  done
}

t_macos_has_only_the_window() {
  local v
  dt_world install-mac fresh
  for v in terminal none; do
    IP_UI="$v" ip_install install-mac haproxy
    assert_rc 2 "$IP_RC" "macOS refuses '$v': $IP_OUT"
    assert_match "NICE_DNS_UI takes auto or window on macOS" "$IP_OUT" "'$v': says why"
    ip_assert_untouched "macOS '$v'"
  done
  ui_install window install-mac
  assert_eq window "$(ui_row ui)" "macOS records window"
}

# ─────────────────────────── Task 2.3: publish one, remove the other ────────

UI_URL=https://github.com/sureserverman/nice-dns/releases/download/v1.7.0

# ui_world <desktop|headless> [good|dead] [tui sha256]: a tree whose lock pins
# all three assets for this host, and a release that serves them. dead: a
# terminal UI that does not start here.
ui_world() {
  local a t sha
  dt_world install-deb resolved
  [ "$1" = desktop ] || ui_headless
  a="$FAKE/assets" t="$FAKE/gui-src"
  mkdir -p "$a" "$t"
  # shellcheck disable=SC2016  # expanded by the stand-in
  printf '#!/bin/sh\n[ "$1" = --version ] && { echo "nice-dns-gui 0.3.0"; exit 0; }\necho "window $*" >>"$FAKE_LOG"\n' >"$t/nice-dns-gui"
  chmod 755 "$t/nice-dns-gui"
  cp "$NICE_DNS_ROOT/gui/share/nice-dns.desktop" "$NICE_DNS_ROOT/gui/share/icons/nice-dns-256.png" "$t/"
  (cd "$t" && tar -czf "$a/nice-dns-gui-linux-amd64.tar.gz" -- *)
  ip_fake_helper "$a/nice-dns-helper-linux-amd64"
  if [ "${2:-good}" = dead ]; then
    printf '#!/bin/sh\necho "cannot execute here" >&2\nexit 126\n' >"$a/nice-dns-tui-linux-amd64"
  else
    # shellcheck disable=SC2016
    printf '#!/bin/sh\n[ "$1" = --version ] && { echo "nice-dns-tui 0.1.0"; exit 0; }\necho "terminal $*" >>"$FAKE_LOG"\n' >"$a/nice-dns-tui-linux-amd64"
  fi
  sha="${3:-$(sha256sum "$a/nice-dns-tui-linux-amd64" | cut -d' ' -f1)}"
  { printf 'schema\tnice-dns-assets-lock/1\nrelease\tv1.7.0\n'
    printf 'asset\thelper\tlinux\tamd64\t%s/nice-dns-helper-linux-amd64\t%s\n' "$UI_URL" "$(sha256sum "$a/nice-dns-helper-linux-amd64" | cut -d' ' -f1)"
    printf 'asset\tgui\tlinux\tamd64\t%s/nice-dns-gui-linux-amd64.tar.gz\t%s\n' "$UI_URL" "$(sha256sum "$a/nice-dns-gui-linux-amd64.tar.gz" | cut -d' ' -f1)"
    printf 'asset\ttui\tlinux\tamd64\t%s/nice-dns-tui-linux-amd64\t%s\n' "$UI_URL" "$sha"
  } >"$IP_TREE/release/assets.lock"
}

# ui_fetched: the assets this install downloaded.
ui_fetched() { sed -n 's#^curl .*/download/v1\.7\.0/nice-dns-\([a-z]*\)-linux.*#\1#p' "$FAKE_LOG" | sort | tr '\n' ' '; }

# ui_there <label> <window|terminal|none>: that UI and nothing of the other;
# the helper only with the window.
ui_there() {
  local f have=""
  for f in "$IP_HOME/.local/bin/nice-dns-gui" "$IP_HOME/.local/share/nice-dns/gui" "$IP_HOME/.local/share/applications/nice-dns.desktop" \
           "$IP_HOME/.local/share/icons/hicolor/256x256/apps/nice-dns.png" "$FAKE_ROOT/usr/libexec/nice-dns-helper" \
           "$FAKE_ROOT/usr/libexec/nice-dns/root-ops" "$FAKE_ROOT/usr/share/polkit-1/actions/org.nice-dns.policy" "$IP_HOME/.local/bin/nice-dns-tui"; do
    [ ! -e "$f" ] || have="$have ${f##*/}"
  done
  case "$2" in
    window) assert_eq " nice-dns-gui gui nice-dns.desktop nice-dns.png nice-dns-helper root-ops org.nice-dns.policy" "$have" "$1: the window and the helper" ;;
    terminal) assert_eq " nice-dns-tui" "$have" "$1: the terminal UI alone" ;;
    none) assert_eq "" "$have" "$1: no UI" ;;
  esac
}

t_a_headless_install_lands_the_terminal_ui_alone() {
  ui_world headless
  ui_install ""
  assert_eq "tui " "$(ui_fetched)" "only its asset is fetched"
  assert_match "^curl -fsSL ${UI_URL//./\\.}/nice-dns-tui-linux-amd64 -o .+\\.part --proto =https --proto-redir =https --connect-timeout 30 --max-time 600 " "$(cat "$FAKE_LOG")" "https only, bounded"
  ui_there "headless" terminal
  cmp -s "$FAKE/assets/nice-dns-tui-linux-amd64" "$IP_HOME/.local/bin/nice-dns-tui" || fail "it is the asset's program"
  assert_eq "terminal" "$(ui_row ui_installed)" "the record names it"
  assert_eq "absent" "$(ui_row helper)" "and no helper"
  assert_match 'Open it with: [^ ]*nice-dns ui$' "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "the last lines say how to open it"
  assert_not_match 'UI is not installed|GUI|will not work' "$IP_OUT" "nothing is missing"
  assert_eq "" "$(find "$IP_STATE/generations" "$IP_HOME/.local/bin" -name '*nice-dns-tui*' ! -path '*/bin/nice-dns-tui')" "no second copy is kept"
  assert_eq terminal "$(ui_status ui)" "status names it"
  ip_install install-deb uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  ui_there "after the uninstall" none
}

t_a_desktop_install_lands_the_window_and_the_helper() {
  ui_world desktop
  ui_install ""
  assert_eq "gui helper " "$(ui_fetched)" "the terminal UI is not fetched"
  ui_there "desktop" window
  assert_eq window "$(ui_status ui)" "status names it"
}

# A headless host from before this choice holds a window it cannot open and
# a helper. An upgrade leaves neither.
t_an_upgrade_of_a_headless_host_ends_without_window_and_helper() {
  local m
  ui_world desktop
  ui_install ""
  ui_there "before" window
  ui_headless
  m="$(ip_manifest "$(ip_gen_current)")"
  grep -v '^ui' "$m" >"$m.new" && mv "$m.new" "$m"
  : >"$FAKE_LOG"; printf '%040d\n' 7 >"$FAKE/git_head"
  ui_install ""
  assert_eq "tui " "$(ui_fetched)" "only the terminal UI is fetched"
  ui_there "after" terminal
  assert_eq "" "$(grep -E '^pkexec ' "$FAKE_LOG")" "every root step asks through sudo, so it asks once"
  assert_match 'root-ops remove-helper$' "$(grep '^sudo bash' "$FAKE_LOG" | tail -n 1)" "the helper goes last"
  assert_eq "" "$(sed -n '/root-ops remove-helper$/,$p' "$FAKE_LOG" | ip_lines /dev/stdin "$IP_DISRUPTIVE")" "after the stack was confirmed"
}

t_the_owner_can_change_the_ui_both_ways() {
  ui_world desktop
  ui_install terminal; ui_there "terminal on a desktop" terminal
  ui_install window; ui_there "back to the window" window
  : >"$FAKE_LOG"
  ui_install none; ui_there "none" none
  assert_eq "" "$(ui_fetched)" "none fetches nothing"
  assert_eq none "$(ui_status ui)" "status says none"
  ui_install terminal; ui_there "the terminal UI again" terminal
  ui_install none; ui_there "none after the terminal UI" none
}

t_a_wrong_or_missing_download_leaves_the_install_and_the_earlier_ui() {
  ui_world headless good "$(printf '%064d' 0)"
  ui_install ""
  ui_there "a wrong sha256" none
  assert_match "nice-dns-tui download's sha256 is not the one release/assets.lock pins; it was not installed: the terminal UI is not installed; nice-dns reinstall with network adds it" "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "the last lines say why and how to add it"
  assert_eq none "$(ui_status ui)" "status says none"
  assert_eq "" "$(find "$IP_STATE/generations" -name 'nice-dns-tui*')" "the file is not kept"
  ui_world headless
  printf '22\n' >"$FAKE/asset_rcs"
  ui_install ""
  ui_there "a failed download" none
  assert_match 'nice-dns-tui download failed \(curl exit 22\)' "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "a failed download says so"
  ui_world headless dead
  ui_install ""
  ui_there "a program that does not start" none
  assert_match 'nice-dns-tui does not start on this host \(cannot execute here; exit 126\)' "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "and says why"
  ui_world desktop dead
  ui_install window
  ui_install terminal
  ui_there "the earlier window stays until the terminal UI is there" window
  assert_eq window "$(ui_status ui)" "and status names it"
}

t_a_rollback_keeps_the_earlier_window_and_helper() {
  ui_world desktop
  ui_install ""
  : >"$FAKE/never_ready"; printf '%040d\n' 8 >"$FAKE/git_head"
  IP_UI=terminal ip_install install-deb haproxy
  assert_nonzero "$IP_RC" "the install fails: $IP_OUT"
  assert_match 'rolling back' "$IP_OUT" "and rolls back"
  ui_there "after the rollback" window
  assert_eq auto "$(ui_row ui)" "the record is the earlier one"
}

t_a_helper_that_cannot_be_removed_is_named() {
  ui_world desktop
  ui_install window
  printf '^sudo rm -f [^ ]*/usr/libexec/nice-dns-helper \n' >"$FAKE/fail"
  ui_install terminal
  assert_match 'nice-dns-helper could not be removed' "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "the last lines say so"
  assert_eq terminal "$(ui_status ui)" "the terminal UI is there"
  rm -f "$FAKE/fail"
  ui_install ""
  ui_there "the next install removes it" terminal
}

# ─────────────────────────── Task 2.4: `nice-dns ui` ────────────────────────

# ui_open [-t] [NAME=value]...: the installed command's `ui`, on a terminal
# with -t. IP_OUT, IP_RC; the stand-ins log that they ran.
ui_open() {
  local tty=0 c
  [ "${1:-}" != -t ] || { tty=1; shift; }
  c="$(printf '%q ' env -i HOME="$IP_HOME" PATH="$IP_BIN" TMPDIR="$IP_W/tmp" XDG_STATE_HOME="$IP_HOME/.local/state" \
    FAKE="$FAKE" FAKE_LOG="$FAKE_LOG" FAKE_UNAME="$IP_UNAME" FAKE_ARCH="$IP_ARCH" "$@" bash "$IP_HOME/.local/bin/nice-dns" ui)"
  : >"$FAKE_LOG"
  if [ "$tty" = 1 ]; then IP_OUT="$(script -qec "$c" /dev/null </dev/null 2>&1)"; else IP_OUT="$(bash -c "$c" </dev/null 2>&1)"; fi
  IP_RC=$?
}
ui_ran() { grep -E '^(window|terminal) ' "$FAKE_LOG"; }

t_ui_opens_the_one_that_is_installed() {
  ui_world desktop
  ui_install ""
  ui_open DISPLAY=:0
  assert_rc 0 "$IP_RC" "the window with an X display: $IP_OUT"
  assert_eq "window " "$(ui_ran)" "it is the window"
  ui_open WAYLAND_DISPLAY=wayland-0
  assert_eq "window " "$(ui_ran)" "a Wayland display does too"
  ui_open -t
  assert_rc 1 "$IP_RC" "a window needs a display: $IP_OUT"
  assert_match 'nice-dns reinstall --ui terminal' "$IP_OUT" "it names the way to a terminal UI"
  assert_eq "" "$(ui_ran)" "and starts nothing"
  ui_install terminal
  ui_open -t
  assert_rc 0 "$IP_RC" "the terminal UI on a terminal: $IP_OUT"
  assert_eq "terminal " "$(ui_ran)" "it is the terminal UI"
  ui_open DISPLAY=:0
  assert_rc 1 "$IP_RC" "it needs a terminal: $IP_OUT"
  assert_match 'needs a terminal' "$IP_OUT" "and says so"
}

t_ui_with_none_installed_says_how_to_add_one() {
  ui_world desktop
  ui_install none
  ui_open -t DISPLAY=:0
  assert_rc 1 "$IP_RC" "no UI: $IP_OUT"
  assert_match 'nice-dns reinstall --ui' "$IP_OUT" "says how to add one"
  # A program that was deleted by hand is not there either.
  ui_install terminal
  rm -f "$IP_HOME/.local/bin/nice-dns-tui"
  ui_open -t
  assert_rc 1 "$IP_RC" "a deleted program: $IP_OUT"
  assert_match 'nice-dns reinstall --ui' "$IP_OUT" "says how to add it"
  ip_run "$IP_HOME/.local/bin/nice-dns" ui extra
  assert_rc 2 "$IP_RC" "ui takes nothing"
  ip_run "$IP_TREE/nice-dns" uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  ip_run "$IP_TREE/nice-dns" ui
  assert_rc 1 "$IP_RC" "nothing installed: $IP_OUT"
  assert_match 'nice-dns is not installed' "$IP_OUT" "says so"
}

t_ui_on_macos_opens_the_app() {
  dt_world install-mac fresh
  ui_install "" install-mac
  printf '#!/bin/sh\necho "open $*" >>"$FAKE_LOG"\n' >"$IP_BIN/open"; chmod 755 "$IP_BIN/open"
  ui_open
  assert_rc 1 "$IP_RC" "no app: $IP_OUT"
  assert_match 'nice-dns reinstall' "$IP_OUT" "says how to add it"
  mkdir -p "$IP_HOME/Applications/nice-dns.app"
  ui_open
  assert_rc 0 "$IP_RC" "the app: $IP_OUT"
  assert_eq "open $IP_HOME/Applications/nice-dns.app" "$(grep '^open ' "$FAKE_LOG")" "it is opened"
}
