# shellcheck shell=bash
# Group integration/install-prepare (Sub-plan 4, Task 1.1; ARCH-01, ARCH-03,
# ARCH-08; WF-DNS-003).
#
# Sourced by tests/run.sh (assert_* helpers; NICE_DNS_ROOT, CASE_DIR). Each
# public installer entrypoint runs against a private HOME, a copy of the
# checkout and PATH stubs for every external command it calls. The stubs log
# their argv to a calls log and never touch the host: sudo runs nothing,
# podman/container keep a fake image store, git clone copies a fixture tree.
# The copy's deb/persistent-podman.sh and mac/persist.sh are logging stubs:
# this group tests the installers' preparation and its order, not the
# persistence scripts. t_bash32_pure_functions runs lib/install.sh's data
# functions under docker.io/library/bash:3.2 (--rm, no network): the only
# use of the real container runtime.
#
# NICE_DNS_OPT_ENTRYPOINTS (--entrypoints all | comma list of install-deb,
# install-deb-hardened, install-mac, install-mac-hardened) picks the
# entrypoints.

. "$NICE_DNS_ROOT/tests/fixtures/install-fakes.sh"

# ───────────────────────────────── cases ─────────────────────────────────

t_entrypoints_option_is_validated() {
  local out rc
  out="$( (NICE_DNS_OPT_ENTRYPOINTS=install-deb,bogus; ip_entrypoints) 2>&1)"; rc=$?
  assert_nonzero "$rc" "an unknown --entrypoints value fails: $out"
  assert_match "unknown --entrypoints value 'bogus'" "$out" "it names the value"
  assert_eq "$IP_ALL" "$(NICE_DNS_OPT_ENTRYPOINTS=all ip_entrypoints)" "all selects the four entrypoints"
}

t_argument_surface_is_unchanged() {
  local ep m
  ip_select
  for ep in $IP_EPS; do
    (
      ip_env "$ep"
      # Root is refused before anything else; $EUID cannot be faked, so the
      # check is read from the source: it precedes the library and any call.
      # shellcheck disable=SC2016  # the literal source line
      assert_match '^if \[\[ \$EUID -eq 0 \]\]; then$' "$(grep -n 'EUID' "$IP_TREE/$ep.sh" | head -1 | cut -d: -f2-)" "$ep: refuses root"
      assert_eq 1 "$(awk '/EUID -eq 0/ { a = NR } /^\. ".*\/lib\/install\.sh"$/ && !b { b = NR } END { print (a && b && a < b) ? 1 : 0 }' "$IP_TREE/$ep.sh")" "$ep: the root check precedes loading the library"
      assert_match '^ +exit 1$' "$(grep -A3 'EUID -eq 0' "$IP_TREE/$ep.sh" | grep 'exit')" "$ep: root exits 1"
      ip_install "$ep" bogus
      assert_rc 1 "$IP_RC" "$ep: an unknown first argument exits 1"
      assert_match "^Unknown arg 'bogus'\. Use 'haproxy', 'socat', or 'uninstall'\.$" "$IP_OUT" "$ep: the existing message"
      assert_eq "" "$(cat "$FAKE_LOG")" "$ep: and calls nothing"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: default install: $IP_OUT"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_eq haproxy "$(ip_row "$m" variant)" "$ep: defaults to haproxy"
      assert_eq main "$(ip_row "$m" branch)" "$ep: defaults to main"
      assert_match '^(podman pull|container image pull) docker\.io/sureserver/tor-haproxy@sha256:[0-9a-f]{64}$' "$(cat "$FAKE_LOG")" "$ep: pulls the haproxy proxy"
      : >"$FAKE_LOG"
      printf 'fedcba9876543210fedcba9876543210fedcba98\n' >"$FAKE/git_head"
      ip_install "$ep" socat dev
      assert_rc 0 "$IP_RC" "$ep: socat dev: $IP_OUT"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_eq socat "$(ip_row "$m" variant)" "$ep: socat is recorded"
      assert_eq dev "$(ip_row "$m" branch)" "$ep: the branch is recorded"
      assert_match '^(podman pull|container image pull) docker\.io/sureserver/tor-socat@sha256:[0-9a-f]{64}$' "$(cat "$FAKE_LOG")" "$ep: pulls the socat proxy"
      assert_not_match 'tor-haproxy@' "$(grep -E "$IP_BUILD_PULL" "$FAKE_LOG")" "$ep: and not the other one"
    ) || exit 1
  done
}

t_builds_and_pulls_precede_the_interruption() {
  local ep sib
  ip_select
  for ep in $IP_EPS; do
    # The hardened base is built from the tree (pihole-hardened/base); no
    # checkout sits next to it in the fixture.
    for sib in tree; do
      (
        local first last_bp stop n
        ip_env "$ep"
        ip_install "$ep"
        assert_rc 0 "$IP_RC" "$ep (sibling=$sib): $IP_OUT"
        first="$(ip_first "$FAKE_LOG" "$IP_DISRUPTIVE")"
        assert_ne "" "$first" "$ep: the install does interrupt the stack (teardown), after preparation"
        n="$(ip_lines "$FAKE_LOG" "$IP_BUILD_PULL" | grep -c .)"
        assert_ne 0 "$n" "$ep: images are built or pulled"
        if [ "$(ip_platform "$ep")" = linux ]; then
          last_bp="$(ip_last "$FAKE_LOG" "$IP_BUILD_PULL")"
          assert_eq 1 "$((last_bp < first))" "$ep (sibling=$sib): every build/pull (last at line $last_bp) precedes the first disruptive call (line $first):
$(cat -n "$FAKE_LOG")"
          assert_match '^podman build .*-t localhost/unbound:' "$(cat "$FAKE_LOG")" "$ep: unbound is built"
          assert_match '^podman build .*-t localhost/pi-hole:' "$(cat "$FAKE_LOG")" "$ep: pi-hole is built"
          if [ "$(ip_flavor "$ep")" = hardened ]; then
            assert_match '^podman build .*pi-hole-hardened-base:[^ ]+ pihole-hardened/base$' "$(sed -n "1,${first}p" "$FAKE_LOG")" "$ep: the hardened base is built from the tree before the interruption"
          fi
        else
          last_bp="$(ip_last "$FAKE_LOG" '^container image pull ')"
          assert_eq 1 "$((last_bp < first))" "$ep: every pull precedes the first disruptive call:
$(cat -n "$FAKE_LOG")"
          # The macOS exception: `container build` wedges a running dnsnet, so
          # local builds run only once the stack's containers are stopped.
          stop="$(ip_last "$FAKE_LOG" '^container stop (pi-hole|unbound|tor-haproxy|tor-socat)$')"
          assert_ne "" "$stop" "$ep: the stack's containers are stopped"
          assert_eq "" "$(ip_lines "$FAKE_LOG" '^container build ' | awk -F: -v s="$stop" '$1 < s')" "$ep (sibling=$sib): no local build before the stack is stopped (line $stop):
$(cat -n "$FAKE_LOG")"
          assert_match '^container build .*-t unbound:' "$(cat "$FAKE_LOG")" "$ep: unbound is built"
          assert_match '^container build .*-t pi-hole:' "$(cat "$FAKE_LOG")" "$ep: pi-hole is built"
          assert_eq 1 "$(( $(ip_first "$FAKE_LOG" '^container build ') > $(ip_last "$FAKE_LOG" '^container image pull ') ))" "$ep: pulls happen in preparation, builds after"
        fi
        assert_eq "" "$(sed -n "1,${first}p" "$FAKE_LOG" | grep -E '^podman system migrate|^(HOMEBREW_NO_AUTO_UPDATE=1 )?brew upgrade( --formula)? container')" "$ep: podman system migrate / brew upgrade container stay out of preparation"
      ) || exit 1
    done
  done
}

# ip_injections <entrypoint>: one preparation failure per line.
ip_injections() {
  if [ "$(ip_platform "$1")" = linux ]; then
    printf '%s\n' 'podman build .*unbound' 'podman build .*pi-hole' 'podman pull docker\.io/sureserver/tor-' 'git clone' 'sudo apt-get install'
    [ "$(ip_flavor "$1")" = hardened ] && printf '%s\n' 'podman build .*pi-hole-hardened-base:'
  else
    printf '%s\n' 'container image pull docker\.io/sureserver/tor-' 'git clone' 'bridges' 'brew install'
    [ "$(ip_flavor "$1")" = hardened ] && printf '%s\n' 'container image pull docker\.io/library/alpine@sha256:'
  fi
  return 0
}

t_failed_preparation_touches_nothing() {
  local ep pat
  ip_select
  for ep in $IP_EPS; do
    while IFS= read -r pat; do
      (
        local script
        ip_env "$ep"
        script="$IP_TREE/$ep.sh"
        case "$pat" in
          'git clone')
            # The installer fetched on its own: the entrypoint alone, no checkout.
            mkdir -p "$IP_W/solo" && cp "$IP_TREE/$ep.sh" "$IP_W/solo/" && script="$IP_W/solo/$ep.sh"
            printf '^git clone\n' >"$FAKE/fail" ;;
          bridges) rm -f "$IP_HOME/.config/nice-dns/bridges.env" ;;   # and Moat (curl) fails
          'brew install') sed -i '/^container$/d' "$FAKE/brew_installed"; printf '^brew install\n' >"$FAKE/fail" ;;
          *) printf '^%s\n' "$pat" >"$FAKE/fail" ;;
        esac
        ip_run "$script"
        assert_nonzero "$IP_RC" "$ep: a failed '$pat' fails the install: $IP_OUT"
        ip_assert_untouched "$ep ($pat)"
        assert_no_path "$IP_STATE/current" "$ep ($pat): nothing is marked current"
      ) || exit 1
    done <<EOF
$(ip_injections "$ep")
EOF
  done
}

# A new Ubuntu Server's package lists lack `universe`, where podman is, until
# someone refreshes them (live 2026-12-31).
t_old_package_lists_are_refreshed_once() {
  (
    ip_env install-deb
    ip_run "$IP_TREE/install-deb.sh"
    assert_rc 0 "$IP_RC" "good lists: $IP_OUT"
    assert_eq 1 "$(grep -c '^sudo apt-get install .* git podman ' "$FAKE_LOG")" "good lists: asked once"
    assert_eq 0 "$(printf '%s\n' "$IP_OUT" | grep -c 'Refreshing the package lists')" "good lists: no refresh"
  ) || exit 1
  ip_env install-deb
  : >"$FAKE/apt_stale"
  ip_run "$IP_TREE/install-deb.sh"
  assert_rc 0 "$IP_RC" "old lists: the install goes on: $IP_OUT"
  assert_eq "install update install" "$(sed -n '/^sudo apt-get install .* git podman /,$p' "$FAKE_LOG" | grep -oE '^sudo apt-get (install|update)' | cut -d' ' -f3 | head -n 3 | paste -sd' ' -)" "it refreshes, then asks again"
  assert_match 'Refreshing the package lists' "$IP_OUT" "and says so"
}

# What rootless Podman needs and a server without a desktop lacks. apt also
# refuses the PPA's podman unless its new dependencies are named, since the
# step before removed the old ones by force (live 2026-12-31).
t_a_server_gets_what_rootless_podman_needs() {
  local l p
  ip_env install-deb
  printf '4.9.3\n' >"$FAKE/podman_version"
  ip_run "$IP_TREE/install-deb.sh"
  l="$(grep -E '^sudo apt-get install .* git podman ' "$FAKE_LOG" | head -n 1) "
  for p in uidmap passt; do assert_match " $p " "$l" "the base packages name $p"; done
  l="$(grep -E '^sudo apt-get install .* podman crun' "$FAKE_LOG" | head -n 1) "
  assert_ne " " "$l" "an old podman is upgraded: $IP_OUT"
  for p in containers-common uidmap passt; do assert_match " $p " "$l" "the upgrade names $p"; done
}

t_prepare_manifest_is_owned_and_complete() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    (
      local g m role
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      g="$(ip_gen_current)"
      assert_match '^[0-9]{8}T[0-9]{6}Z-0123456789ab$' "$g" "$ep: the generation id is sortable and names the source commit"
      m="$(ip_manifest "$g")"
      assert_file "$m" "$ep: prepare.tsv"
      assert_eq 600 "$(ip_mode "$m")" "$ep: prepare.tsv is 0600"
      assert_eq 700 "$(ip_mode "$IP_STATE")" "$ep: the state dir is 0700"
      assert_eq 700 "$(ip_mode "$IP_STATE/generations/$g")" "$ep: the generation dir is 0700"
      assert_eq 700 "$(ip_mode "$IP_HOME/.config/nice-dns")" "$ep: ~/.config/nice-dns exists, 0700"
      assert_eq "$(printf 'schema\tnice-dns-install-prepare/1')" "$(head -n 1 "$m")" "$ep: first line is the schema"
      assert_eq "$g" "$(ip_row "$m" generation)" "$ep: generation"
      assert_match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$(ip_row "$m" created)" "$ep: created (UTC ISO-8601)"
      assert_eq "$(ip_platform "$ep")" "$(ip_row "$m" platform)" "$ep: platform"
      assert_eq "$ep.sh" "$(ip_row "$m" entrypoint)" "$ep: entrypoint"
      assert_eq "$(ip_flavor "$ep")" "$(ip_row "$m" pihole)" "$ep: pihole"
      assert_eq checkout "$(ip_row "$m" source_origin)" "$ep: source_origin"
      assert_eq 0123456789abcdef0123456789abcdef01234567 "$(ip_row "$m" source_commit)" "$ep: source_commit"
      assert_eq 0 "$(ip_row "$m" source_dirty)" "$ep: source_dirty"
      assert_eq none "$(ip_row "$m" previous)" "$ep: a first install has no previous generation"
      assert_eq "$(printf 'none')" "$(ip_row "$m" rollback)" "$ep: and no rollback"
      for role in unbound pi-hole proxy; do
        assert_match "^image	$role	[^	]+	[0-9a-f]{12,}$" "$(grep "^image	$role	" "$m")" "$ep: an image row for $role with its local id"
      done
      if [ "$(ip_flavor "$ep")" = hardened ]; then
        assert_match "^image	hardened-base	[^	]+	[0-9a-f]{12,}$" "$(grep "^image	hardened-base	" "$m")" "$ep: an image row for the hardened base"
      else
        assert_eq "" "$(grep "^image	hardened-base	" "$m")" "$ep: no hardened base on standard"
      fi
      assert_file "$IP_STATE/generations/$g/activated" "$ep: the generation is marked activated"
      # A dirty tree and a tree without git are recorded as such.
      printf ' M unbound/etc/unbound.conf\n' >"$FAKE/git_status"
      printf '1111111111112222222222223333333333334444\n' >"$FAKE/git_head"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep dirty: $IP_OUT"
      assert_eq 1 "$(ip_row "$(ip_manifest "$(ip_gen_current)")" source_dirty)" "$ep: a dirty tree is recorded"
      rm -f "$FAKE/git_head" "$FAKE/git_status"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep nogit: $IP_OUT"
      assert_match '^[0-9]{8}T[0-9]{6}Z-nogit0000000$' "$(ip_gen_current)" "$ep: no git: nogit generation"
      assert_eq unknown "$(ip_row "$(ip_manifest "$(ip_gen_current)")" source_commit)" "$ep: no git: commit unknown"
    ) || exit 1
    (
      ip_env "$ep"
      mkdir -p "$IP_W/elsewhere" "$(dirname "$IP_STATE")"
      ln -s "$IP_W/elsewhere" "$IP_STATE"
      ip_install "$ep"
      assert_nonzero "$IP_RC" "$ep: a symlinked state dir is refused: $IP_OUT"
      assert_match 'symlink' "$IP_OUT" "$ep: it says why"
      ip_assert_untouched "$ep (symlinked state dir)"
      assert_eq "" "$(ls -A "$IP_W/elsewhere")" "$ep: nothing is written through the link"
    ) || exit 1
    (
      ip_env "$ep"
      mkdir -p "$IP_STATE" "$IP_W/elsewhere"
      ln -s "$IP_W/elsewhere" "$IP_STATE/generations"
      ip_install "$ep"
      assert_nonzero "$IP_RC" "$ep: a symlinked generations dir is refused: $IP_OUT"
      ip_assert_untouched "$ep (symlinked generations dir)"
    ) || exit 1
    (
      # current is data: a malformed one is refused, never executed.
      ip_env "$ep"
      mkdir -p "$IP_STATE" && chmod 700 "$IP_STATE"
      # shellcheck disable=SC2016  # a hostile literal, never expanded
      printf '$(touch %s/pwned)\n' "$IP_W" >"$IP_STATE/current"
      ip_install "$ep"
      assert_nonzero "$IP_RC" "$ep: a malformed current file is refused: $IP_OUT"
      assert_no_path "$IP_W/pwned" "$ep: its contents never run"
      ip_assert_untouched "$ep (malformed current)"
    ) || exit 1
  done
}

t_standard_and_hardened_share_build_flags() {
  local ep plat want flags
  ip_select
  for ep in $IP_EPS; do
    (
      plat="$(ip_platform "$ep")"
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      # macOS builds take no --pull: they run while host DNS is pinned to the
      # stopped stack, and their bases were pulled in preparation (Task 1.2).
      # Linux builds take no --dns: they resolve through the host's resolver
      # in preparation (BL-047).
      if [ "$plat" = linux ]; then want='--pull=newer --no-cache'; else want='--no-cache --dns 1.1.1.1'; fi
      # Each build's policy flags, with the recipe selectors (-t, -f,
      # --build-arg, --from: the base a build starts on) and the context
      # removed.
      flags="$(grep -E '^(podman|container) build ' "$FAKE_LOG" | awk '{
        out = ""
        for (i = 3; i <= NF; i++) {
          if ($i == "-t" || $i == "-f" || $i == "--build-arg" || $i == "--tag" || $i == "--file" || $i == "--from") { i++; continue }
          if (i == NF) continue
          out = out (out == "" ? "" : " ") $i
        }
        print out }' | sort -u)"
      assert_eq "$want" "$flags" "$ep: every build (unbound, pi-hole and any base) uses exactly [$want]:
$(grep -E '^(podman|container) build ' "$FAKE_LOG")"
      assert_eq "$([ "$(ip_flavor "$ep")" = hardened ] && echo 3 || echo 2)" "$(grep -cE '^(podman|container) build ' "$FAKE_LOG")" "$ep: the expected number of builds"
    ) || exit 1
  done
}

# A host where the user has no subordinate ids yet (a first install): the
# ranges usermod adds reach podman only through `podman system migrate`, so it
# runs right after usermod and before the builds, which need the ranges.
# With ranges present it stays in the interruption window.
t_new_subids_are_migrated_before_the_builds() {
  local ep
  ip_select
  assert_ne "" "$IP_EPS" "an entrypoint is selected (the case applies to some of them only)"
  for ep in $IP_EPS; do
    [ "$(ip_platform "$ep")" = linux ] || continue
    (
      local um mig b first
      ip_env "$ep"
      : >"$IP_W/etc/subuid"; : >"$IP_W/etc/subgid"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      um="$(ip_last "$FAKE_LOG" '^sudo usermod --add-sub[ug]ids ')"
      mig="$(ip_first "$FAKE_LOG" '^podman system migrate')"
      b="$(ip_first "$FAKE_LOG" '^podman build ')"
      assert_ne "" "$um" "$ep: the missing ranges are added"
      assert_ne "" "$mig" "$ep: podman is migrated"
      assert_eq 1 "$((um < mig && mig < b))" "$ep: usermod (line $um), then migrate (line $mig), then the first build (line $b):
$(cat -n "$FAKE_LOG")"
    ) || exit 1
    (
      # Another rootless workload of this user is running: the migrate that
      # new ranges need stops it, so the install names it and records it.
      ip_env "$ep"
      : >"$IP_W/etc/subuid"; : >"$IP_W/etc/subgid"
      printf 'syncthing\nhome-assistant\n' >"$FAKE/podman_ps"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      assert_match "stops this user's running containers now: syncthing home-assistant" "$IP_OUT" "$ep: the stopped containers are named"
      assert_match "$(printf 'migrate-stopped\tsyncthing home-assistant')" "$(cat "$(ip_manifest "$(ip_gen_current)")")" "$ep: and recorded"
    ) || exit 1
    (
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      assert_eq "" "$(ip_lines "$FAKE_LOG" '^sudo usermod ')" "$ep: existing ranges are kept"
      first="$(ip_first "$FAKE_LOG" '^podman system migrate')"
      assert_eq 1 "$((first > $(ip_last "$FAKE_LOG" '^podman build ')))" "$ep: with ranges present, migrate waits for the interruption"
    ) || exit 1
  done
}

t_reinstall_keeps_the_previous_generation() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    (
      local g1 g2 g3 m2 m3 r
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep 1: $IP_OUT"
      g1="$(ip_gen_current)"
      : >"$FAKE_LOG"
      printf 'aaaaaaaaaaaabbbbbbbbbbbbccccccccccccdddd\n' >"$FAKE/git_head"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep 2: $IP_OUT"
      g2="$(ip_gen_current)"
      assert_ne "$g1" "$g2" "$ep: a new generation"
      assert_eq 1 "$([ "$g1" \< "$g2" ] && echo 1 || echo 0)" "$ep: generation ids sort in install order"
      m2="$(ip_manifest "$g2")"
      assert_eq "$g1" "$(ip_row "$m2" previous)" "$ep: previous names the prior generation"
      assert_eq "$(printf '%s\tavailable' "$g1")" "$(ip_row "$m2" rollback)" "$ep: and its images are available for rollback"
      for r in $(ip_refs "$(ip_manifest "$g1")"); do
        assert_eq 0 "$(grep -cE "^(podman|container) (image rm|rmi|image delete)( .*)? $r( |$)" "$FAKE_LOG")" "$ep: reinstall does not remove $r"
        ip_has_image "$r" || fail "$ep: previous generation image $r is gone after reinstall"
      done
      assert_eq 0 "$(grep -cE '^(podman|container) (image rm|rmi|image delete)( -f)? (unbound|pi-hole|localhost/unbound|localhost/pi-hole|docker\.io/sureserver/tor-(haproxy|socat):latest)$' "$FAKE_LOG")" "$ep: teardown no longer removes the stack's images"
      if [ "$(ip_platform "$ep")" = linux ]; then
        assert_match '^podman tag localhost/unbound:'"$g2"' localhost/unbound:latest$' "$(cat "$FAKE_LOG")" "$ep: :latest follows the activated generation"
      else
        assert_match '^container image tag unbound:'"$g2"' unbound:latest$' "$(cat "$FAKE_LOG")" "$ep: :latest follows the activated generation"
      fi
      : >"$FAKE_LOG"
      printf 'eeeeeeeeeeeeffffffffffff0000000000001111\n' >"$FAKE/git_head"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep 3: $IP_OUT"
      g3="$(ip_gen_current)"
      m3="$(ip_manifest "$g3")"
      assert_eq "$(printf '%s\tavailable' "$g2")" "$(ip_row "$m3" rollback)" "$ep: the third install can roll back to the second"
      for r in $(ip_refs "$m2"); do ip_has_image "$r" || fail "$ep: $r (previous) was pruned"; done
      for r in $(ip_refs "$m3"); do ip_has_image "$r" || fail "$ep: $r (current) is missing"; done
      for r in $(ip_refs "$(ip_manifest "$g1")"); do
        # A reference the kept generations also record (the hardened sibling's
        # upstream base) is shared, not the old generation's own.
        if printf '%s\n' "$(ip_refs "$m2")" "$(ip_refs "$m3")" | grep -qxF -- "$r"; then continue; fi
        if ip_has_image "$r"; then fail "$ep: $r is older than the previous generation and was kept"; fi
      done
      assert_ne 0 "$(grep -cE '^(podman image rm|container image (rm|delete))' "$FAKE_LOG")" "$ep: the oldest generation was pruned"
      # A previous generation whose images were removed is not rollback capacity.
      for r in $(ip_refs "$m3"); do awk -v r="$r" '$1 != r' "$FAKE/images" >"$FAKE/images.t" && mv "$FAKE/images.t" "$FAKE/images"; done
      printf '2222222222223333333333334444444444445555\n' >"$FAKE/git_head"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep 4: $IP_OUT"
      assert_eq "$(printf '%s\tmissing' "$g3")" "$(ip_row "$(ip_manifest "$(ip_gen_current)")" rollback)" "$ep: rollback is missing when the previous images are gone"
    ) || exit 1
  done
}

t_uninstall_still_removes_the_stack() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    (
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      : >"$FAKE_LOG"
      ip_install "$ep" uninstall
      assert_rc 0 "$IP_RC" "$ep uninstall: $IP_OUT"
      assert_match '^nice-dns uninstalled\.$' "$IP_OUT" "$ep: the existing message"
      if [ "$(ip_platform "$ep")" = linux ]; then
        assert_match '^podman rm -f pi-hole$' "$(cat "$FAKE_LOG")" "$ep: containers removed"
        # Since Task 1.2 the helper gives back the recorded DNS state.
        assert_match '^sudo bash .*/deb/custom-dns-deb restore$' "$(cat "$FAKE_LOG")" "$ep: the recorded DNS state is restored"
        assert_match '^sudo rm -f /usr/bin/custom-dns-deb$' "$(cat "$FAKE_LOG")" "$ep: the pin helper is removed"
      else
        assert_match '^container rm pi-hole$' "$(cat "$FAKE_LOG")" "$ep: containers removed"
        assert_match '^launchctl unload .*org\.nice-dns\.bridge-eval\.plist$' "$(cat "$FAKE_LOG")" "$ep: the shared agent list includes bridge-eval"
        assert_match '^sudo bash .*/mac/start-container-root\.sh restore$' "$(cat "$FAKE_LOG")" "$ep: the recorded DNS state is restored"
        assert_not_match 'setdnsservers' "$(cat "$FAKE_LOG")" "$ep: the installer itself sets no DNS servers"
      fi
      assert_eq "" "$(grep -E 'unbound|pi-hole|tor-' "$FAKE/images")" "$ep: every nice-dns image, generation tags included, is removed:
$(cat "$FAKE/images")"
      assert_eq "" "$(grep -E "$IP_BUILD_PULL" "$FAKE_LOG")" "$ep: uninstall builds and pulls nothing"
    ) || exit 1
  done
}

t_checkout_is_used_without_a_clone() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    (
      local m
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      assert_eq "" "$(grep '^git clone' "$FAKE_LOG")" "$ep: run from a checkout, it does not clone"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_eq checkout "$(ip_row "$m" source_origin)" "$ep: source_origin checkout"
      if [ "$(ip_platform "$ep")" = macos ]; then
        # Apple's builder VM cannot read $TMPDIR: the build tree is a copy
        # under $HOME, and the macOS rewrites apply to the copy only.
        assert_eq "" "$(grep -v "^$IP_HOME/\\.nice-dns-install\\.[A-Za-z0-9]*/nice-dns\$" "$FAKE/build-cwd")" "$ep: builds run in a copy under \$HOME:
$(cat "$FAKE/build-cwd")"
        assert_eq "$(cat "$NICE_DNS_ROOT/unbound/etc/unbound.conf")" "$(cat "$IP_TREE/unbound/etc/unbound.conf")" "$ep: the checkout's unbound.conf is untouched"
        assert_eq "$(cat "$NICE_DNS_ROOT/unbound/route/forward-route.conf")" "$(cat "$IP_TREE/unbound/route/forward-route.conf")" "$ep: the checkout's route include is untouched"
        assert_eq "" "$(ls -d "$IP_HOME"/.nice-dns-install.* 2>/dev/null)" "$ep: the private copy is removed afterwards"
      else
        assert_eq "" "$(grep -v "^$IP_TREE\$" "$FAKE/build-cwd")" "$ep: builds run in the checkout"
      fi
      # Without a checkout (the installer fetched on its own) the branch is cloned first.
      rm -rf "$IP_W/solo"; mkdir -p "$IP_W/solo" && cp "$IP_TREE/$ep.sh" "$IP_W/solo/"
      : >"$FAKE_LOG"; : >"$FAKE/build-cwd"
      printf '9999999999998888888888887777777777776666\n' >"$FAKE/git_head"
      gens="$(find "$IP_HOME" -path '*nice-dns-install/generations/*' 2>/dev/null | LC_ALL=C sort)"
      ip_run "$IP_W/solo/$ep.sh" haproxy dev
      assert_match '^git clone (-q )?-b dev https://github\.com/sureserverman/nice-dns\.git ' "$(cat "$FAKE_LOG")" "$ep: clones the branch"
      # A hardened install from a temporary clone builds its base from the
      # clone (pihole-hardened/base): no checkout is needed beside it.
      assert_rc 0 "$IP_RC" "$ep solo: $IP_OUT"
      assert_eq clone "$(ip_row "$(ip_manifest "$(ip_gen_current)")" source_origin)" "$ep: source_origin clone"
      assert_eq 1 "$(( $(ip_first "$FAKE_LOG" '^git clone') < $(ip_first "$FAKE_LOG" "$IP_BUILD_PULL") ))" "$ep: the source is staged before any image work"
    ) || exit 1
  done
}

# An install from the kept source (every `nice-dns switch`, `reinstall
# --local`) has no git: it records the commit the kept copy came from, read
# from the copy's .source-commit as data, and records it dirty once a kept
# file changed. Only the kept source is trusted that way (live 2026-11-11: a
# switch recorded commit unknown, which the update check refuses).
t_kept_source_keeps_the_commit() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    (
      local k m c
      ip_env "$ep"
      k="$IP_HOME/.local/share/nice-dns/source"
      c=0123456789abcdef0123456789abcdef01234567
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      assert_file "$k/.source-commit" "$ep: the kept source records where it came from"
      assert_eq "$c" "$(awk -F '\t' '$1 == "commit" { print $2 }' "$k/.source-commit")" "$ep: the commit it was kept from"
      rm -f "$FAKE/git_head" "$FAKE/git_status"
      ip_run "$k/$ep.sh"
      assert_rc 0 "$IP_RC" "$ep from the kept source: $IP_OUT"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_match '^[0-9]{8}T[0-9]{6}Z-0123456789ab$' "$(ip_gen_current)" "$ep: the kept source's generation names the commit"
      assert_eq "$c" "$(ip_row "$m" source_commit)" "$ep: an install from the kept source keeps the commit"
      assert_eq 0 "$(ip_row "$m" source_dirty)" "$ep: and its clean state"
      # A git repository above the kept source (a dotfiles home) does not
      # answer for it: git names another commit, the record still wins.
      printf 'ffffffffffffffffffffffffffffffffffffffff\n' >"$FAKE/git_head"
      ip_run "$k/$ep.sh"
      assert_rc 0 "$IP_RC" "$ep under a home repository: $IP_OUT"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_eq "$c" "$(ip_row "$m" source_commit)" "$ep: git answering from above the kept source is ignored"
      assert_eq 0 "$(ip_row "$m" source_dirty)" "$ep: and the record's clean state kept"
      rm -f "$FAKE/git_head"
      # A kept file changed: the commit stays, the tree is dirty.
      printf '# local edit\n' >>"$k/unbound/etc/unbound.conf"
      ip_run "$k/$ep.sh"
      assert_rc 0 "$IP_RC" "$ep from an edited kept source: $IP_OUT"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_eq "$c" "$(ip_row "$m" source_commit)" "$ep: an edited kept source keeps the commit"
      assert_eq 1 "$(ip_row "$m" source_dirty)" "$ep: and is recorded dirty"
      # Each change the hash covers reads dirty from a clean kept copy: a file
      # added, a file removed, a symlink added. A symlinked record is refused.
      for x in add rm link record-link; do
        printf '%s\n' "$c" >"$FAKE/git_head"; ip_install "$ep"; rm -f "$FAKE/git_head"
        assert_rc 0 "$IP_RC" "$ep $x: a clean kept copy: $IP_OUT"
        case "$x" in
          add) : >"$k/lib/nd-added-file" ;;
          rm) rm -f "$k/scripts/sync-hardened-base.sh" ;;
          link) ln -s install.sh "$k/lib/nd-added-link" ;;
          record-link) cp "$k/.source-commit" "$IP_W/record" && rm -f "$k/.source-commit" && ln -s "$IP_W/record" "$k/.source-commit" ;;
        esac
        ip_run "$k/$ep.sh"
        assert_rc 0 "$IP_RC" "$ep $x: from the kept source: $IP_OUT"
        m="$(ip_manifest "$(ip_gen_current)")"
        if [ "$x" = record-link ]; then
          assert_eq unknown "$(ip_row "$m" source_commit)" "$ep: a symlinked .source-commit is not trusted"
        else
          assert_eq "$c" "$(ip_row "$m" source_commit)" "$ep $x: the commit is kept"
          assert_eq 1 "$(ip_row "$m" source_dirty)" "$ep $x: and the change is recorded dirty"
        fi
      done
      # Another tree without git carrying a copied record is not trusted.
      cp "$k/.source-commit" "$IP_TREE/.source-commit"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep from another tree: $IP_OUT"
      assert_eq unknown "$(ip_row "$(ip_manifest "$(ip_gen_current)")" source_commit)" "$ep: a record outside the kept source is ignored"
    ) || exit 1
  done
}

# The hardened base is built from the nice-dns tree's own copy of the
# pi-hole-hardened inputs, with no checkout beside the tree (OD-6), on the
# Alpine base the lock pins; the kept source carries the copy, so a
# `reinstall --local --hardened` builds the same way.
t_hardened_builds_its_base_from_the_tree() {
  local ep
  ip_select
  for ep in $IP_EPS; do
    [ "$(ip_flavor "$ep")" = hardened ] || continue
    (
      local m os
      ip_env "$ep"
      assert_eq "" "$(ls -d "$IP_W/src/pi-hole-hardened" "$IP_W/pi-hole-hardened" 2>/dev/null)" "$ep: no pi-hole-hardened checkout beside the tree"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "$ep: $IP_OUT"
      os="$(awk -F '\t' '$1 == "image" && $2 == "hardened-os" { print $3 "@" $5; exit }' "$IP_TREE/release/images.lock")"
      assert_match '^docker\.io/library/alpine@sha256:[0-9a-f]{64}$' "$os" "$ep: the lock pins the hardened base's Alpine"
      if [ "$(ip_platform "$ep")" = linux ]; then
        assert_match "^podman build .*--from $os -t localhost/pi-hole-hardened-base:[^ ]+ pihole-hardened/base\$" "$(cat "$FAKE_LOG")" "$ep: the base is built from pihole-hardened/base on the pinned Alpine"
      else
        assert_match "^container image pull $os\$" "$(cat "$FAKE_LOG")" "$ep: the pinned Alpine is pulled by digest"
        assert_match '^container image tag docker\.io/library/alpine@sha256:[0-9a-f]{64} alpine:3\.21\.3$' "$(cat "$FAKE_LOG")" "$ep: under the name the Dockerfile builds FROM"
        assert_match '^container build .*-t pi-hole-hardened-base:[^ ]+ pihole-hardened/base$' "$(cat "$FAKE_LOG")" "$ep: the base is built from pihole-hardened/base"
      fi
      assert_eq "" "$(grep -E '^(podman pull|container image pull) [^@ ]+$' "$FAKE_LOG")" "$ep: nothing is pulled by a floating tag"
      m="$(ip_manifest "$(ip_gen_current)")"
      assert_match "$(printf '^source\thardened-base\tpihole-hardened/base@0123456789abcdef0123456789abcdef01234567\tupstream=')[0-9a-f]{40}$" "$(grep "^source	hardened-base	" "$m")" "$ep: the manifest names the tree's commit and the upstream one"
      assert_match "$(printf '^locked\thardened-os\t')docker\.io/library/alpine@" "$(cat "$m")" "$ep: and the locked Alpine"
      assert_file "$IP_HOME/.local/share/nice-dns/source/pihole-hardened/base/Dockerfile" "$ep: the kept source carries the base's inputs"
      assert_file "$IP_HOME/.local/share/nice-dns/source/pihole-hardened/base/UPSTREAM" "$ep: and where they came from"
    ) || exit 1
  done
}

# A tree that cannot build the hardened base (no pihole-hardened/base, or a
# copy missing the FTL checksums its Dockerfile COPYs) refuses before any
# package, image or generation work, on both platforms.
t_hardened_without_its_base_refuses_before_any_change() {
  local ep what
  ip_select
  for ep in $IP_EPS; do
    [ "$(ip_flavor "$ep")" = hardened ] || continue
    for what in base checksums; do
      (
        local gens
        ip_env "$ep"
        if [ "$what" = base ]; then rm -rf "${IP_TREE:?}/pihole-hardened/base"; else rm -f "$IP_TREE"/pihole-hardened/base/checksums/FTL-*.sha256; fi
        gens="$(find "$IP_HOME" -path '*nice-dns-install/generations/*' 2>/dev/null | LC_ALL=C sort)"
        ip_install "$ep"
        assert_nonzero "$IP_RC" "$ep without $what: refused: $IP_OUT"
        assert_match 'pihole-hardened/base' "$IP_OUT" "$ep without $what: it names what is missing"
        ip_assert_untouched "$ep without $what"
        assert_not_match 'Preparing generation' "$IP_OUT" "$ep without $what: no generation is begun"
        assert_eq "" "$(grep -E '^(sudo |apt|brew (update|upgrade|install)|podman |container )' "$FAKE_LOG" | cut -c1-200)" "$ep without $what: no package or image command ran"
        assert_eq "$gens" "$(find "$IP_HOME" -path '*nice-dns-install/generations/*' 2>/dev/null | LC_ALL=C sort)" "$ep without $what: no new generation directory"
      ) || exit 1
    done
  done
}

t_mac_rewrites_are_portable_and_exact() {
  # The macOS unbound.conf / route include rewrites run in lib/install.sh
  # without `sed -i ''`, so they run (and are tested) on either platform.
  local d="$CASE_DIR/rw" out
  mkdir -p "$d/unbound/etc" "$d/unbound/route"
  cp "$NICE_DNS_ROOT/unbound/etc/unbound.conf" "$d/unbound/etc/"
  cp "$NICE_DNS_ROOT/unbound/route/forward-route.conf" "$d/unbound/route/"
  # shellcheck source=/dev/null
  out="$( . "$NICE_DNS_ROOT/lib/install.sh" && nd_install_macos_rewrite_tree "$d" 2>&1)"
  assert_rc 0 "$?" "rewrite: $out"
  assert_match '^    interface: 0\.0\.0\.0$' "$(cat "$d/unbound/etc/unbound.conf")" "unbound listens on dnsnet"
  assert_not_match '^    interface: 127\.0\.0\.1$' "$(cat "$d/unbound/etc/unbound.conf")" "not only on loopback"
  assert_eq "$(printf '    access-control: 127.0.0.0/8 allow\n    access-control: 172.31.240.248/29 allow')" "$(grep -A1 '^    access-control: 127\.0\.0\.0/8 allow$' "$d/unbound/etc/unbound.conf")" "dnsnet peers are allowed"
  assert_match '^    forward-addr: 172\.31\.240\.252@853#tor\.cloudflare-dns\.com$' "$(cat "$d/unbound/route/forward-route.conf")" "the default route forwards to the proxy container"
  assert_not_match '127\.0\.0\.1@' "$(cat "$d/unbound/route/forward-route.conf")" "no loopback forwarder is left"
  assert_eq "$(sed -e 's|^    interface: 127\.0\.0\.1$|    interface: 0.0.0.0|' "$NICE_DNS_ROOT/unbound/etc/unbound.conf" | wc -l | tr -d ' ')" "$(( $(wc -l <"$d/unbound/etc/unbound.conf") - 1 ))" "exactly one line is added to unbound.conf"
}

t_bash32_pure_functions() {
  local w="$CASE_DIR/b32" img=docker.io/library/bash:3.2 out
  if ! podman image exists "$img" 2>/dev/null; then
    fail "image $img is not available locally; the Bash 3.2 proof cannot run (pull it: podman pull $img)"
  fi
  mkdir -p "$w"
  cat >"$w/inner.sh" <<'INNER'
set -u
case "$BASH_VERSION" in 3.2.*) ;; *) echo "not bash 3.2: $BASH_VERSION"; exit 90 ;; esac
. /src/lib/install.sh || { echo "source=1"; exit 1; }
echo "source=0"
g="$(nd_install_generation_id 0123456789abcdef0123456789abcdef01234567 20260927T101112Z)"; echo "gen=$g"
g2="$(nd_install_generation_id unknown 20260927T101112Z)"; echo "gen2=$g2"
nd_install_generation_id 'x;y' 20260927T101112Z >/dev/null 2>&1; echo "badcommit=$?"
nd_install_valid_generation "$g"; echo "valid=$?"
nd_install_valid_generation '$(touch /tmp/pwned)'; echo "invalid=$?"
s=/tmp/state; mkdir -p "$s/generations/$g"; chmod 700 "$s" "$s/generations" "$s/generations/$g"
m="$s/generations/$g/prepare.tsv"
_nd_inst_manifest_init "$m"; echo "init=$?"
_nd_inst_manifest_row "$m" generation "$g"
_nd_inst_manifest_row "$m" branch 'feat/x y'
_nd_inst_manifest_row "$m" image unbound localhost/unbound:"$g" abcdef0123456789
_nd_inst_manifest_row "$m" image proxy localhost/tor-haproxy:"$g" 0123456789abcdef
_nd_inst_manifest_row "$m" branch "$(printf 'a\tb')" 2>/dev/null; echo "tabrow=$?"
echo "mode=$(ls -l "$m" | cut -c1-10)"
echo "branch=$(nd_install_manifest_get "$m" branch)"
echo "images=$(nd_install_manifest_images "$m" | tr '\t\n' ',;')"
printf '%s\n' "$g" >"$s/current"; chmod 600 "$s/current"
echo "current=$(nd_install_read_current "$s")"
printf '$(touch /tmp/pwned)\n' >"$s/current"
nd_install_read_current "$s" >/dev/null 2>&1; echo "badcurrent=$?"
printf 'schema\tsomething-else/1\nbranch\tx\n' >/tmp/other.tsv
nd_install_manifest_get /tmp/other.tsv branch >/dev/null 2>&1; echo "badschema=$?"
[ -e /tmp/pwned ] && echo pwned || echo clean
# _nd_inst_retry_lookup under 3.2 (${*: -1}, PIPESTATUS in a brace group).
sleep() { :; }
f=/tmp/calls
lookup_fail() { echo x >>"$f"; echo "dial tcp: lookup registry-1.docker.io: no such host" >&2; return 125; }
: >"$f"; _nd_inst_retry_lookup lookup_fail docker.io/x/y@sha256:1 >/tmp/rl.out 2>&1; echo "retry_rc=$? retry_calls=$(wc -l <"$f" | tr -d ' ')"
grep -q 'could not pull docker.io/x/y@sha256:1' /tmp/rl.out && echo retry_names=1
other_fail() { echo y >>"$f"; echo "manifest unknown" >&2; return 3; }
: >"$f"; _nd_inst_retry_lookup other_fail ref >/dev/null 2>&1; echo "other_rc=$? other_calls=$(wc -l <"$f" | tr -d ' ')"
ok_cmd() { echo out-line; }
o="$(_nd_inst_retry_lookup ok_cmd 2>/dev/null)"; echo "ok_rc=$? ok_out=$o"
INNER
  out="$(podman run --rm --network none --pull=never -v "$NICE_DNS_ROOT:/src:ro" -v "$w:/work:ro" "$img" bash /work/inner.sh 2>&1)"
  assert_match '^source=0$' "$out" "bash 3.2 loads lib/install.sh: $out"
  assert_match '^gen=20260927T101112Z-0123456789ab$' "$out" "generation id"
  assert_match '^gen2=20260927T101112Z-nogit0000000$' "$out" "generation id without git"
  assert_match '^badcommit=[1-9]' "$out" "a malformed commit is refused"
  assert_match '^valid=0$' "$out" "a generation id validates"
  assert_match '^invalid=[1-9]' "$out" "a hostile string does not"
  assert_match '^init=0$' "$out" "manifest init"
  assert_match '^tabrow=[1-9]' "$out" "a value with a tab is refused"
  assert_match '^mode=-rw-------$' "$out" "the manifest is 0600"
  assert_match '^branch=feat/x y$' "$out" "a row reads back as data"
  assert_match '^images=unbound,localhost/unbound:20260927T101112Z-0123456789ab,abcdef0123456789;proxy,localhost/tor-haproxy:20260927T101112Z-0123456789ab,0123456789abcdef;$' "$out" "image rows read back"
  assert_match '^current=20260927T101112Z-0123456789ab$' "$out" "current reads back"
  assert_match '^badcurrent=[1-9]' "$out" "a malformed current is refused"
  assert_match '^badschema=[1-9]' "$out" "a manifest with another schema is refused"
  assert_match '^clean$' "$out" "nothing in the data was executed"
  assert_match '^retry_rc=125 retry_calls=3$' "$out" "BL-044 bash 3.2: a failed lookup is tried 3 times and keeps the command's status"
  assert_match '^retry_names=1$' "$out" "BL-044 bash 3.2: the last error names the image"
  assert_match '^other_rc=3 other_calls=1$' "$out" "BL-044 bash 3.2: another failure is not retried"
  assert_match '^ok_rc=0 ok_out=out-line$' "$out" "BL-044 bash 3.2: a pull's stdout passes through"
}

t_bash32_runs_the_mac_entrypoints() {
  # The macOS entrypoints run under /bin/bash 3.2: run each end to end, with
  # the same stubs, inside docker.io/library/bash:3.2 (--rm, no network). The
  # world is mounted read-only, copied to its own path inside the container
  # and run by an unprivileged user there (the entrypoints refuse root); the
  # results come back on stdout.
  local ep img=docker.io/library/bash:3.2 n=0
  if ! podman image exists "$img" 2>/dev/null; then
    fail "image $img is not available locally; the Bash 3.2 proof cannot run (pull it: podman pull $img)"
  fi
  ip_select
  assert_ne "" "$IP_EPS" "an entrypoint is selected (the case applies to some of them only)"
  for ep in $IP_EPS; do
    [ "$(ip_platform "$ep")" = macos ] || continue
    n=$((n + 1))
    (
      local out
      ip_env "$ep"
      # The image's own tools, not the host's.
      find "$IP_BIN" -type l ! -lname fakecmd -delete
      cat >"$IP_W/inner.sh" <<INNER
set -u
case "\$BASH_VERSION" in 3.2.*) ;; *) echo "not bash 3.2: \$BASH_VERSION"; exit 90 ;; esac
adduser -D -s /bin/sh tester >/dev/null 2>&1 || exit 91
mkdir -p "$IP_W" && cp -a /world/. "$IP_W/" && chown -R tester "$IP_W" || exit 92
su -s /bin/sh tester -c 'cd "$IP_W" && env -i HOME="$IP_HOME" USER=tester PATH="$IP_BIN:/usr/local/bin:/usr/bin:/bin" TMPDIR="$IP_W/tmp" XDG_STATE_HOME="$IP_HOME/.local/state" XDG_CONFIG_HOME="$IP_HOME/.config" FAKE="$FAKE" FAKE_LOG="$FAKE_LOG" FAKE_UNAME=Darwin FAKE_ARCH=arm64 bash "$IP_TREE/$ep.sh" socat >"$IP_W/out" 2>&1; echo "rc=\$?"'
sed 's/^/out: /' "$IP_W/out"
sed 's/^/log: /' "$FAKE_LOG"
g="\$(cat "$IP_STATE/current")"
sed 's/^/manifest: /' "$IP_STATE/generations/\$g/prepare.tsv"
INNER
      out="$(podman run --rm --network none --pull=never -v "$IP_W:/world:ro" "$img" bash /world/inner.sh 2>&1)"
      assert_match '^rc=0$' "$out" "$ep under bash 3.2: $out"
      assert_match '^manifest: variant	socat$' "$out" "$ep under bash 3.2: the manifest records the install"
      assert_match '^log: container run -d --name tor-socat --network dnsnet -c 1 -m 512M -v [^ ]*/\.local/state/nice-dns/tor-socat:/app/data -e TOR_BRIDGES=on -e BRIDGE1=obfs4 .* -e BRIDGE5=obfs4 .* docker\.io/sureserver/tor-socat:latest$' "$out" "$ep under bash 3.2: the bridges mode and every bridge reach the proxy, which keeps its Tor state"
      assert_match '^log: container build --no-cache --dns 1\.1\.1\.1 --build-arg BASE_IMAGE=unbound-base:[^ ]+ -t unbound:' "$out" "$ep under bash 3.2: images are built"
    ) || exit 1
  done
  [ "$n" -gt 0 ] || assert_eq 0 0 "no macOS entrypoint selected"
}

# ─────────── the helper's release asset (Sub-plan 5 Task 2.4) ───────────

# ip_asset_world <entrypoint>: a world (root steps take effect under
# FAKE_ROOT) whose tree pins a helper asset for this host in
# release/assets.lock; $FAKE/asset, a stand-in helper, holds the bytes the
# fake curl serves, IP_ASSET_SHA their sha256. A second argument pins
# another sha.
ip_asset_world() {
  local plat arch os
  dt_world "$1" "$(dt_fresh_state "$1")"
  if [ "$(ip_platform "$1")" = linux ]; then os=deb; else os=mac; fi
  ip_fake_helper "$FAKE/asset" "" "$os"
  IP_ASSET_SHA="$(sha256sum "$FAKE/asset" | cut -d' ' -f1)"
  if [ "$(ip_platform "$1")" = linux ]; then plat=linux arch=amd64; else plat=macos arch=arm64; fi
  printf 'schema\tnice-dns-assets-lock/1\nrelease\tv1.0.0\nasset\thelper\t%s\t%s\thttps://github.com/sureserverman/nice-dns/releases/download/v1.0.0/nice-dns-helper-%s-%s\t%s\n' \
    "$plat" "$arch" "$plat" "$arch" "${2:-$IP_ASSET_SHA}" >"$IP_TREE/release/assets.lock"
}

# ip_staged_helper: the helper file the current install's generation holds.
ip_staged_helper() { find "$IP_STATE/generations" -name nice-dns-helper -type f 2>/dev/null | head -n 1; }

t_helper_asset_good_sha_is_staged_and_installed() {
  local ep os
  for ep in install-deb install-mac; do
    ip_asset_world "$ep"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "$ep: the install: $IP_OUT"
    assert_match '^curl -fsSL https://github\.com/sureserverman/nice-dns/releases/download/v1\.0\.0/nice-dns-helper-' "$(cat "$FAKE_LOG")" "$ep: the asset is fetched"
    cmp -s "$FAKE/asset" "$(ip_staged_helper)" || fail "$ep: the generation holds the downloaded helper"
    if [ "$ep" = install-deb ]; then os=deb; else os=mac; fi
    assert_match "^sudo bash $IP_TREE/$os/root-ops install-helper $(ip_staged_helper)( |$)" "$(cat "$FAKE_LOG")" "$ep: and installs it"
    assert_not_match 'GUI actions needing root will not work' "$IP_OUT" "$ep: nothing to report"
    assert_match '^curl -fsSL https://github\.com/[^ ]+ -o .+\.part --proto =https --proto-redir =https --connect-timeout 30 --max-time 600 -w %\{remote_ip\} %\{time_total\}$' "$(cat "$FAKE_LOG")" "$ep: https only, and it cannot hang"
    # A reinstall with that helper in place fetches nothing.
    : >"$FAKE_LOG"; printf '%040d\n' 5 >"$FAKE/git_head"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "$ep: the reinstall: $IP_OUT"
    assert_eq "" "$(grep -E '^curl .*releases/download/' "$FAKE_LOG")" "$ep: the current helper is not fetched again"
  done
}

t_helper_asset_wrong_sha_is_refused_and_the_install_goes_on() {
  local ep
  for ep in install-deb install-mac; do
    ip_asset_world "$ep" "$(printf '%064d' 0)"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "$ep: the install goes on: $IP_OUT"
    assert_eq "" "$(ip_staged_helper)" "$ep: the mismatched file is not kept"
    assert_eq "" "$(find "$IP_STATE/generations" -name nice-dns-helper.part 2>/dev/null)" "$ep: nor its partial download"
    assert_eq "" "$(grep -E '^sudo bash [^ ]*/root-ops install-helper' "$FAKE_LOG")" "$ep: nothing is installed"
    assert_match "sha256 is not the one release/assets.lock pins; it was not installed: GUI actions needing root will not work until a reinstall with network" "$IP_OUT" "$ep: says why"
  done
}

# BL-021: with neither sha256sum nor shasum the installer could not hash the
# lock it records (an empty "sha256:" row) nor the assets it fetches. It now
# says the hash is unknown and stops before anything is installed.
t_an_asset_whose_hash_cannot_be_taken_is_not_installed_BL_021() {
  local ep
  for ep in install-deb install-mac; do
    ip_asset_world "$ep"
    rm -f "$IP_BIN/sha256sum" "$IP_BIN/shasum"
    ip_install "$ep" haproxy
    assert_nonzero "$IP_RC" "$ep: BL-021: the install stops: $IP_OUT"
    assert_match 'cannot take the sha256 of' "$IP_OUT" "$ep: BL-021: and says the hash is unknown"
    assert_eq "" "$(ip_staged_helper)" "$ep: BL-021: no helper is staged"
    assert_eq "" "$(grep -E '^sudo bash [^ ]*/root-ops install-helper' "$FAKE_LOG")" "$ep: BL-021: nothing is installed"
    ln -sf "$(command -v sha256sum)" "$IP_BIN/sha256sum"
  done
}

# BL-054: _nd_inst_route_probe read a lib/recovery.sh that failed to load as a
# route that did not resolve, and said nothing.
t_the_route_probe_reports_a_library_that_does_not_load_BL_054() {
  local out rc
  mkdir -p "$CASE_DIR/tree/lib"
  printf 'return 1\n' >"$CASE_DIR/tree/lib/recovery.sh"
  out="$(ND_INST_TREE="$CASE_DIR/tree" ND_INST_PLATFORM=linux bash -c '. "$1/lib/install.sh" && _nd_inst_route_probe' _ "$NICE_DNS_ROOT" 2>&1)"; rc=$?
  assert_nonzero "$rc" "BL-054: the probe fails: $out"
  assert_match 'cannot load .*/lib/recovery.sh' "$out" "BL-054: and says the library did not load"
  out="$(ND_INST_TREE="$CASE_DIR/tree" ND_INST_PLATFORM=linux ND_INST_PROBE_OPTIONAL=1 bash -c '. "$1/lib/install.sh" && _nd_inst_route_probe' _ "$NICE_DNS_ROOT" 2>&1)"; rc=$?
  assert_nonzero "$rc" "BL-054: an optional probe still fails on it: $out"
}

# BL-054 (Stage 2 gate, Tier-2 I2): seeding the route printed only the
# library's detail row, which a library that did not load never writes.
t_seeding_the_route_reports_a_library_that_does_not_load_BL_054() {
  local out rc
  mkdir -p "$CASE_DIR/tree/lib"
  printf 'return 1\n' >"$CASE_DIR/tree/lib/recovery.sh"
  out="$(ND_INST_TREE="$CASE_DIR/tree" ND_INST_PLATFORM=linux bash -c '. "$1/lib/install.sh" && nd_install_seed_route' _ "$NICE_DNS_ROOT" 2>&1)"; rc=$?
  assert_nonzero "$rc" "BL-054: the seed fails: $out"
  assert_match "cannot seed Unbound's route: nice-dns install: cannot load .*/lib/recovery.sh" "$out" "BL-054: and names the library that did not load"
}

# Outside defect (master OD-2), found by the Sub-plan 2 demo: after a
# reinstall from another branch, `status` read the update check cached for
# the commit installed before as `current`.
t_an_install_drops_an_update_check_of_another_commit() {
  local ep c d
  for ep in install-deb install-mac; do
    dt_world "$ep" "$(dt_fresh_state "$ep")"
    if [ "$(ip_platform "$ep")" = linux ]; then d="$IP_HOME/.local/state/nice-dns/controller"; else d="$IP_HOME/Library/Application Support/nice-dns/controller"; fi
    mkdir -p "$d"; c="$d/update-check.tsv"
    printf 'schema\tnice-dns-update-check/1\nchecked_at\t1\nbranch\tmain\nlocal_commit\t%040d\nremote_commit\t%040d\nresult\tcurrent\n' 1 1 >"$c"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "$ep: the install: $IP_OUT"
    assert_no_path "$c" "$ep: a check made for another commit is dropped"
  done
}

t_helper_asset_lookup_failures_are_retried_three_times() {
  # Two failed lookups, then the download: the helper is staged.
  ip_asset_world install-deb
  printf '6\n6\n0\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "two lookups fail: $IP_OUT"
  assert_eq 3 "$(grep -c '^curl -fsSL https://github\.com/' "$FAKE_LOG")" "two lookups fail: three attempts"
  assert_eq 2 "$(grep -c '^sleep 20$' "$FAKE_LOG")" "two lookups fail: 20 s apart"
  cmp -s "$FAKE/asset" "$(ip_staged_helper)" || fail "two lookups fail: then the helper is staged"
  # Three failed lookups: the install goes on without it, and its last lines say so.
  ip_asset_world install-deb
  printf '6\n6\n6\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "three lookups fail: the install goes on: $IP_OUT"
  assert_eq 3 "$(grep -c '^curl -fsSL https://github\.com/' "$FAKE_LOG")" "three lookups fail: three attempts, no more"
  assert_eq "" "$(ip_staged_helper)" "three lookups fail: no helper"
  assert_match 'download failed \(curl exit 6\): GUI actions needing root will not work until a reinstall with network' "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "three lookups fail: the summary says so"
  # Another failure (here: not found) is not retried.
  ip_asset_world install-deb
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "not found: the install goes on: $IP_OUT"
  assert_eq 1 "$(grep -c '^curl -fsSL https://github\.com/' "$FAKE_LOG")" "not found: one attempt"
}

# BL-067: a connect that fails once (curl exit 7, twice on mint) is tried
# again like a failed lookup, and the helper is staged.
t_helper_asset_connect_failure_is_retried_BL_067() {
  ip_asset_world install-deb
  : >"$FAKE/instant_retry"
  printf '7\n0\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "BL-067 helper, one connect fails: $IP_OUT"
  assert_eq 2 "$(grep -c '^curl -fsSL https://github\.com/' "$FAKE_LOG")" "BL-067 helper: two attempts"
  assert_eq 1 "$(grep -c '^sleep 20$' "$FAKE_LOG")" "BL-067 helper: 20 s apart"
  cmp -s "$FAKE/asset" "$(ip_staged_helper)" || fail "BL-067 helper: then the helper is staged: $IP_OUT"
  assert_not_match 'GUI actions needing root will not work' "$IP_OUT" "BL-067 helper: nothing to report"
}

# ─────────── the GUI's release asset (Sub-plan 6 Task 2.1) ───────────

IP_GUI_URL=https://github.com/sureserverman/nice-dns/releases/download/v1.1.0/nice-dns-gui-linux-amd64.tar.gz

# ip_gui_world [sha] [good|dead|extra|link|hardlink]: an install-deb world whose lock
# pins a GUI asset for linux/amd64 (and no helper);
# $FAKE/assets/nice-dns-gui-linux-amd64.tar.gz is a stand-in tarball: good
# (a program that answers --version), dead (one whose libraries are missing),
# extra (a fourth file) or link (the icon is a symlink). IP_GUI_SHA is its
# sha256; a first argument pins another.
ip_gui_world() {
  local t
  dt_world install-deb "$(dt_fresh_state install-deb)"
  t="$FAKE/gui-src"
  rm -rf "$t"; mkdir -p "$t" "$FAKE/assets"
  if [ "${2:-good}" = dead ]; then
    printf '#!/bin/sh\necho "nice-dns-gui: error while loading shared libraries: libadwaita-1.so.0" >&2\nexit 127\n' >"$t/nice-dns-gui"
  else
    # shellcheck disable=SC2016  # expanded by the stand-in
    printf '#!/bin/sh\n[ "$1" = --version ] && { echo "nice-dns-gui 0.1.0"; exit 0; }\nexit 0\n' >"$t/nice-dns-gui"
  fi
  chmod 755 "$t/nice-dns-gui"
  cp "$NICE_DNS_ROOT/gui/share/nice-dns.desktop" "$NICE_DNS_ROOT/gui/share/icons/nice-dns-256.png" "$t/"
  case "${2:-good}" in
    extra) echo x >"$t/extra" ;;
    link) rm "$t/nice-dns-256.png"; ln -s /etc/passwd "$t/nice-dns-256.png" ;;
    hardlink) rm "$t/nice-dns-256.png"; ln "$t/nice-dns-gui" "$t/nice-dns-256.png" ;;
  esac
  (cd "$t" && tar -czf "$FAKE/assets/nice-dns-gui-linux-amd64.tar.gz" -- *)
  IP_GUI_SHA="$(sha256sum "$FAKE/assets/nice-dns-gui-linux-amd64.tar.gz" | cut -d' ' -f1)"
  printf 'schema\tnice-dns-assets-lock/1\nrelease\tv1.1.0\nasset\tgui\tlinux\tamd64\t%s\t%s\n' "$IP_GUI_URL" "${1:-$IP_GUI_SHA}" >"$IP_TREE/release/assets.lock"
}

ip_gui_paths() {
  IP_GUI_BIN="$IP_HOME/.local/bin/nice-dns-gui"
  IP_GUI_DESK="$IP_HOME/.local/share/applications/nice-dns.desktop"
  IP_GUI_ICON="$IP_HOME/.local/share/icons/hicolor/256x256/apps/nice-dns.png"
  IP_GUI_DIR="$IP_HOME/.local/share/nice-dns/gui"
}

ip_gui_absent() {
  ip_gui_paths
  assert_no_path "$IP_GUI_BIN" "$1: no program"
  assert_no_path "$IP_GUI_DESK" "$1: no launcher"
  assert_no_path "$IP_GUI_ICON" "$1: no icon"
  assert_no_path "$IP_GUI_DIR" "$1: no GUI files"
}

t_gui_asset_good_sha_is_published_and_uninstall_removes_it() {
  ip_gui_world
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  assert_match "^curl -fsSL ${IP_GUI_URL//./\\.} -o .+\\.part --proto =https --proto-redir =https --connect-timeout 30 --max-time 600 -w %\\{remote_ip\\} %\\{time_total\\}$" "$(cat "$FAKE_LOG")" "the asset is fetched, https only, bounded"
  ip_gui_paths
  [ -x "$IP_GUI_BIN" ] || fail "the program is published: $IP_OUT"
  cmp -s "$FAKE/gui-src/nice-dns-gui" "$IP_GUI_BIN" || fail "the program is the asset's"
  assert_eq "Exec=$IP_GUI_BIN" "$(grep '^Exec=' "$IP_GUI_DESK")" "the launcher runs the published program"
  assert_eq "Icon=nice-dns" "$(grep '^Icon=' "$IP_GUI_DESK")" "and names the icon"
  cmp -s "$NICE_DNS_ROOT/gui/share/icons/nice-dns-256.png" "$IP_GUI_ICON" || fail "the icon is in the user's hicolor theme"
  assert_eq "nice-dns-256.png nice-dns-gui nice-dns.desktop published.tsv " "$(cd "$IP_GUI_DIR" && printf '%s\n' * | LC_ALL=C sort | tr '\n' ' ')" "the shipped files are kept, with where they went"
  assert_eq "Name=nice-dns" "$(grep '^Name=' "$IP_GUI_DESK")" "the launcher shows nice-dns"
  assert_eq "" "$(find "$IP_STATE/generations" -name 'nice-dns-gui.tar.gz' 2>/dev/null)" "the published tarball is not kept"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" -maxdepth 1 -name '.gui.*')" "no staging directory is left"
  assert_match "The nice-dns window: open nice-dns from the applications menu, or run $IP_GUI_BIN" "$IP_OUT" "the summary names the GUI"
  assert_not_match 'GUI not installed' "$IP_OUT" "and reports nothing missing"
  if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$IP_GUI_DESK" || fail "the installed launcher validates"
  fi
  ip_install install-deb uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  ip_gui_absent "after the uninstall"
}

t_gui_asset_wrong_sha_publishes_nothing_and_the_install_goes_on() {
  ip_gui_world "$(printf '%064d' 0)"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install goes on: $IP_OUT"
  ip_gui_absent "a mismatched asset"
  assert_eq "" "$(find "$IP_STATE/generations" -name 'nice-dns-gui.tar.gz*' 2>/dev/null)" "nor is it kept"
  assert_match "sha256 is not the one release/assets.lock pins; it was not installed: GUI not installed; reinstall with network to add it" "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "the last lines say why"
}

t_gui_asset_download_failure_and_no_asset_say_so() {
  ip_gui_world
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "a failed download: the install goes on: $IP_OUT"
  ip_gui_absent "a failed download"
  assert_match 'nice-dns-gui download failed \(curl exit 22\): GUI not installed; reinstall with network to add it' "$IP_OUT" "a failed download says so"
  ip_gui_world
  printf 'schema\tnice-dns-assets-lock/1\nrelease\tnone\n' >"$IP_TREE/release/assets.lock"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "no asset: the install goes on: $IP_OUT"
  ip_gui_absent "no asset"
  assert_match 'No nice-dns-gui release asset for linux/amd64 in release/assets.lock: GUI not installed' "$IP_OUT" "no asset says so"
}

# BL-067: the GUI fetch failed twice on mint with curl exit 7 (a failed
# connect, github.com resolved). One failed connect is tried again and the
# GUI is installed; three leave the install green without it, and the note
# carries curl's own line: the address it tried and how long the connect
# took. curl 8.5 prints no %{remote_ip} after a failed connect, so the
# address comes from that line. Another failure (22) is not retried.
t_gui_asset_connect_failure_is_retried_and_named_BL_067() {
  local last
  ip_gui_world
  : >"$FAKE/instant_retry"
  printf '7\n0\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "BL-067 one connect fails: $IP_OUT"
  assert_eq 2 "$(grep -c "^curl -fsSL ${IP_GUI_URL//./\\.} " "$FAKE_LOG")" "BL-067 one connect fails: two attempts"
  assert_eq 1 "$(grep -c '^sleep 20$' "$FAKE_LOG")" "BL-067 one connect fails: 20 s apart"
  ip_gui_paths
  [ -x "$IP_GUI_BIN" ] || fail "BL-067 one connect fails: the GUI is installed: $IP_OUT"
  assert_not_match 'GUI not installed' "$IP_OUT" "BL-067 one connect fails: nothing missing"

  ip_gui_world
  : >"$FAKE/instant_retry"
  printf '7\n7\n7\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "BL-067 every connect fails: the install goes on: $IP_OUT"
  assert_eq 3 "$(grep -c "^curl -fsSL ${IP_GUI_URL//./\\.} " "$FAKE_LOG")" "BL-067 every connect fails: three attempts, no more"
  ip_gui_absent "BL-067 every connect fails"
  last="$(printf '%s\n' "$IP_OUT" | tail -n 3)"
  assert_match 'nice-dns-gui download failed \(curl exit 7\): GUI not installed; reinstall with network to add it' "$last" "BL-067 every connect fails: the last lines say so"
  assert_match 'Failed to connect to github\.com port 443 after [0-9]+ ms' "$last" "BL-067 every connect fails: the note names the address tried and the connect time"
  assert_match 'Last try: .*[0-9]+\.[0-9]+ s' "$last" "BL-067 every connect fails: and how long the try took"

  ip_gui_world
  : >"$FAKE/instant_retry"
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "BL-067 not found: the install goes on: $IP_OUT"
  assert_eq 1 "$(grep -c "^curl -fsSL ${IP_GUI_URL//./\\.} " "$FAKE_LOG")" "BL-067 not found: one attempt"
}

t_gui_asset_that_does_not_start_or_holds_more_is_not_published() {
  local kind
  for kind in dead extra link hardlink; do
    ip_gui_world "" "$kind"
    ip_install install-deb haproxy
    assert_rc 0 "$IP_RC" "$kind: the install goes on: $IP_OUT"
    ip_gui_absent "$kind"
    assert_match 'GUI not installed' "$IP_OUT" "$kind: says so"
    assert_not_match 'reinstall with network' "$(grep 'GUI not installed' <<<"$IP_OUT")" "$kind: and does not blame the network"
    assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" -maxdepth 1 -name '.gui.*' 2>/dev/null)" "$kind: no staging directory is left"
    case "$kind" in
      dead) assert_match 'does not start on this host \(nice-dns-gui: error while loading shared libraries.*it needs GTK 4\.14 and libadwaita 1\.5' "$IP_OUT" "dead: the reason is the loader's, and what it needs" ;;
      *) assert_match 'asset does not hold just its three files' "$IP_OUT" "$kind: the reason" ;;
    esac
  done
}

t_gui_reinstall_replaces_the_earlier_copy() {
  ip_gui_world
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  ip_gui_paths
  echo '# earlier' >>"$IP_GUI_BIN"
  # A publish cut off between its renames: the earlier copy aside, a partial new one.
  mv "$IP_GUI_DIR" "$IP_HOME/.local/share/nice-dns/.gui.old.123"
  mkdir "$IP_HOME/.local/share/nice-dns/.gui.new.124"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the reinstall: $IP_OUT"
  cmp -s "$FAKE/gui-src/nice-dns-gui" "$IP_GUI_BIN" || fail "the reinstall publishes the asset's program again"
  assert_file "$IP_GUI_DIR/nice-dns-gui" "the GUI's files are back in place"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" -maxdepth 1 -name '.gui.*')" "no leftovers"
}

t_gui_a_cut_off_publish_is_restored_even_when_the_next_fetch_fails() {
  ip_gui_world
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  ip_gui_paths
  mv "$IP_GUI_DIR" "$IP_HOME/.local/share/nice-dns/.gui.old.123"
  printf '%040d\n' 5 >"$FAKE/git_head"
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "a reinstall whose download fails: $IP_OUT"
  assert_file "$IP_GUI_DIR/nice-dns-gui" "the earlier copy set aside is back"
  assert_file "$IP_GUI_DIR/published.tsv" "with its record"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" -maxdepth 1 -name '.gui.*')" "no leftovers"
}

t_gui_a_reinstall_under_another_xdg_data_home_leaves_no_second_launcher() {
  local xdg
  ip_gui_world
  xdg="$IP_HOME/.xdg-data"
  IP_XDG_DATA_HOME="$xdg" ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install with XDG_DATA_HOME: $IP_OUT"
  assert_file "$xdg/applications/nice-dns.desktop" "the launcher is under XDG_DATA_HOME"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the reinstall without it: $IP_OUT"
  ip_gui_paths
  assert_file "$IP_GUI_DESK" "the launcher is in the default place now"
  assert_no_path "$xdg/applications/nice-dns.desktop" "the earlier launcher is gone"
  assert_no_path "$xdg/icons/hicolor/256x256/apps/nice-dns.png" "and the earlier icon"
  # A record naming a relative or foreign path removes nothing.
  printf 'launcher\t../x/applications/nice-dns.desktop\nicon\t%s\n' "$IP_HOME/keep.png" >>"$IP_GUI_DIR/published.tsv"
  echo keep >"$IP_HOME/keep.png"
  ip_install install-deb uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  assert_file "$IP_HOME/keep.png" "a path that is not the icon's is never removed"
  ip_gui_absent "after the uninstall"
}

t_gui_a_reinstall_that_cannot_fetch_keeps_the_earlier_gui() {
  ip_gui_world
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  ip_gui_paths
  printf '%040d\n' 5 >"$FAKE/git_head"
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "a reinstall whose download fails: $IP_OUT"
  cmp -s "$FAKE/gui-src/nice-dns-gui" "$IP_GUI_BIN" || fail "the earlier program stays"
  assert_file "$IP_GUI_DESK" "the earlier launcher stays"
  assert_file "$IP_GUI_ICON" "and the icon"
  assert_match 'GUI not installed; reinstall with network to add it' "$IP_OUT" "it says the new one was not installed"
}

t_gui_launcher_under_xdg_data_home_is_removed_by_an_uninstall_without_it() {
  local xdg
  ip_gui_world
  xdg="$IP_HOME/.xdg-data"
  IP_XDG_DATA_HOME="$xdg" ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install with XDG_DATA_HOME: $IP_OUT"
  assert_file "$xdg/applications/nice-dns.desktop" "the launcher is where desktops look"
  assert_file "$xdg/icons/hicolor/256x256/apps/nice-dns.png" "and the icon"
  assert_file "$IP_HOME/.local/share/nice-dns/gui/nice-dns-gui" "the GUI's files sit beside the kept source"
  ip_install install-deb uninstall
  assert_rc 0 "$IP_RC" "an uninstall without it: $IP_OUT"
  assert_no_path "$xdg/applications/nice-dns.desktop" "the launcher is gone"
  assert_no_path "$xdg/icons/hicolor/256x256/apps/nice-dns.png" "the icon is gone"
  assert_no_path "$IP_HOME/.local/share/nice-dns" "nothing is left beside the source"
}

# Another program's icon-theme.cache in the user's hicolor hid the icon: GTK
# trusts a cache no older than the theme dir, and it did not list nice-dns.
t_gui_icon_refreshes_a_stale_user_icon_cache() {
  local h extra
  ip_gui_world
  ip_gui_paths
  h="$IP_HOME/.local/share/icons/hicolor"
  mkdir -p "$h"
  echo stale >"$h/icon-theme.cache"
  touch -d '2026-01-01 00:00' "$h/icon-theme.cache" "$h"
  extra="$IP_W/extra-bin"
  mkdir -p "$extra"
  # shellcheck disable=SC2016  # expanded by the stand-in
  printf '#!/bin/sh\nprintf "gtk-update-icon-cache %%s\\n" "$*" >>"$FAKE_LOG"\n' >"$extra/gtk-update-icon-cache"
  chmod 755 "$extra/gtk-update-icon-cache"
  IP_PATH_EXTRA="$extra" ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  assert_file "$IP_GUI_ICON" "the icon is published"
  assert_eq 1 "$(grep -cxF "gtk-update-icon-cache -q -f -t $h" "$FAKE_LOG")" "the stale cache is rebuilt once"

  ip_install install-deb uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  rm -f "$h/icon-theme.cache"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install without a cache: $IP_OUT"
  assert_no_path "$h/icon-theme.cache" "no cache is made where there was none"

  echo stale >"$h/icon-theme.cache"
  touch -d '2026-01-01 00:00' "$h/icon-theme.cache" "$h"
  printf '%040d\n' 6 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install without the cache tool: $IP_OUT"
  [ "$h" -nt "$h/icon-theme.cache" ] || fail "without the tool the theme dir is newer than the cache, so GTK drops it"
}

# ─────────── the macOS GUI's release asset (Sub-plan 7 Task 2.1) ───────────

IP_GUI_MAC_URL=https://github.com/sureserverman/nice-dns/releases/download/v1.2.0/nice-dns-gui-macos-arm64.zip

# ip_gui_mac_world [sha] [good|dead|extra|link]: an install-mac world whose
# lock pins a GUI asset for macos/arm64 (and no helper);
# $FAKE/assets/nice-dns-gui-macos-arm64.zip is a stand-in for the zip the
# release job makes with `ditto -c -k --keepParent` (a tar archive the fake
# ditto unpacks) holding nice-dns.app: good (its program answers --version),
# dead (it does not start), extra (a second top-level entry) or link (a
# symlink inside the bundle). IP_GUI_MAC_SHA is its sha256; a first argument
# pins another.
ip_gui_mac_world() {
  local t a
  dt_world install-mac "$(dt_fresh_state install-mac)"
  t="$FAKE/gui-mac-src" a="$FAKE/gui-mac-src/nice-dns.app"
  rm -rf "$t"; mkdir -p "$a/Contents/MacOS" "$a/Contents/Resources/NiceDNS_NiceDNSKit.bundle" "$FAKE/assets"
  if [ "${2:-good}" = dead ]; then
    printf '#!/bin/sh\necho "dyld: Library not loaded: /usr/lib/swift/libswiftCore.dylib" >&2\nexit 134\n' >"$a/Contents/MacOS/NiceDNSGUI"
  else
    # shellcheck disable=SC2016  # expanded by the stand-in
    printf '#!/bin/sh\n[ "$1" = --version ] && { echo "nice-dns-gui 1.2.0"; exit 0; }\nexit 0\n' >"$a/Contents/MacOS/NiceDNSGUI"
  fi
  chmod 755 "$a/Contents/MacOS/NiceDNSGUI"
  echo '<plist/>' >"$a/Contents/Info.plist"
  cp "$NICE_DNS_ROOT/gui/share/actions.tsv" "$a/Contents/Resources/NiceDNS_NiceDNSKit.bundle/"
  case "${2:-good}" in
    extra) echo x >"$t/extra" ;;
    link) ln -s /etc/passwd "$a/Contents/Resources/passwd" ;;
  esac
  (cd "$t" && tar -cf "$FAKE/assets/nice-dns-gui-macos-arm64.zip" -- *)
  IP_GUI_MAC_SHA="$(sha256sum "$FAKE/assets/nice-dns-gui-macos-arm64.zip" | cut -d' ' -f1)"
  printf 'schema\tnice-dns-assets-lock/1\nrelease\tv1.2.0\nasset\tgui\tmacos\tarm64\t%s\t%s\n' "$IP_GUI_MAC_URL" "${1:-$IP_GUI_MAC_SHA}" >"$IP_TREE/release/assets.lock"
  IP_GUI_APP="$IP_HOME/Applications/nice-dns.app"
}

ip_gui_mac_absent() {
  assert_no_path "$IP_GUI_APP" "$1: no app in ~/Applications"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" "$IP_HOME/Applications" -maxdepth 1 -name '.gui.*' 2>/dev/null)" "$1: no staging directory is left"
}

t_gui_mac_asset_good_sha_lands_the_app_and_uninstall_removes_it() {
  ip_gui_mac_world
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  assert_match "^curl -fsSL ${IP_GUI_MAC_URL//./\\.} -o .+\\.part --proto =https --proto-redir =https --connect-timeout 30 --max-time 600 -w %\\{remote_ip\\} %\\{time_total\\}$" "$(cat "$FAKE_LOG")" "the zip is fetched, https only, bounded"
  cmp -s "$FAKE/gui-mac-src/nice-dns.app/Contents/MacOS/NiceDNSGUI" "$IP_GUI_APP/Contents/MacOS/NiceDNSGUI" || fail "the app is in ~/Applications: $IP_OUT"
  assert_file "$IP_GUI_APP/Contents/Resources/NiceDNS_NiceDNSKit.bundle/actions.tsv" "with its action table"
  assert_match '^ditto -x -k .+/nice-dns-gui\.zip .+$' "$(cat "$FAKE_LOG")" "the zip is unpacked with ditto"
  assert_match '^xattr -dr com\.apple\.quarantine .+/nice-dns\.app$' "$(cat "$FAKE_LOG")" "the quarantine is stripped from the whole bundle"
  assert_eq "" "$(grep -n 'xattr -dr com.apple.quarantine' "$FAKE_LOG" | grep -F "$IP_GUI_APP" || true)" "before the bundle is in place, not after"
  assert_eq "" "$(find "$IP_STATE/generations" -name 'nice-dns-gui.zip*' 2>/dev/null)" "the published zip is not kept"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" "$IP_HOME/Applications" -maxdepth 1 -name '.gui.*' 2>/dev/null)" "no staging directory is left"
  assert_match "The nice-dns menu-bar app: open $IP_GUI_APP" "$IP_OUT" "the summary names the app"
  assert_not_match 'GUI not installed' "$IP_OUT" "and reports nothing missing"
  ip_install install-mac uninstall
  assert_rc 0 "$IP_RC" "the uninstall: $IP_OUT"
  ip_gui_mac_absent "after the uninstall"
  assert_eq "" "$(find "$IP_HOME/Applications" -mindepth 1 2>/dev/null)" "nothing else of it in ~/Applications"
}

t_gui_mac_asset_wrong_sha_lands_nothing_and_the_install_goes_on() {
  ip_gui_mac_world "$(printf '%064d' 0)"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the install goes on: $IP_OUT"
  ip_gui_mac_absent "a mismatched zip"
  assert_eq "" "$(find "$IP_STATE/generations" -name 'nice-dns-gui.zip*' 2>/dev/null)" "nor is it kept"
  assert_eq "" "$(grep -E '^(ditto|xattr) ' "$FAKE_LOG" || true)" "nothing is unpacked"
  assert_match "sha256 is not the one release/assets.lock pins; it was not installed: GUI not installed; reinstall with network to add it" "$(printf '%s\n' "$IP_OUT" | tail -n 3)" "the last lines say why"
}

t_gui_mac_asset_download_failure_and_no_asset_say_so() {
  ip_gui_mac_world
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "a failed download: $IP_OUT"
  ip_gui_mac_absent "a failed download"
  assert_match 'nice-dns-gui download failed \(curl exit 22\): GUI not installed; reinstall with network to add it' "$IP_OUT" "a failed download says so"
  ip_gui_mac_world
  printf 'schema\tnice-dns-assets-lock/1\nrelease\tv1.2.0\n' >"$IP_TREE/release/assets.lock"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "no asset: $IP_OUT"
  ip_gui_mac_absent "no asset"
  assert_match 'No nice-dns-gui release asset for macos/arm64 in release/assets.lock: GUI not installed' "$IP_OUT" "no asset says so"
}

t_gui_mac_asset_that_does_not_start_or_holds_more_is_not_landed() {
  local kind
  for kind in dead extra link; do
    ip_gui_mac_world "" "$kind"
    ip_install install-mac haproxy
    assert_rc 0 "$IP_RC" "$kind: the install goes on: $IP_OUT"
    ip_gui_mac_absent "$kind"
    assert_match 'GUI not installed' "$IP_OUT" "$kind: says so"
    assert_not_match 'reinstall with network' "$(grep 'GUI not installed' <<<"$IP_OUT")" "$kind: and does not blame the network"
    case "$kind" in
      dead) assert_match 'does not start on this host \(dyld: Library not loaded.*exit 134\)' "$IP_OUT" "dead: the reason is the loader's" ;;
      *) assert_match 'does not hold just nice-dns\.app' "$IP_OUT" "$kind: names what is wrong" ;;
    esac
  done
}

t_gui_mac_reinstall_replaces_the_app_and_keeps_it_when_it_cannot() {
  ip_gui_mac_world
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  echo '# earlier' >>"$IP_GUI_APP/Contents/MacOS/NiceDNSGUI"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the reinstall: $IP_OUT"
  cmp -s "$FAKE/gui-mac-src/nice-dns.app/Contents/MacOS/NiceDNSGUI" "$IP_GUI_APP/Contents/MacOS/NiceDNSGUI" || fail "the reinstall lands the asset's app again"
  # A reinstall whose download fails keeps the app in place.
  echo '# earlier' >>"$IP_GUI_APP/Contents/MacOS/NiceDNSGUI"
  printf '%040d\n' 6 >"$FAKE/git_head"
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "a reinstall whose download fails: $IP_OUT"
  assert_match '# earlier' "$(cat "$IP_GUI_APP/Contents/MacOS/NiceDNSGUI")" "the earlier app stays"
  # A failed install publishes nothing: the earlier app stays.
  printf '%040d\n' 7 >"$FAKE/git_head"
  : >"$FAKE/never_ready"
  ip_install install-mac haproxy
  rm -f "$FAKE/never_ready"
  [ "$IP_RC" != 0 ] || fail "the injected readiness failure did not fail the install: $IP_OUT"
  assert_match '# earlier' "$(cat "$IP_GUI_APP/Contents/MacOS/NiceDNSGUI")" "a rolled-back install keeps the earlier app"
  # A publish cut off between its two renames: the next install puts it back.
  mkdir -p "$IP_HOME/.local/share/nice-dns"
  mv "$IP_GUI_APP" "$IP_HOME/.local/share/nice-dns/.gui.old.123"
  printf '%040d\n' 8 >"$FAKE/git_head"
  printf '22\n' >"$FAKE/asset_rcs"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "after a cut-off publish: $IP_OUT"
  assert_match '# earlier' "$(cat "$IP_GUI_APP/Contents/MacOS/NiceDNSGUI")" "the app set aside is back"
  assert_eq "" "$(find "$IP_HOME/.local/share/nice-dns" -maxdepth 1 -name '.gui.*')" "no leftovers"
}

# A set-aside earlier copy that cannot be put back (Stage 2 gate round 1):
# here the destination is a dangling symlink, which a directory cannot be
# renamed onto. The set-aside copy is the only one left: it is kept, and the
# install says where.
t_gui_a_set_aside_copy_that_cannot_go_back_is_kept() {
  ip_gui_world
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  ip_gui_paths
  mv "$IP_GUI_DIR" "$IP_HOME/.local/share/nice-dns/.gui.old.123"
  ln -s "$IP_HOME/nowhere" "$IP_GUI_DIR"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the reinstall goes on: $IP_OUT"
  assert_file "$IP_HOME/.local/share/nice-dns/.gui.old.123/nice-dns-gui" "the set-aside copy is kept"
  assert_match 'set aside at .*\.gui\.old\.123 could not be put back' "$IP_OUT" "and the install says where it is"
}

t_gui_mac_a_set_aside_app_that_cannot_go_back_is_kept() {
  ip_gui_mac_world
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  mkdir -p "$IP_HOME/.local/share/nice-dns"
  mv "$IP_GUI_APP" "$IP_HOME/.local/share/nice-dns/.gui.old.123"
  ln -s "$IP_HOME/nowhere" "$IP_GUI_APP"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-mac haproxy
  assert_rc 0 "$IP_RC" "the reinstall goes on: $IP_OUT"
  assert_file "$IP_HOME/.local/share/nice-dns/.gui.old.123/Contents/MacOS/NiceDNSGUI" "the set-aside app is kept"
  assert_match 'set aside at .*\.gui\.old\.123 could not be put back' "$IP_OUT" "and the install says where it is"
}

t_source_a_set_aside_copy_that_cannot_go_back_is_kept() {
  local src
  dt_world install-deb "$(dt_fresh_state install-deb)"
  ip_install install-deb haproxy
  assert_rc 0 "$IP_RC" "the install: $IP_OUT"
  src="$IP_HOME/.local/share/nice-dns/source"
  mv "$src" "$IP_HOME/.local/share/nice-dns/.source.cut.old"
  ln -s "$IP_HOME/nowhere" "$src"
  printf '%040d\n' 5 >"$FAKE/git_head"
  ip_install install-deb haproxy
  assert_file "$IP_HOME/.local/share/nice-dns/.source.cut.old/lib/install.sh" "the set-aside source is kept: $IP_OUT"
  assert_match 'set aside at .*\.source\.cut\.old could not be put back' "$IP_OUT" "and the install says where it is"
}

# ─────────── a failed name lookup in a pull or the clone (BL-044) ───────────

# BL-044: an upgrade over a legacy stack pulls through the stack it replaces,
# whose first lookup of a new name often fails; podman pull does not retry a
# failed lookup. Each pull, and the clone, is tried again on one, 3 tries in
# all, 20 s apart; any other failure is not retried. Nothing running is
# touched (DEC-018: still preparation).
ip_pulls() { grep -cE '^(podman pull|container image pull) ' "$FAKE_LOG"; }
ip_pulled_refs() { grep -E '^(podman pull|container image pull) ' "$FAKE_LOG" | awk '{ print $NF }' | LC_ALL=C sort -u | grep -c .; }

t_pulls_retry_a_failed_lookup_BL_044() {
  local ep n
  for ep in install-deb install-mac; do
    ip_env "$ep"
    : >"$FAKE/instant_retry"; : >"$FAKE/pull_lookup_once"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "BL-044 $ep: each name's first lookup fails: $IP_OUT"
    n="$(ip_pulled_refs)"
    assert_ne 0 "$n" "BL-044 $ep: images were pulled"
    assert_eq "$((2 * n))" "$(ip_pulls)" "BL-044 $ep: two calls per image"
    assert_match 'the name lookup failed; trying again in 20 s \(2 of 3\)' "$IP_OUT" "BL-044 $ep: says it tries again"

    ip_env "$ep"
    : >"$FAKE/instant_retry"; : >"$FAKE/pull_lookup_always"
    ip_install "$ep" haproxy
    assert_nonzero "$IP_RC" "BL-044 $ep: every lookup fails: the install stops: $IP_OUT"
    assert_eq 3 "$(ip_pulls)" "BL-044 $ep: every lookup fails: three calls, then it stops"
    assert_match 'could not pull docker\.io/[^ ]+: its registry name did not resolve in 3 tries' "$IP_OUT" "BL-044 $ep: the message names the registry"
    ip_assert_untouched "BL-044 $ep every lookup fails"
    assert_no_path "$IP_STATE/current" "BL-044 $ep: nothing is marked current"

    ip_env "$ep"
    : >"$FAKE/instant_retry"; : >"$FAKE/pull_manifest_unknown"
    ip_install "$ep" haproxy
    assert_nonzero "$IP_RC" "BL-044 $ep: manifest unknown: the install stops: $IP_OUT"
    assert_eq 1 "$(ip_pulls)" "BL-044 $ep: manifest unknown is not retried"
  done
}

t_clone_retries_a_failed_lookup_BL_044() {
  local ep
  for ep in install-deb install-deb-hardened install-mac install-mac-hardened; do
    ip_env "$ep"
    : >"$FAKE/instant_retry"; : >"$FAKE/clone_lookup_once"
    mkdir -p "$IP_W/solo" && cp "$IP_TREE/$ep.sh" "$IP_W/solo/"
    ip_run "$IP_W/solo/$ep.sh" haproxy dev
    assert_rc 0 "$IP_RC" "BL-044 $ep: the clone's first lookup fails: $IP_OUT"
    assert_eq 2 "$(grep -c '^git clone' "$FAKE_LOG")" "BL-044 $ep: the clone is tried again"
    assert_eq clone "$(ip_row "$(ip_manifest "$(ip_gen_current)")" source_origin)" "BL-044 $ep: and installs from it"
  done
}

# ─────────── old generation records (BL-061) ───────────

# BL-061: mint held 191 generation directories; the prune removed their
# images and kept the directories for ever. A finish now keeps the running
# generation, its rollback and the 5 newest others; older pruned ones go.
# The two kept for the stack stay even when they are the oldest; a symlink
# in the directory is not a generation of ours and is left alone.
t_old_generation_directories_are_removed_BL_061() {
  local ep g1 g2 i gens d
  for ep in install-deb install-mac; do
    ip_env "$ep"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "BL-061 $ep 1: $IP_OUT"
    g1="$(ip_gen_current)"
    gens="$IP_STATE/generations"
    # Seven older installs whose images were pruned long ago, dated after
    # the two the stack keeps, so those two are the oldest.
    for i in 1 2 3 4 5 6 7; do
      d="$gens/2099010${i}T000000Z-aaaaaaaaaaaa"
      mkdir -p "$d" && cp "$gens/$g1/prepare.tsv" "$d/" && : >"$d/pruned"
    done
    mkdir -p "$IP_W/elsewhere"; ln -s "$IP_W/elsewhere" "$gens/20990109T000000Z-bbbbbbbbbbbb"
    printf 'aaaaaaaaaaaabbbbbbbbbbbbccccccccccccdddd\n' >"$FAKE/git_head"
    ip_install "$ep" haproxy
    assert_rc 0 "$IP_RC" "BL-061 $ep 2: $IP_OUT"
    g2="$(ip_gen_current)"
    assert_eq 7 "$(find "$gens" -mindepth 1 -maxdepth 1 -type d | grep -c .)" "BL-061 $ep: 9 generations leave 7"
    assert_file "$gens/$g2/prepare.tsv" "BL-061 $ep: the running generation stays"
    assert_file "$gens/$g1/prepare.tsv" "BL-061 $ep: its rollback stays, though older"
    for i in 3 4 5 6 7; do assert_file "$gens/2099010${i}T000000Z-aaaaaaaaaaaa/pruned" "BL-061 $ep: one of the 5 newest others stays ($i)"; done
    for i in 1 2; do assert_no_path "$gens/2099010${i}T000000Z-aaaaaaaaaaaa" "BL-061 $ep: an older one goes ($i)"; done
    [ -L "$gens/20990109T000000Z-bbbbbbbbbbbb" ] || fail "BL-061 $ep: a symlink is left alone"
    [ -d "$IP_W/elsewhere" ] || fail "BL-061 $ep: and so is what it points at"
  done
}

# BL-044, BL-067: the macOS gate is the first network call of an install
# without a checkout. A failed lookup or connect is tried again; any other
# failure, or three, stop the install before anything changes.
t_mac_gate_fetch_retries_a_failed_connect_BL_067() {
  local ep
  for ep in install-mac install-mac-hardened; do
    ip_env "$ep"
    : >"$FAKE/instant_retry"; printf '7\n0\n' >"$FAKE/gate_rcs"
    mkdir -p "$IP_W/solo" && cp "$IP_TREE/$ep.sh" "$IP_W/solo/"
    ip_run "$IP_W/solo/$ep.sh" haproxy dev
    assert_rc 0 "$IP_RC" "BL-067 $ep: one failed connect: $IP_OUT"
    assert_eq 2 "$(grep -c '^curl -fsSL https://raw\.githubusercontent\.com/.*/mac/check-runtime\.sh' "$FAKE_LOG")" "BL-067 $ep: the gate is fetched again"
    ip_env "$ep"
    : >"$FAKE/instant_retry"; printf '7\n7\n7\n' >"$FAKE/gate_rcs"
    mkdir -p "$IP_W/solo" && cp "$IP_TREE/$ep.sh" "$IP_W/solo/"
    ip_run "$IP_W/solo/$ep.sh" haproxy dev
    assert_rc 1 "$IP_RC" "BL-067 $ep: three failed connects stop the install: $IP_OUT"
    assert_eq 3 "$(grep -c '^curl -fsSL https://raw\.githubusercontent\.com/.*/mac/check-runtime\.sh' "$FAKE_LOG")" "BL-067 $ep: three tries, no more"
    assert_match 'failed to download compatibility gate' "$IP_OUT" "BL-067 $ep: says why"
    assert_eq "" "$(grep '^git clone' "$FAKE_LOG")" "BL-067 $ep: nothing after the gate ran"
  done
}

# BL-052: an install over ssh runs in the Background launchd domain, where
# `container system status` does not see the runtime the start-container
# agent runs in the user's login session (gui/<uid>), and `system start`
# would start a second one there (on 2026-11-07 that wedged vmnet for two
# hours). Outside a login session (`launchctl managername` not Aqua) every
# runtime start and status goes through root-ops' installer-only `runtime`
# verb, which reaches gui/<uid> with launchctl asuser (DEC-024); in a login
# session the calls run directly, as before. With no login session for the
# user at all, the install refuses before any change.
t_macos_install_over_ssh_reaches_the_gui_runtime_BL_052() {
  local dom ep
  for ep in install-mac install-mac-hardened; do
  for dom in Background Aqua; do
    (
      ip_env "$ep"
      printf '%s\n' "$dom" >"$FAKE/managername"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "BL-052 $ep $dom: the install: $IP_OUT"
      if [ "$dom" = Background ]; then
        assert_eq "" "$(grep -E '^container system (start|status|stop)' "$FAKE_LOG")" "BL-052 over ssh: no direct runtime start, status or stop:
$(grep -nE 'system (start|status|stop)' "$FAKE_LOG")"
        # The tree's root-ops in preparation, the staged build tree's later.
        assert_match '^sudo bash [^ ]*/mac/root-ops runtime start$' "$(cat "$FAKE_LOG")" "BL-052 over ssh: the runtime is started through root-ops"
        assert_match '^sudo bash [^ ]*/mac/root-ops runtime status$' "$(cat "$FAKE_LOG")" "BL-052 over ssh: its status is read through root-ops"
        assert_match '^sudo bash [^ ]*/mac/root-ops runtime stop$' "$(cat "$FAKE_LOG")" "BL-052 over ssh: the fresh datapath stops it through root-ops (OD-6)"
        assert_match '^sudo launchctl asuser [0-9]+ sudo -n -u tester [^ ]*container system start$' "$(cat "$FAKE_LOG")" "BL-052 over ssh: root-ops reaches gui/<uid> as the user"
        assert_eq "" "$(grep -E '^nice-dns-helper .* runtime ' "$FAKE_LOG")" "BL-052 over ssh: the helper is never asked (installer-only verb)"
      else
        assert_match '^container system start$' "$(cat "$FAKE_LOG")" "BL-052 in a login session: the runtime is started directly"
        assert_eq "" "$(grep -E 'root-ops runtime ' "$FAKE_LOG")" "BL-052 in a login session: root-ops is not asked"
      fi
    ) || exit 1
  done
  done
}

t_macos_install_without_a_login_session_refuses_BL_052() {
  local ep
  for ep in install-mac install-mac-hardened; do
  (
    ip_env "$ep"
    printf 'Background\n' >"$FAKE/managername"
    : >"$FAKE/no_gui_session"
    ip_install "$ep"
    assert_nonzero "$IP_RC" "BL-052: with no login session the install fails: $IP_OUT"
    assert_match 'must be logged in at the Mac' "$IP_OUT" "BL-052: and says a user must be logged in at the Mac"
    ip_assert_untouched "BL-052 no login session"
    assert_eq "" "$(grep -E 'container system start|root-ops (runtime|host-prereqs|install-helper)' "$FAKE_LOG")" "BL-052: nothing was started or installed:
$(cat -n "$FAKE_LOG")"
    assert_no_path "$IP_STATE/current" "BL-052: nothing is marked current"
    assert_no_path "$IP_STATE/generations" "BL-052: no generation is prepared (Tier-1 I1)"
  ) || exit 1
  done
}

# BL-024: after its builds a macOS install stopped Apple's builder, and the
# stopped buildkit container stayed with its disk (live mac 2026-11-19:
# `buildkit ... stopped`). A successful install now deletes it, once, after
# its last build; a delete that fails never fails the install, and the
# install says the builder was left.
t_macos_install_deletes_the_builder_BL_024() {
  local ep
  for ep in install-mac install-mac-hardened; do
    (
      local build del
      ip_env "$ep"
      ip_install "$ep"
      assert_rc 0 "$IP_RC" "BL-024 $ep: the install: $IP_OUT"
      build="$(ip_last "$FAKE_LOG" '^container build ')"
      del="$(ip_first "$FAKE_LOG" '^container builder delete --force$')"
      assert_ne "" "$del" "BL-024 $ep: the builder is deleted:
$(grep -n '^container builder' "$FAKE_LOG")"
      assert_eq 1 "$((del > build))" "BL-024 $ep: after the last build (line $build)"
      assert_eq "" "$(ip_lines "$FAKE_LOG" '^container builder ' | awk -F: -v d="$del" '$1 > d')" "BL-024 $ep: and no builder call follows it"
      assert_eq 1 "$(grep -c '^container builder delete' "$FAKE_LOG")" "BL-024 $ep: deleted once"
      assert_eq "" "$(grep '^container builder stop' "$FAKE_LOG")" "BL-024 $ep: never only stopped"
    ) || exit 1
  done
  (
    ip_env install-mac
    printf '^container builder delete\n' >"$FAKE/fail"
    ip_install install-mac
    assert_rc 0 "$IP_RC" "BL-024: a builder that cannot be deleted does not fail the install: $IP_OUT"
    assert_match 'builder could not be deleted and was left' "$IP_OUT" "BL-024: and the install says the builder was left"
    assert_eq 1 "$(grep -c '^container builder delete' "$FAKE_LOG")" "BL-024: the delete is tried once"
  ) || exit 1
}

# Task 2.3, live on the mac (2026-11-19 15:26 UTC): `ssh mac 'nice-dns
# reinstall'` ran in a non-login shell whose PATH held no Homebrew
# directory (/usr/bin:/bin:/usr/sbin:/sbin), and the install stopped at
# "Homebrew not found" although /opt/homebrew/bin/brew was there. Both
# macOS entrypoints now add Homebrew's directories when PATH lacks them,
# in the LaunchAgent's order (ND_INST_BREW_DIRS: the fixture's stand-in).
t_macos_install_over_plain_ssh_finds_homebrew_BL_052() {
  local ep
  for ep in install-mac install-mac-hardened; do
    (
      ip_env "$ep"
      printf 'Background\n' >"$FAKE/managername"
      mkdir -p "$IP_W/brew"
      rm -f "$IP_BIN/brew"; ln -s "$IP_BIN/fakecmd" "$IP_W/brew/brew"
      ND_INST_BREW_DIRS="$IP_W/brew" ip_install "$ep"
      assert_rc 0 "$IP_RC" "BL-052 $ep: an ssh install with Homebrew off PATH finds it: $IP_OUT"
      assert_not_match 'Homebrew not found' "$IP_OUT" "BL-052 $ep: and does not say it is missing"
      assert_match '^brew ' "$(cat "$FAKE_LOG")" "BL-052 $ep: Homebrew is used"
    ) || exit 1
  done
}

# Stage 2 gate review I1: outside the login session root-ops' `runtime`
# runs through sudo even where the helper runs every other root step, so
# an ssh install whose sudo cannot authenticate (no NOPASSWD, no ticket, no
# terminal to ask on) refuses before the install starts, not in the
# cutover.
t_macos_install_over_ssh_needs_sudo_up_front_BL_052() {
  local ep
  for ep in install-mac install-mac-hardened; do
    (
      ip_env "$ep"
      printf 'Background\n' >"$FAKE/managername"
      : >"$FAKE/sudo_needs_password"
      ip_install "$ep"
      assert_nonzero "$IP_RC" "BL-052 $ep: an ssh install without sudo fails: $IP_OUT"
      assert_match 'sudo could not authenticate' "$IP_OUT" "BL-052 $ep: and says why"
      ip_assert_untouched "BL-052 $ep no sudo"
      assert_no_path "$IP_STATE/generations" "BL-052 $ep: no generation is prepared"
      assert_eq "" "$(grep -E 'root-ops (runtime|host-prereqs|install-helper)' "$FAKE_LOG")" "BL-052 $ep: no root step ran"
    ) || exit 1
  done
}

# BL-068: every installer runtime stop (the fresh datapath, and before a
# deferred `container` upgrade) is read back: the status is read after it
# until it reports stopped. A runtime that keeps running ($FAKE/rt_stop_noop:
# on 2026-11-19 a stop from ssh reached no runtime, OD-6) fails the step
# instead of the stack starting on the old datapath, or brew replacing a
# running runtime's binaries; the rollback brings the previous stack back.
ip_bl068_stop_re() { if [ "$1" = Background ]; then echo '^sudo bash [^ ]*/mac/root-ops runtime stop$'; else echo '^container system stop$'; fi; }
ip_bl068_read_re() { if [ "$1" = Background ]; then echo '^sudo bash [^ ]*/mac/root-ops runtime (status|start)$'; else echo '^container system (status|start)$'; fi; }
t_macos_runtime_stop_is_read_back_BL_068() {
  local dom ep
  for ep in install-mac install-mac-hardened; do
  for dom in Background Aqua; do
    # (a) a reinstall reads the status after each stop, and passes.
    (
      local s next
      dt_world "$ep" fresh
      dt_installed "$ep"
      printf '%s\n' "$dom" >"$FAKE/managername"
      printf 'container\n' >"$FAKE/brew_outdated"
      ip_install "$ep" socat
      assert_rc 0 "$IP_RC" "BL-068 $ep $dom (a): the reinstall: $IP_OUT"
      assert_eq 2 "$(ip_lines "$FAKE_LOG" "$(ip_bl068_stop_re "$dom")" | wc -l | tr -d ' ')" "BL-068 $ep $dom (a): two stops (the upgrade, the fresh datapath):
$(grep -nE 'system (start|status|stop)|root-ops runtime' "$FAKE_LOG")"
      for s in $(ip_lines "$FAKE_LOG" "$(ip_bl068_stop_re "$dom")" | cut -d: -f1); do
        next="$(tail -n +"$((s + 1))" "$FAKE_LOG" | grep -E -m 1 "$(ip_bl068_read_re "$dom")")"
        assert_match 'status$' "$next" "BL-068 $ep $dom (a): the stop at line $s is read back before the next start"
      done
      assert_match 'Container runtime restarted' "$IP_OUT" "BL-068 $ep $dom (a): the runtime restarted"
      assert_no_path "$FAKE/rt_down" "BL-068 $ep $dom (a): and runs"
    ) || exit 1
    # (b) the fresh-datapath stop does not stop: the install fails at that
    # step, runs no stack on it, and the rollback brings the previous one
    # back (its own fresh datapath tolerates the same failure).
    (
      local dep0 s
      dt_world "$ep" fresh
      dt_installed "$ep"
      dep0="$(dt_deploy_state)"
      printf '%s\n' "$dom" >"$FAKE/managername"
      : >"$FAKE/rt_stop_noop"
      ip_install "$ep" socat
      assert_nonzero "$IP_RC" "BL-068 $ep $dom (b): the reinstall fails: $IP_OUT"
      assert_match 'container runtime did not stop, so the stack would start on the old datapath' "$IP_OUT" "BL-068 $ep $dom (b): and says the runtime did not stop"
      s="$(ip_first "$FAKE_LOG" "$(ip_bl068_stop_re "$dom")")"
      assert_ne "" "$s" "BL-068 $ep $dom (b): the stop ran"
      assert_eq "" "$(tail -n +"$((s + 1))" "$FAKE_LOG" | grep -E '^container run .*:socat|^container run .* tor-socat')" "BL-068 $ep $dom (b): no new-generation container runs after the failed stop"
      assert_match 'rolling back' "$IP_OUT" "BL-068 $ep $dom (b): it rolls back"
      assert_eq "$dep0" "$(dt_deploy_state)" "BL-068 $ep $dom (b): the previous stack is back"
      dt_pinned || fail "BL-068 $ep $dom (b): host DNS is pinned to it:
$(dt_dns_state)"
    ) || exit 1
    # (c) before a deferred upgrade the stop does not stop: brew never runs.
    (
      dt_world "$ep" fresh
      dt_installed "$ep"
      printf '%s\n' "$dom" >"$FAKE/managername"
      printf 'container\n' >"$FAKE/brew_outdated"
      : >"$FAKE/rt_stop_noop"
      ip_install "$ep" socat
      assert_nonzero "$IP_RC" "BL-068 $ep $dom (c): the reinstall fails: $IP_OUT"
      assert_match 'container runtime did not stop, so brew would replace' "$IP_OUT" "BL-068 $ep $dom (c): and says why"
      assert_eq "" "$(grep -E '^(HOMEBREW_NO_AUTO_UPDATE=1 )?brew upgrade( --formula)? container' "$FAKE_LOG")" "BL-068 $ep $dom (c): brew upgrade never ran"
    ) || exit 1
  done
  done
}

# CVE-2026-94603 / GHSA-2cvf-wqm6-wr9g. The minimum stays 5.3.0. Warn for
# every version below 5.8.8, and for 6.0.0 through 6.1.2. 5.8.8 and later
# 5.x, and 6.1.3 and later, are quiet.
t_podman_cve_2026_94603_version_ranges() {
  local v rc out
  # shellcheck source=lib/install.sh
  . "$NICE_DNS_ROOT/lib/install.sh"
  assert_match 'MIN_PODMAN="5\.3\.0"' "$(awk '/^nd_install_linux_host_prereqs\(\)/,/^}/' "$NICE_DNS_ROOT/lib/install.sh")" "the minimum stays 5.3.0"
  _nd_inst_version_at_least 5.3.0 5.3.0; rc=$?
  assert_rc 0 "$rc" "5.3.0 meets the minimum"
  _nd_inst_version_at_least 5.3.0 5.2.9; rc=$?
  assert_rc 1 "$rc" "5.2.9 does not"
  _nd_inst_version_at_least 5.8.8 5.8.10; rc=$?
  assert_rc 0 "$rc" "5.8.10 is newer than 5.8.8"
  _nd_inst_version_at_least 6.1.3 6.1.2; rc=$?
  assert_rc 1 "$rc" "6.1.2 is older than 6.1.3"
  _nd_inst_version_at_least 6.1.3 6.1.10; rc=$?
  assert_rc 0 "$rc" "6.1.10 is newer than 6.1.3"
  for v in 0.0.0 4.3.9 4.4.0 5.3.0 5.8.1 5.8.7 6.0.0 6.0.9 6.1.0 6.1.2; do
    _nd_inst_podman_cve_affected "$v"; rc=$?
    assert_rc 0 "$rc" "$v is inside CVE-2026-94603"
  done
  for v in 5.8.8 5.8.9 5.8.10 5.9.0 5.10.0 6.1.3 6.1.4 6.1.10 6.2.0 7.0.0; do
    _nd_inst_podman_cve_affected "$v"; rc=$?
    assert_rc 1 "$rc" "$v is outside CVE-2026-94603"
  done
  out="$(_nd_inst_warn_podman_cve 6.1.2 2>&1)"; rc=$?
  assert_rc 0 "$rc" "the warning returns 0: $out"
  assert_match 'Podman 6\.1\.2 is affected by CVE-2026-94603' "$out" "it names the version and the CVE"
  assert_match 'GHSA-2cvf-wqm6-wr9g' "$out" "it names the advisory"
  assert_match 'critical, CVSS 10' "$out" "it names the severity"
  assert_match 'override --cap-drop' "$out" "it says what podman run ignores"
  assert_match 'digest-pinned, cosign-checked' "$out" "it says why the practical risk is low"
  assert_match 'ppa:sejug/podman' "$out" "it says how to upgrade on Ubuntu and Mint"
  assert_not_match 'read -' "$(awk '/^_nd_inst_warn_podman_cve\(\)/,/^}/' "$NICE_DNS_ROOT/lib/install.sh")" "the warning does not prompt"
  out="$(_nd_inst_warn_podman_cve 5.8.8 2>&1)"; rc=$?
  assert_rc 0 "$rc" "5.8.8 is not fatal"
  assert_eq "" "$out" "5.8.8 prints nothing"
  out="$(_nd_inst_warn_podman_cve 6.1.3 2>&1)"; rc=$?
  assert_rc 0 "$rc" "6.1.3 is not fatal"
  assert_eq "" "$out" "6.1.3 prints nothing"
  out="$(_nd_inst_warn_podman_cve 5.10.0 2>&1)"
  assert_eq "" "$out" "a later 5.x prints nothing"
  out="$(_nd_inst_warn_podman_cve 6.2.0 2>&1)"
  assert_eq "" "$out" "a later 6.x prints nothing"
}

# The fixture's podman is 5.8.1: below 5.8.8, and already past 5.3.0. The
# install warns and does not take the upgrade path.
t_podman_cve_warning_does_not_stop_a_linux_install() {
  ip_env install-deb
  ip_install install-deb
  assert_rc 0 "$IP_RC" "Podman 5.8.1 still installs: $IP_OUT"
  assert_match 'Podman 5\.8\.1 is affected by CVE-2026-94603' "$IP_OUT" "the install names the running Podman"
  assert_match 'ppa:sejug/podman' "$IP_OUT" "and how to upgrade it"
  assert_not_match 'upgrading via ppa:sejug/podman' "$IP_OUT" "5.8.1 is not below 5.3.0, so Podman is not upgraded"
  assert_eq "" "$(grep -E 'root-ops podman-upgrade( |$)' "$FAKE_LOG" || true)" "podman-upgrade does not run"
}
