# shellcheck shell=bash
# Group integration/runtime-images (BL-071; WF-DNS-003).
#
# Sourced by tests/run.sh (assert_* helpers; NICE_DNS_ROOT, CASE_DIR). Apple's
# runtime needs two images of its own, the init image and the builder's, and
# a new version names new ones. Whole macOS installs in the installer world
# (tests/fixtures/install-fakes.sh), where a container or a build fails when
# the runtime lacks them: they are there before the stack is stopped, or the
# runtime stays as it is, or the install ends with nothing touched.

. "$NICE_DNS_ROOT/tests/fixtures/install-fakes.sh"

RI_EPS="install-mac install-mac-hardened"
RI_UPGRADE='^HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade --formula container$'
RI_PULL='^container image pull ghcr\.io/apple/'
ri_builder() { echo "ghcr.io/apple/container-builder-shim/builder:0.$1.0"; }   # <runtime version>
ri_vminit() { echo "ghcr.io/apple/containerization/vminit:0.$1.0"; }
ri_drop() { awk -v r="$1" '$1 != r' "$FAKE/images" >"$FAKE/images.t" && mv "$FAKE/images.t" "$FAKE/images"; }   # <image>

# ri_world <entrypoint> [outdated]: an installed Mac on runtime 0.1.0, with
# Homebrew at 0.2.0 when outdated.
ri_world() {
  dt_world "$1" fresh
  dt_installed "$1"
  [ "${2:-}" != outdated ] || printf 'container\n' >"$FAKE/brew_outdated"
}

# ri_pulled_first <image> <what>: it was pulled before anything stopped.
ri_pulled_first() {
  local at first
  at="$(ip_first "$FAKE_LOG" "^container image pull $1\$")"
  first="$(ip_first "$FAKE_LOG" "$IP_DISRUPTIVE")"
  assert_ne "" "$at" "$2: $1 is pulled"
  assert_ne "" "$first" "$2: the install interrupts"
  [ "$at" -lt "$first" ] || fail "$2: $1 is pulled at line $at, after the first disruptive call at line $first"
}

# ri_finished <what>: the install ended well, with nothing left behind.
ri_finished() {
  assert_rc 0 "$IP_RC" "$1: $IP_OUT"
  dt_pinned || fail "$1: host DNS is pinned: $(dt_dns_state)"
  assert_eq "" "$(find "$IP_W/tmp" -name 'nice-dns-container.*')" "$1: the unpacked program is removed"
}

t_an_upgrade_has_its_images_before_the_stack_stops() {
  local ep
  for ep in $RI_EPS; do
    (
      ri_world "$ep" outdated
      ip_install "$ep" socat
      ri_finished "$ep"
      ri_pulled_first "$(ri_vminit 2)" "$ep"
      ri_pulled_first "$(ri_builder 2)" "$ep"
      [ "$(ip_first "$FAKE_LOG" "$RI_UPGRADE")" -gt "$(ip_last "$FAKE_LOG" "$RI_PULL")" ] || fail "$ep: the upgrade follows the pulls"
      assert_eq 2 "$(cat "$FAKE/runtime")" "$ep: the runtime is upgraded"
    ) || exit 1
  done
}

# An image that cannot be fetched, and a package that cannot be read.
t_the_runtime_stays_when_its_next_images_cannot_be_had() {
  local ep how
  for ep in $RI_EPS; do
    for how in vminit builder package; do (
      ri_world "$ep" outdated
      if [ "$how" = package ]; then : >"$FAKE/package_broken"; else printf '^container image pull ghcr\\.io/apple/.*/%s:\n' "$how" >"$FAKE/fail"; fi
      ip_install "$ep" socat
      ri_finished "$ep, $how"
      assert_match 'container stays at 0\.1\.0' "$IP_OUT" "$ep, $how: it says so"
      assert_eq "" "$(ip_lines "$FAKE_LOG" '^(HOMEBREW_NO_AUTO_UPDATE=1 )?brew upgrade --formula container')" "$ep, $how: no upgrade"
      assert_eq 1 "$(cat "$FAKE/runtime")" "$ep, $how: the runtime is as it was"
      # The next install tries again.
      rm -f "$FAKE/package_broken" "$FAKE/fail"; : >"$FAKE_LOG"
      printf 'cccccccccccccccccccccccccccccccccccccccc\n' >"$FAKE/git_head"
      ip_install "$ep" socat
      ri_finished "$ep, after $how"
      assert_eq 2 "$(cat "$FAKE/runtime")" "$ep, after $how: the runtime is upgraded"
    ) || exit 1; done
  done
}

# No upgrade: the owner upgraded the runtime, or pruned its images, by hand.
t_a_missing_image_is_fetched_first() {
  local ep img
  for ep in $RI_EPS; do
    for img in "$(ri_vminit 1)" "$(ri_builder 1)"; do (
      ri_world "$ep"
      ri_drop "$img"
      ip_install "$ep" socat
      ri_finished "$ep"
      ri_pulled_first "$img" "$ep"
      assert_eq 1 "$(ip_lines "$FAKE_LOG" "$RI_PULL" | grep -c .)" "$ep: and only the missing one"
    ) || exit 1; done
  done
}

t_a_missing_image_that_cannot_be_fetched_ends_the_install_untouched() {
  local ep img
  for ep in $RI_EPS; do
    for img in "$(ri_vminit 1)" "$(ri_builder 1)"; do (
      ri_world "$ep"
      ri_drop "$img"
      printf '%s\n' "$RI_PULL" >"$FAKE/fail"
      ip_install "$ep" socat
      assert_nonzero "$IP_RC" "$ep: the install ends: $IP_OUT"
      assert_match "$img" "$IP_OUT" "$ep: and names the image"
      ip_assert_untouched "$ep, no $img"
      assert_not_match 'rolling back' "$IP_OUT" "$ep: there is nothing to roll back"
      [ -f "$FAKE/dns_up" ] || fail "$ep: the stack still answers"
    ) || exit 1; done
  done
}

t_present_images_are_not_pulled_again() {
  local ep
  for ep in $RI_EPS; do
    (
      ri_world "$ep"
      ip_install "$ep" socat
      ri_finished "$ep"
      assert_match '^container system property list$' "$(cat "$FAKE_LOG")" "$ep: the runtime is asked"
      assert_eq "" "$(ip_lines "$FAKE_LOG" "$RI_PULL")" "$ep: no pull of its images"
    ) || exit 1
  done
}

t_a_runtime_that_does_not_name_its_images_is_a_warning() {
  local ep
  for ep in $RI_EPS; do
    (
      ri_world "$ep"
      : >"$FAKE/runtime_mute"
      ip_install "$ep" socat
      ri_finished "$ep"
      assert_match 'warning: .*does not name' "$IP_OUT" "$ep: it says so"
    ) || exit 1
  done
}
