# shellcheck shell=bash
# Group live/ui-headless (2026-12-31 terminal UI plan, Task 3.1). Run by
# `tests/run.sh live ui-headless --live --targets FILE --platforms linux`, with
# a FILE that lists one Linux machine without a desktop whose sudo asks for a
# password (tests/live/targets-userver.env). It proves that the owner of a
# server gets the terminal UI and can run nice-dns from it over ssh:
#
#   uh_before     snapshot; no session file, no GTK package, no nice-dns
#   uh_install    nice-dns install from a clone of HEAD, in a real terminal,
#                 sudo's prompt answered: the terminal UI is the lock's, and no
#                 window, launcher, icon or helper is there; DNS answers
#   uh_restart    `nice-dns ui` in an 80x24 tmux pane over ssh; the restart
#                 chosen in it restarts the proxy; DNS answers
#   uh_reinstall  the reinstall chosen in it, sudo's prompt answered in it: a
#                 new generation; DNS answers
#   uh_cut        the same, and the ssh client is killed in step 3: the
#                 reinstall still ends with a new generation, DNS answers, and
#                 no nice-dns-tui is left running
#   uh_choice     reinstall --local --ui none takes the terminal UI away;
#                 --ui auto brings it back
#   uh_uninstall  uninstall: the program is gone; host DNS given back
#   uh_final      nice-dns install again
#
# The panes are tmux's on this machine, on a socket of their own. sudo's
# password is read from NICE_DNS_UH_PW_FILE (default
# ~/.config/nice-dns-tests/userver.pw) and pasted into the pane; it is in no
# argument, log or receipt. NICE_DNS_UH_RESUME=<run dir of ui-headless/ALIAS>
# keeps the steps that run passed, for a rerun of the others at one commit.
#
# Evidence: $ARTIFACT_DIR/ui-headless/<alias>/. The panes stay in pane-*.log,
# private to the run; only *.tsv and screen-status.txt go into the receipt.
#
# Limits (in the receipt): the keys are sent by tmux, not by a person; the cut
# kills the ssh client, so the server sees the connection close.

uh_plan() {
  cat <<'EOF'
uh_before     snapshot; the machine has no session file, no GTK package and no nice-dns
uh_install    nice-dns install in a terminal, sudo answered: the terminal UI is the lock's; no window, launcher, icon or helper; DNS answers
uh_restart    nice-dns ui in an 80x24 pane over ssh; restart from it; the proxy restarted; DNS answers
uh_reinstall  reinstall from it, sudo answered in it; a new generation; DNS answers
uh_cut        reinstall from it, the ssh client killed in step 3; a new generation; DNS answers; no program left running
uh_choice     reinstall --local --ui none removes the terminal UI; --ui auto brings it back
uh_uninstall  nice-dns uninstall removes the program; host DNS given back
uh_final      nice-dns install again: the terminal UI and the stack are back
uh_privacy    no bridge material, session, hash or password in the evidence
uh_receipt    assemble and verify the ui-headless receipt
EOF
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${1:-}" = --dry-run ]; then
    echo "dry run: no target is touched"
    uh_plan
    here="$(cd "$(dirname "$0")" && pwd)"
    ops="$(sed -n "s/^OPS='\(.*\)'$/\1/p" "$here/target.sh")"
    for o in snapshot lifecycle-report config gui-report ui-source ui-session; do
      case " $ops " in *" $o "*) ;; *) echo "dry run: target.sh has no operation $o" >&2; exit 1 ;; esac
    done
    for m in ui install uninstall reinstall-none reinstall-auto; do
      grep -q "ui-session needs --mode .*$m" "$here/target.sh" || { echo "dry run: ui-session has no mode $m" >&2; exit 1; }
    done
    grep -qx "live	ui-headless	tests/live/ui-headless.sh	live" "$here/../manifests/groups.tsv" || { echo "dry run: the group is not registered" >&2; exit 1; }
    [ -f "$here/../manifests/ui-headless.tsv" ] || { echo "dry run: no receipt manifest" >&2; exit 1; }
    grep -q "^RECEIPTS=.* ui-headless" "$here/../reports/verify.sh" || { echo "dry run: verify.sh does not know the receipt" >&2; exit 1; }
    command -v tmux >/dev/null || { echo "dry run: tmux is missing" >&2; exit 1; }
    echo "dry run: the operations, modes, group and manifest are in place"
    awk -F '\t' '$1 == "asset" && $2 == "tui" && $3 == "linux" { n++ } END { exit !(n >= 1) }' "$here/../../release/assets.lock" \
      || echo "dry run: release/assets.lock pins no terminal UI yet; the live run needs it"
    exit 0
  fi
  echo "usage: ui-headless.sh --dry-run (the run itself: tests/run.sh live ui-headless)" >&2
  exit 2
fi

# shellcheck disable=SC1091 # the group runner gives NICE_DNS_ROOT
. "$NICE_DNS_ROOT/tests/live/install-lifecycle.sh"
unset -f t_1_before t_2_upgrade_from_legacy t_3_state_survives t_4_uninstall_restores t_5_final_install t_6_evidence_is_private

UH_SIBS="${NICE_DNS_SIBLINGS_DIR:-$(dirname "$NICE_DNS_ROOT")}"
UH_STEPS='uh_install uh_restart uh_reinstall uh_cut uh_choice uh_uninstall uh_final'
UH_PW="${NICE_DNS_UH_PW_FILE:-$HOME/.config/nice-dns-tests/userver.pw}"
# shellcheck disable=SC2034 # read by il_each
IL_FIRST_STEPS=uh_before

il_dir() { printf '%s\n' "$ARTIFACT_DIR/ui-headless/$1"; }
uh_kv() { awk -F '\t' -v k="$2" '$1 == k { print $2; exit }' "$1"; }
uh_kept() { grep -qx "$2" "$(il_dir "$1")/kept.tsv" 2>/dev/null && echo "$2 passed in the run named by NICE_DNS_UH_RESUME; not repeated"; }
uh_require() { grep -qx "$2" "$(il_dir "$1")/passed.tsv" 2>/dev/null || fail "$2 did not pass on $1; this step does not run"; }

# ─────────────────────────── the pane ────────────────────────────────────────

uh_tmux() { tmux -L "nd-uh-$RUN_ID" -f /dev/null "$@"; }
uh_text() { uh_tmux capture-pane -p -t uh; }
# uh_open <alias> <mode>: the target's terminal in an 80x24 pane.
uh_open() {
  UH_LOG="$(il_dir "$1")/pane-$2.log" UH_RC="$(il_dir "$1")/pane.rc"
  rm -f "$UH_RC"
  uh_tmux kill-server 2>/dev/null
  trap 'uh_tmux kill-server 2>/dev/null' EXIT
  uh_tmux new-session -d -s uh -x 80 -y 24 "sleep 86400" \; set -g remain-on-exit on \; set -g history-limit 50000 || fail "tmux"
  uh_tmux respawn-pane -k -t uh -e "ARTIFACT_DIR=$ARTIFACT_DIR" -e "RUN_ID=$RUN_ID" \
    "bash '$IL_TG' ui-session '$1' --targets '$NICE_DNS_OPT_TARGETS' --mode '$2'; echo \$? >'$UH_RC'" || fail "tmux respawn-pane"
}
# The pane writes the session's exit itself: tmux says a pane is dead before
# it knows its status (rehearsal, 2026-12-31).
uh_dead() { [ -s "$UH_RC" ]; }
# uh_ssh_pid <pid>: the ssh client below it (the pane's shell, target.sh, ssh).
uh_ssh_pid() { local c; pgrep -P "$1" -x ssh || for c in $(pgrep -P "$1"); do uh_ssh_pid "$c"; done; }
uh_fail() { uh_tmux capture-pane -p -S - -t uh >"$UH_LOG" 2>/dev/null; fail "$1; the pane says: $(uh_text | grep -v '^ *$' | tail -n 6)"; }
# uh_wait <ERE> <seconds> <what>: until the pane shows it.
uh_wait() {
  local end=$((SECONDS + $2))
  while ! uh_text | grep -Eq "$1"; do
    [ "$SECONDS" -lt "$end" ] || uh_fail "no $3 within $2 s"
    ! uh_dead || uh_text | grep -Eq "$1" || uh_fail "the session ended before $3"
    sleep 1
  done
}
uh_key() { uh_tmux send-keys -t uh "$@"; sleep 0.4; }
# uh_sudo: sudo's question is up; the password goes in as typed text.
uh_sudo() {
  [ -s "$UH_PW" ] || fail "no password file $UH_PW"
  uh_wait 'password for' "${1:-120}" "sudo question"
  uh_tmux load-buffer -b uhpw "$UH_PW" && uh_tmux paste-buffer -d -b uhpw -t uh || fail "could not answer sudo"
  uh_key Enter
}
# uh_command <alias> <mode>: a command in the pane to its end, sudo answered.
uh_command() {
  local end rc
  uh_open "$1" "$2"
  uh_sudo
  end=$((SECONDS + 1800))
  while ! uh_dead; do [ "$SECONDS" -lt "$end" ] || uh_fail "$2 did not end within 1800 s"; sleep 2; done
  rc="$(cat "$UH_RC")"
  uh_tmux capture-pane -p -S - -t uh >"$UH_LOG"
  uh_tmux kill-server
  assert_eq 0 "$rc" "$2 exits 0: $(grep -v '^ *$' "$UH_LOG" | tail -n 8)"
}
# uh_choose <row name>: down the settings to the row of that name, then enter.
uh_choose() {
  local n=0
  uh_wait '^nice-dns' 60 "first screen"
  uh_wait '^. DNS is|^Checks' 60 "status"
  uh_key s
  uh_wait '^Settings' 10 "settings screen"
  while ! uh_text | grep -Eq "^ › +$1( |\$)"; do
    n=$((n + 1)); [ "$n" -le 20 ] || uh_fail "no row '$1' in the settings"
    uh_key Down
  done
  uh_key Enter
}
# uh_ended <seconds>: the action in the UI has ended.
uh_ended() { uh_wait '^esc back|esc back   q quit' "$1" "end of the action"; }
# uh_finished <screen file> <action>: the UI says it finished, exit 0.
uh_finished() {
  grep -qx "✓ $2: finished" "$1" && grep -q '^  finished (exit 0)' "$1" \
    || fail "the UI does not say '$2: finished'; it says: $(grep -v '^ *$' "$1" | head -n 6)"
}

uh_report() {
  il_report "$1" "$2" || fail "lifecycle-report $1: $(tail -n 5 "$(il_dir "$1")/ops.log")"
  il_t "$1" gui-report >"$(il_dir "$1")/ui-$2.tsv" 2>>"$(il_dir "$1")/ops.log" || fail "gui-report $1"
}
uh_gen() { il_val "$(il_dir "$1")/$2.tsv" generation current; }
uh_started() {
  il_t "$1" config >"$(il_dir "$1")/config-$2.tsv" 2>>"$(il_dir "$1")/ops.log" || fail "config"
  awk -F '\t' -v c="tor-$(il_cell "$1" proxy)" '$1 == "started" && $2 == c { print $3; exit }' "$(il_dir "$1")/config-$2.tsv"
}
# uh_assert_terminal <alias> <label>: the terminal UI alone, and the stack.
uh_assert_terminal() {
  local r k
  uh_report "$1" "$2"
  r="$(il_dir "$1")/ui-$2.tsv"
  il_check_deployed linux "$(il_dir "$1")/$2.tsv" "$(il_cell "$1" proxy)"
  assert_eq terminal "$(uh_kv "$r" ui)" "$2: status says the terminal UI is installed"
  assert_eq present "$(uh_kv "$r" tui_bin)" "$2: nice-dns-tui is there"
  awk -F '\t' -v s="$(uh_kv "$r" tui_sha256)" '$1 == "asset" && $2 == "tui" && $3 == "linux" && $6 == s { ok = 1 } END { exit !ok }' "$NICE_DNS_ROOT/release/assets.lock" \
    || fail "$2: the installed program is not one release/assets.lock pins"
  assert_match '^nice-dns-tui [0-9]' "$(uh_kv "$r" tui_version)" "$2: it answers --version"
  assert_eq 0 "$(uh_kv "$r" tui_check_exit)" "$2: --check exits 0: $(uh_kv "$r" tui_check)"
  for k in gui_bin gui_desktop gui_icon gui_dir helper; do assert_eq absent "$(uh_kv "$r" "$k")" "$2: $k"; done
  assert_eq 0 "$(uh_kv "$r" gtk_packages)" "$2: no GTK package was pulled in"
}
# uh_evidence <alias> <label> <file> [row...]: the report's rows and result.
uh_evidence() {
  local d l="$2" f="$3"
  d="$(il_dir "$1")"; shift 3
  { grep -v '^tui_check	' "$d/ui-$l.tsv"; [ $# -eq 0 ] || printf '%s\n' "$@"
    printf 'resolves\t%s\nresult\tpass\n' "$(il_val "$d/$l.tsv" resolution resolves)"; } >"$d/$f"
}

# ─────────────────────────── steps ───────────────────────────────────────────

uh_before() {
  local plat="$1" a="$2" d r s
  d="$(il_dir "$a")"
  [ "$plat" = linux ] || fail "ui-headless runs on Linux only"
  assert_eq "" "$(GIT_OPTIONAL_LOCKS=0 git -C "$NICE_DNS_ROOT" status --porcelain --untracked-files=no)" "the checkout is committed"
  if [ -n "${NICE_DNS_UH_RESUME:-}" ]; then
    r="$NICE_DNS_UH_RESUME"
    [ -f "$r/cell.tsv" ] && [ "$(uh_kv "$r/cell.tsv" source_sha)" = "$(il_sha)" ] || fail "NICE_DNS_UH_RESUME: $r is not a run of this commit"
    cp "$r"/*.tsv "$d/" && { [ ! -f "$r/screen-status.txt" ] || cp "$r/screen-status.txt" "$d/"; } || fail "cannot copy $r"
    grep -vx uh_before "$r/passed.tsv" >"$d/kept.tsv"; cp "$d/kept.tsv" "$d/passed.tsv"
    printf 'resumed\t%s\n' "$(basename "$(dirname "$(dirname "$r")")")" >>"$d/cell.tsv"
  fi
  il_t "$a" snapshot >>"$d/ops.log" 2>&1 || fail "could not reach $a: $(tail -n 2 "$d/ops.log")"
  [ ! -s "$d/kept.tsv" ] || return 0
  uh_report "$a" before
  r="$d/ui-before.tsv"
  assert_eq 0 "$(uh_kv "$r" session_files)" "$a has no desktop session file"
  assert_eq 0 "$(uh_kv "$r" gtk_packages)" "and no GTK package"
  s="$(uh_gen "$a" before)"
  assert_eq none "$s" "and no nice-dns yet"
  printf 'cell\tlinux/haproxy/standard\nproxy\thaproxy\nsource_sha\t%s\nadapter\t%s\ntarget\t%s\n' "$(il_sha)" \
    "$([ -n "${NICE_DNS_TARGET_ADAPTER:-}" ] && echo fake || echo real)" "$a" >"$d/cell.tsv"
}

uh_install_step() {
  local a="$1" label="$2"
  il_t "$a" ui-source --source-sha "$(il_cell "$a" source_sha)" >>"$(il_dir "$a")/ops.log" 2>&1 || fail "ui-source: $(tail -n 3 "$(il_dir "$a")/ops.log")"
  uh_command "$a" install
  mv "$UH_LOG" "$(il_dir "$a")/pane-$label.log"
  assert_eq 1 "$(grep -c 'password for' "$(il_dir "$a")/pane-$label.log")" "$label: sudo asked once"
  uh_assert_terminal "$a" "$label"
  uh_evidence "$a" "$label" "uh-$label.tsv" "sudo_asked	1"
}
uh_install() { uh_kept "$2" uh_install || uh_install_step "$2" install; }

uh_restart() {
  local a="$2" d s0 s1
  uh_kept "$a" uh_restart && return 0
  uh_require "$a" uh_install
  d="$(il_dir "$a")"
  s0="$(uh_started "$a" before-restart)"; assert_ne "" "$s0" "the proxy's start time"
  uh_open "$a" ui
  uh_wait '^Checks' 60 "status screen"
  uh_text >"$d/screen-status.txt"
  uh_choose 'Restart the stack'
  uh_ended 600
  uh_text >"$d/screen-restart.log"
  uh_finished "$d/screen-restart.log" 'Restart the stack'
  uh_key Escape; uh_key Escape; uh_key q
  sleep 2; uh_dead || uh_fail "q did not leave the UI"
  assert_eq 0 "$(cat "$UH_RC")" "the UI exits 0"
  uh_assert_terminal "$a" restart
  s1="$(uh_started "$a" after-restart)"; assert_ne "" "$s1" "the proxy's start time after the restart"
  assert_ne "$s0" "$s1" "the proxy restarted"
  uh_evidence "$a" restart uh-restart.tsv "proxy_restarted	yes" "ui_exit	0"
}

# uh_ui_reinstall <alias>: `nice-dns ui`, the reinstall row, yes, sudo.
uh_ui_reinstall() {
  uh_open "$1" ui
  uh_choose 'Reinstall the stack'
  uh_wait 'y yes' 10 "question"
  uh_key y
  uh_sudo 300
}

uh_reinstall() {
  local a="$2" d g0 g1
  uh_kept "$a" uh_reinstall && return 0
  uh_require "$a" uh_restart
  d="$(il_dir "$a")"; g0="$(uh_gen "$a" restart)"
  uh_ui_reinstall "$a"
  uh_wait 'Step 1 of 4' 60 "step 1"
  uh_ended 1800
  uh_text >"$d/screen-reinstall.log"
  uh_finished "$d/screen-reinstall.log" 'Reinstall the stack'
  uh_key Escape; uh_key Escape; uh_key q
  uh_assert_terminal "$a" reinstall
  g1="$(uh_gen "$a" reinstall)"; assert_ne "$g0" "$g1" "a new generation"
  uh_evidence "$a" reinstall uh-reinstall.tsv "new_generation	yes"
}

uh_cut() {
  local a="$2" d g0 g1 p end
  uh_kept "$a" uh_cut && return 0
  uh_require "$a" uh_reinstall
  d="$(il_dir "$a")"; g0="$(uh_gen "$a" reinstall)"
  uh_ui_reinstall "$a"
  uh_wait 'Step 3 of 4' 1800 "step 3"
  uh_text >"$d/screen-cut.log"
  p="$(uh_ssh_pid "$(uh_tmux list-panes -t uh -F '#{pane_pid}')")"
  assert_match '^[0-9]+$' "$p" "one ssh client under the pane"
  kill -9 "$p"
  end=$((SECONDS + 900))
  while :; do
    il_report "$a" cut 2>/dev/null
    g1="$(uh_gen "$a" cut)"
    [ "$g1" != "$g0" ] && [ "$g1" != none ] && [ "$(il_val "$d/cut.tsv" resolution resolves)" = yes ] && break
    [ "$SECONDS" -lt "$end" ] || fail "no new generation within 900 s of the cut (still $g1)"
    sleep 10
  done
  # The generation is current before the last steps (the UI's own) end.
  end=$((SECONDS + 120))
  while il_t "$a" gui-report >"$d/ui-cut.tsv" 2>>"$d/ops.log"; [ "$(uh_kv "$d/ui-cut.tsv" tui_running)" != 0 ]; do
    [ "$SECONDS" -lt "$end" ] || fail "a nice-dns-tui still runs two minutes after the reinstall ended"
    sleep 5
  done
  uh_assert_terminal "$a" cut
  # No screen outlives the cut: the program written anew, among an install's
  # last steps, shows that it went on to its end.
  g0="$(uh_kv "$d/ui-reinstall.tsv" tui_written)"; g1="$(uh_kv "$d/ui-cut.tsv" tui_written)"
  assert_match '^[0-9]+$' "$g0" "when the reinstall before the cut wrote the program"
  assert_match '^[0-9]+$' "$g1" "when the reinstall that was cut wrote it"
  [ "$g1" -gt "$g0" ] || fail "the reinstall that was cut did not write nice-dns-tui (still from $g0)"
  uh_evidence "$a" cut uh-cut.tsv "cut_in_step	3" "new_generation	yes" "program_rewritten	yes"
}

uh_choice() {
  local a="$2" d r
  uh_kept "$a" uh_choice && return 0
  uh_require "$a" uh_install
  d="$(il_dir "$a")"
  uh_command "$a" reinstall-none
  uh_report "$a" none
  r="$d/ui-none.tsv"
  assert_eq none "$(uh_kv "$r" ui)" "--ui none: status says so"
  assert_eq absent "$(uh_kv "$r" tui_bin)" "--ui none: the terminal UI is gone"
  assert_eq absent "$(uh_kv "$r" helper)" "--ui none: no helper"
  assert_eq yes "$(il_val "$d/none.tsv" resolution resolves)" "--ui none: DNS answers"
  uh_command "$a" reinstall-auto
  uh_assert_terminal "$a" auto
  uh_evidence "$a" auto uh-choice.tsv "none_tui_bin	absent" "none_ui	none"
}

uh_uninstall() {
  local a="$2" d r
  uh_kept "$a" uh_uninstall && return 0
  uh_require "$a" uh_install
  d="$(il_dir "$a")"
  uh_command "$a" uninstall
  uh_report "$a" uninstall
  il_assert_uninstalled linux "$d/before.tsv" "$d/uninstall.tsv"
  r="$d/ui-uninstall.tsv"
  assert_eq absent "$(uh_kv "$r" tui_bin)" "the terminal UI is gone"
  uh_evidence "$a" uninstall uh-uninstall.tsv
}

uh_final() { uh_kept "$2" uh_final || uh_install_step "$2" final; }

UH_PRIVATE='cert=[A-Za-z0-9+/]{20}|(^|[^0-9A-Fa-f])[0-9A-F]{40}([^0-9A-Fa-f]|$)|PRIVATE KEY|"sid":|pwhash|BRIDGE[0-9]+='
uh_private() {
  assert_eq "" "$(grep -rlE "$UH_PRIVATE" "$1" --include='*.tsv' --include='*.txt' 2>/dev/null)" "$2: no bridge material, session or hash"
  [ ! -s "$UH_PW" ] || assert_eq "" "$(grep -rlF -f "$UH_PW" "$1" 2>/dev/null)" "$2: sudo's password is nowhere"
}

uh_clean() { GIT_OPTIONAL_LOCKS=0 git -C "$1" status --porcelain | grep -v '^?? bridge-eval/bridge-eval$'; }

uh_receipt() {
  local root out r repo cd st d a key=linux-haproxy-standard cell=linux/haproxy/standard gen f id n=0 v s ok
  root="$(dirname "$(dirname "$ARTIFACT_DIR")")"
  out="$root/receipts/ui-headless/$RUN_ID"; r="$out/receipt.tsv"
  assert_no_path "$out" "this run has no ui-headless receipt yet"
  mkdir -p "$out/cells" || fail "cannot create $out"
  {
    printf '# schema\tnice-dns-receipt/1\n'
    printf 'receipt\tui-headless\nrun_id\t%s\ncreated_utc\t%s\n' "$RUN_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    for repo in nice-dns tor-haproxy tor-socat hardened-unbound pi-hole-hardened; do
      if [ "$repo" = nice-dns ]; then cd="$NICE_DNS_ROOT"; else cd="$UH_SIBS/$repo"; fi
      if [ -n "$(uh_clean "$cd")" ]; then st=dirty; else st=clean; fi
      printf 'source\t%s\t%s\t%s\n' "$repo" "$(git -C "$cd" rev-parse HEAD)" "$st"
    done
    for repo in tor-haproxy tor-socat hardened-unbound pi-hole-hardened; do
      printf 'arch\t%s\t%s\t%s\n' "$repo" "$(git -C "$UH_SIBS/$repo" rev-parse HEAD)" \
        "$(git -C "$UH_SIBS/$repo" show HEAD:.github/workflows/main.yml |
          awk '/^ *platform: *$/ { on = 1; next } on && /^ *- *linux\// { sub(/^ *- */, ""); print; next } on { on = 0 }' |
          sort | paste -sd, -)"
    done
    printf 'product\tnice-dns\t%s\n' "$(git -C "$NICE_DNS_ROOT" rev-parse HEAD)"
    printf 'limit\tno-person-typed\t-\tscope=sub-plan-2\ttmux sent the keys and the password; the cut killed the ssh client, so the server saw the connection close\n'
  } >"$r"
  for d in "$ARTIFACT_DIR"/ui-headless/*/; do
    d="${d%/}"; [ -f "$d/cell.tsv" ] || continue
    a="$(uh_kv "$d/cell.tsv" target)"; gen="generation=$(il_val "$d/final.tsv" generation current)"
    mkdir -p "$out/cells/$key"; cp "$d/cell.tsv" "$out/cells/$key/"
    ok=1; for s in $UH_STEPS; do grep -qx "$s" "$d/passed.tsv" 2>/dev/null || ok=0; done
    if [ "$ok" != 1 ]; then printf 'cell\tlinux\thaproxy\tstandard\t%s\t%s\tfailed\n' "$a" "$gen" >>"$r"; continue; fi
    n=$((n + 1))
    printf 'cell\tlinux\thaproxy\tstandard\t%s\t%s\tobserved\n' "$a" "$gen" >>"$r"
    cp "$d/screen-status.txt" "$out/cells/$key/"
    for id in UH-INSTALL:install UH-RESTART:restart UH-REINSTALL:reinstall UH-CUT:cut UH-CHOICE:choice UH-UNINSTALL:uninstall UH-FINAL:final; do
      f="uh-${id#*:}.tsv"
      cp "$d/$f" "$out/cells/$key/$f"
      printf 'scenario\t%s\t%s\tpass\tcells/%s/%s\t%s\t%s\n' "${id%%:*}" "$cell" "$key" "$f" "$(sha256sum "$out/cells/$key/$f" | cut -d' ' -f1)" "$gen" >>"$r"
    done
  done
  assert_match '^[1-9]' "$n" "at least one fully passed cell"
  v="$(bash "$NICE_DNS_ROOT/tests/reports/verify.sh" check "$r" 2>&1)"
  assert_rc 0 "$?" "the ui-headless receipt verifies: $v"
  uh_private "$out" "the receipt"
}

t_01_before() { il_selection; il_each uh_before; }
t_02_install() { il_selection; il_each uh_install; }
t_03_restart() { il_selection; il_each uh_restart; }
t_04_reinstall() { il_selection; il_each uh_reinstall; }
t_05_cut() { il_selection; il_each uh_cut; }
t_06_choice() { il_selection; il_each uh_choice; }
t_07_uninstall() { il_selection; il_each uh_uninstall; }
t_08_final() { il_selection; il_each uh_final; }
t_09_privacy() { il_selection; nd_reports_present "$ARTIFACT_DIR/ui-headless"; uh_private "$ARTIFACT_DIR/ui-headless" "the run"; }
t_10_receipt() { il_selection; uh_receipt; }
