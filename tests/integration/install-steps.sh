# shellcheck shell=bash
# Group integration/install-steps (WF-DNS-003; docs/cli-contract.md, "The
# installer's step lines").
#
# Sourced by tests/run.sh (assert_* helpers; NICE_DNS_ROOT, CASE_DIR). Whole
# installs in the installer world (tests/fixtures/install-fakes.sh): each step
# is named on stdout once, when it starts, and a failure is followed by the
# rollback's line and by no later step.

. "$NICE_DNS_ROOT/tests/fixtures/install-fakes.sh"

IS_1='▸ Step 1/4 prepare: Prepare the new images'
IS_2='▸ Step 2/4 replace: Replace the running stack'
IS_3='▸ Step 3/4 connect: Wait for Tor to connect'
IS_4='▸ Step 4/4 confirm: Confirm that DNS answers'
IS_BACK='▸ Step rollback: Put the earlier stack back'

is_world() { dt_world "$(dt_ep_of "$1")" "$(dt_fresh_state "$(dt_ep_of "$1")")"; }   # <platform>
is_lines() { printf '%s\n' "$1" | grep '^▸ Step ' || true; }
is_expect() { printf '%s\n' "$@"; }

# is_stdout_install <platform> <last|-> [both]: an install whose stderr is kept
# apart, in $FAKE/stderr, or with `both` read together with its stdout. With a
# <last> pattern the reader goes away after the first line that matches it.
# IP_RC is the installer's.
is_stdout_install() {
  # shellcheck disable=SC2016  # expanded by the wrapper
  local plat="$1" last="$2" err='"$FAKE/stderr"'
  [ "${3:-}" != both ] || err='&1'
  # shellcheck disable=SC2016  # expanded by the wrapper
  printf '%s\n' '{ bash "$1" 2>'"$err"'; echo $? >"$FAKE/rc"; } |' \
    '  while IFS= read -r l; do printf "%s\n" "$l"; case "$l" in $2) exit 0 ;; esac; done' >"$FAKE/wrapper.sh"
  ip_run "$FAKE/wrapper.sh" "$IP_TREE/$(dt_ep_of "$plat").sh" "$last"
  IP_RC="$(cat "$FAKE/rc")"
}

# is_before <first> <second> <what>: the first line that starts with <first>
# comes before the first one with <second>, in IP_OUT.
is_before() {
  local a b
  a="$(printf '%s\n' "$IP_OUT" | grep -nF -- "$1" | head -n 1 | cut -d: -f1)"
  b="$(printf '%s\n' "$IP_OUT" | grep -nF -- "$2" | head -n 1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || fail "$3: '$1' (line ${a:-none}) is not before '$2' (line ${b:-none}):
$IP_OUT"
}

t_an_install_names_each_step_once_and_in_order() {
  local plat
  assert_eq "$(is_expect "$IS_1" "$IS_2" "$IS_3" "$IS_4" "$IS_BACK")" \
    "$(is_lines "$(cat "$NICE_DNS_ROOT/gui/share/fixtures/install-steps.txt")")" "the sample the UIs are tested with holds these lines"
  dt_select_platforms
  for plat in $DT_PLATS; do
    (
      is_world "$plat"
      is_stdout_install "$plat" -
      assert_rc 0 "$IP_RC" "$plat: $(cat "$FAKE/stderr")"
      assert_eq "$(is_expect "$IS_1" "$IS_2" "$IS_3" "$IS_4")" "$(is_lines "$IP_OUT")" "$plat: the four steps, on stdout"
      # Each line comes when its step starts, not before or after its work.
      is_before "$IS_1" '▸ Preparing generation' "$plat"
      is_before '▸ Preparing generation' "$IS_2" "$plat"
      is_before "$IS_3" 'Waiting for the DNS chain to come up' "$plat"
      is_before 'Chain is resolving' "$IS_4" "$plat"
      is_before "$IS_4" 'The controller is installed and passes its self-check' "$plat"
      # What the readers of these lines are tested with (gui/share/fixtures).
      printf '%s\n' "$IP_OUT" >"$ARTIFACT_DIR/install-steps-$plat.txt"
    ) || exit 1
  done
}

# is_failed <platform> <fault file> <what> <expected steps...>: a reinstall over a running
# stack that fails with the fault; the steps are the expected ones.
is_failed() {
  local plat="$1" fault="$2" what="$3"
  shift 3
  printf '%s\n' "$(printf '%s' "$fault" | od -An -tx1 | tr -d ' \n' | cut -c1-12)aaaaaaaaaaaaaaaaaaaaaaaaaaaa" >"$FAKE/git_head"
  : >"$FAKE/$fault"
  is_stdout_install "$plat" -
  rm -f "${FAKE:?}/$fault"
  assert_nonzero "$IP_RC" "$plat: $what fails the install"
  assert_eq "$(is_expect "$@")" "$(is_lines "$IP_OUT")" "$plat: the steps when $what"
}

t_a_failure_ends_the_steps_where_it_happened() {
  local plat
  dt_select_platforms
  for plat in $DT_PLATS; do
    (
      is_world "$plat"
      ip_install "$(dt_ep_of "$plat")"
      assert_rc 0 "$IP_RC" "$plat: first install: $IP_OUT"
      # Nothing was replaced yet, so there is nothing to put back.
      is_failed "$plat" pull_manifest_unknown "an image cannot be fetched" "$IS_1"
      assert_not_match 'rolling back' "$(cat "$FAKE/stderr")" "$plat: no rollback before the stack is touched"
      is_failed "$plat" never_ready "Tor does not connect" "$IS_1" "$IS_2" "$IS_3" "$IS_BACK"
      assert_match 'Rolled back to the previous deployment' "$(cat "$FAKE/stderr")" "$plat: then the error, as before"
      is_failed "$plat" selfcheck_fail "the controller fails its check" "$IS_1" "$IS_2" "$IS_3" "$IS_4" "$IS_BACK"
    ) || exit 1
  done
}

# A write to a pipe nobody reads ends a shell, in its EXIT trap too, and
# leaves status 0 there. The reader leaves while the installer waits for Tor:
# Tor then answers, so that the next write is the installer's own (ready), or
# does not, so that it is the rollback's (never_ready).
t_a_reader_that_left_does_not_stop_the_rollback() {
  local plat before how
  dt_select_platforms
  for plat in $DT_PLATS; do
    for how in "ready -" "ready both" "never_ready -" "never_ready both"; do (
      is_world "$plat"
      ip_install "$(dt_ep_of "$plat")"
      assert_rc 0 "$IP_RC" "$plat: first install: $IP_OUT"
      before="$(dt_deploy_state)"
      printf 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\n' >"$FAKE/git_head"
      : >"$FAKE/${how% *}"
      is_stdout_install "$plat" 'Waiting for the DNS chain*' "${how#* }"
      rm -f "${FAKE:?}/${how% *}"
      assert_nonzero "$IP_RC" "$plat, $how: the install fails"
      assert_not_match 'Step rollback' "$IP_OUT" "$plat, $how: the reader was gone by then"
      case "$how" in *-) assert_match 'Rolled back to the previous deployment' "$(cat "$FAKE/stderr")" "$plat, $how: the rollback ran to its end" ;; esac
      assert_eq "$before" "$(dt_deploy_state)" "$plat, $how: the earlier stack is back"
    ) || exit 1; done
  done
}
