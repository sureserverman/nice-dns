# shellcheck shell=bash
# Group integration/recovery-actions (Sub-plan 3, Task 1.3; ARCH-02, ARCH-03,
# ARCH-04, ARCH-07; REC-ACK-READINESS).
#
# Sourced by tests/run.sh (assert_* helpers; NICE_DNS_ROOT, CASE_DIR, RUN_ID).
# Two kinds of case:
#   * t_image_*: the proxy images built from the sibling checkouts
#     (tests/fixtures/transport.sh: containers nd-test-tp-<run>-*, --network
#     none, a stand-in tor), driven through lib/recovery.sh with the Linux
#     adapter aimed at that test container. --proxies all|haproxy|socat
#     (NICE_DNS_OPT_PROXIES, default all) picks the images.
#   * the rest: lib/recovery.sh against PATH stubs for podman, container,
#     systemctl and launchctl (both platform adapters), so no host runtime,
#     scheduler or container is touched.
# The production pod, its images and the host's schedulers are never touched.

. "$NICE_DNS_ROOT/tests/fixtures/transport.sh"

RA_TOOLS="awk basename bash cat chmod cp cut date dirname env find grep head id kill ln ls mkdir mktemp mv ps readlink rm sed sh sleep sort tail touch tr wc"

ra_proxies() {
  local p="${NICE_DNS_OPT_PROXIES:-all}" x out=""
  [ "$p" = all ] && { printf 'haproxy socat\n'; return 0; }
  for x in $(printf '%s' "$p" | tr ',' ' '); do
    case "$x" in haproxy|socat) out="$out $x" ;; *) fail "unknown --proxies value '$x' (all, haproxy, socat)" ;; esac
  done
  printf '%s\n' "$out"
}

# ra_stubs <bindir>: fakes whose behaviour comes from files in $FAKE; every
# call is appended to $FAKE_LOG. The runtime fake serves as podman (Linux)
# and container (macOS).
ra_stubs() {
  local b="$1" s
  mkdir -p "$b"
  cat >"$b/podman" <<'STUB'
#!/bin/sh
me="$(basename "$0")"
l="$me"; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
if [ -f "$FAKE/hang" ]; then exec sleep "$(cat "$FAKE/hang")"; fi
ctl="$FAKE/ctl"
if [ "$me" = podman ] && [ "$1 ${2:-}" = "container inspect" ]; then shift; fi
case "$1" in
  ps) cat "$FAKE/running" ;;
  ls)
    # $FAKE/rt_down: the runtime does not answer until something starts it.
    [ -f "$FAKE/rt_down" ] && { echo 'Error: XPC connection error: Connection invalid' >&2; exit 1; }
    printf 'ID           IMAGE            OS     ARCH   STATE    IP                 CPUS  MEMORY  STARTED\n'
    while IFS= read -r n; do
      [ -n "$n" ] && printf '%-12s %-16s linux  arm64  running  172.31.240.25x/29  1     256 MB  %s\n' "$n" "$n:latest" "$(cat "$FAKE/started")"
    done <"$FAKE/running"
    if [ "$2" = -a ] && [ -f "$FAKE/stopped" ]; then
      while IFS= read -r n; do
        # A stopped row has no STARTED value (live, Apple container 1.4.1:
        # "tor-haproxy ... stopped ... 512 MB").
        [ -n "$n" ] && printf '%-12s %-16s linux  arm64  stopped                     1     256 MB\n' "$n" "$n:latest"
      done <"$FAKE/stopped"
    fi ;;
  inspect)
    # The container-state format: $FAKE/paused names are paused.
    case "$*" in *'{{.RestartCount}}'*)
      for n in "$@"; do :; done
      if grep -qxF "$n" "$FAKE/paused" 2>/dev/null; then echo 'paused healthy 0 0'; else echo 'running healthy 0 0'; fi
      exit 0 ;;
    esac
    printf 'id-1 %s running\n' "$(cat "$FAKE/started")" ;;
  # $FAKE/unpause_fails: the runtime refuses; otherwise the name is unpaused.
  unpause)
    [ -f "$FAKE/unpause_fails" ] && { echo "Error: \"$2\" is not paused, can't unpause: container state improper" >&2; exit 125; }
    if [ -f "$FAKE/paused" ]; then grep -vxF "$2" "$FAKE/paused" >"$FAKE/paused.n"; mv "$FAKE/paused.n" "$FAKE/paused"; fi ;;
  system) : >"$FAKE/system-started"; rm -f "$FAKE/rt_down" ;;
  exec)
    if [ "$2" = --user ]; then a1="$1"; shift 3; set -- "$a1" "$@"; fi
    c="$2"; shift 2
    grep -qx "$c" "$FAKE/running" || { echo "Error: no such container $c" >&2; exit 125; }
    [ -f "$FAKE/slow" ] && sleep "$(cat "$FAKE/slow")"
    case "$1" in
      /usr/local/bin/nice-dns-unbound-start)
        # "missing": an Unbound image without the tool, as each runtime
        # really reports it (observed 2026-09-25): podman/crun 127, Apple
        # container exit 1 with its own message.
        if [ "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null)" = missing ]; then
          if [ "$me" = container ]; then echo 'Error: failed to start process (cause: "internalError: "failed to find target executable /usr/local/bin/nice-dns-unbound-start"")' >&2; exit 1; fi
          echo 'Error: crun: executable file `/usr/local/bin/nice-dns-unbound-start` not found in $PATH: No such file or directory: OCI runtime attempted to invoke a command that was not found' >&2; exit 127
        fi
        # "nodig": the tool runs but a program it needs is not in the image
        # (unbound/start.sh probe_route, exit 127; BL-054).
        if [ "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null)" = nodig ]; then echo 'nice-dns-unbound-start: dig is not in the image' >&2; exit 127; fi
        exit "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null || echo 0)" ;;
      test) exit "$(cat "$FAKE/cap_rc" 2>/dev/null || echo 0)" ;;
      cat) f="$ctl/$(basename "$2")"; [ -f "$f" ] || exit 1; cat "$f" ;;
      # $FAKE/reload_fails: podman's storage warning, then the control
      # client's own error, as on mint (BL-054); otherwise "ok".
      unbound-control)
        if [ -f "$FAKE/reload_fails" ]; then
          echo 'time="x" level=warning msg="The storage '"'"'driver'"'"' option should be set in /usr/share/containers/storage.conf. A driver was picked automatically."' >&2
          echo 'error: reload failed: cannot open the route include' >&2; exit 1
        fi
        echo ok ;;
      sh)
        id="$5"
        printf '%s\n' "$id" >"$ctl/tor-restart-request"
        if [ -f "$FAKE/ack" ]; then
          g="$(awk -F '\t' '$1 == "generation" { print $2 }' "$ctl/tor-generation")"
          case "$(cat "$FAKE/ack")" in
            new) g=$((g + 1)); p=$((1000 + g)) ;;
            same) p="$(awk -F '\t' '$1 == "tor_pid" { print $2 }' "$ctl/tor-generation")" ;;
            refused) p=0 ;;
          esac
          st=respawned; [ "$(cat "$FAKE/ack")" = refused ] && st=refused
          printf 'request_id\t%s\nstatus\t%s\ngeneration\t%s\ntor_pid\t%s\nutc\tx\n' "$id" "$st" "$g" "$p" >"$ctl/tor-restart-ack"
          printf 'generation\t%s\ntor_pid\t%s\n' "$g" "$p" >"$ctl/tor-generation"
        fi ;;
    esac ;;
esac
exit 0
STUB
  cp "$b/podman" "$b/container"
  cat >"$b/systemctl" <<'STUB'
#!/bin/sh
l=systemctl; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
if [ -f "$FAKE/systemctl_hang" ]; then exec sleep "$(cat "$FAKE/systemctl_hang")"; fi
case "$2" in
  restart)
    [ -f "$FAKE/restart_changes" ] && echo "t$(date +%s)-new" >"$FAKE/started"
    [ -f "$FAKE/restart_brings_up" ] && ! grep -qx tor-haproxy "$FAKE/running" && echo tor-haproxy >>"$FAKE/running"
    # $FAKE/pod_restart_heals: the pod restart is what brings every member back.
    [ -f "$FAKE/pod_restart_heals" ] && [ "$3" = nice-dns-pod.service ] && printf 'pi-hole\nunbound\ntor-haproxy\n' >"$FAKE/running" ;;
  # `show -p ExecMainStatus --value <unit>`: $FAKE/exec_status, default 0.
  show) cat "$FAKE/exec_status" 2>/dev/null || echo 0 ;;
  # $FAKE/start_fails, until a re-exec when $FAKE/reexec_heals says so.
  daemon-reexec) [ -f "$FAKE/reexec_heals" ] && rm -f "$FAKE/start_fails" ;;
  start)
    [ -f "$FAKE/start_fails" ] && exit 1
    [ -f "$FAKE/start_brings_up" ] && printf 'pi-hole\nunbound\ntor-haproxy\n' >"$FAKE/running" ;;
esac
exit 0
STUB
  cat >"$b/launchctl" <<'STUB'
#!/bin/sh
l=launchctl; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
# $FAKE/launchctl_fails: exits with the code it holds, 5 when empty.
if [ -f "$FAKE/launchctl_fails" ]; then rc="$(cat "$FAKE/launchctl_fails")"; exit "${rc:-5}"; fi
# The start-container agent's first step starts the runtime (BL-068).
[ "$1" = kickstart ] && rm -f "$FAKE/rt_down"
if [ "$2" = -k ]; then [ -f "$FAKE/restart_changes" ] && echo "t$(date +%s)-new" >"$FAKE/started"
  [ -f "$FAKE/restart_brings_up" ] && ! grep -qx tor-haproxy "$FAKE/running" && echo tor-haproxy >>"$FAKE/running"
else [ -f "$FAKE/start_brings_up" ] && printf 'pi-hole\nunbound\ntor-haproxy\n' >"$FAKE/running"; fi
exit 0
STUB
  chmod 755 "$b/podman" "$b/container" "$b/systemctl" "$b/launchctl"
  for s in $RA_TOOLS; do ln -sf "$(command -v "$s")" "$b/$s"; done
}

# ra_fake <linux|macos>: a fresh fake world and the libraries for that
# platform, sourced into this case's shell.
ra_fake() {
  export FAKE="$CASE_DIR/fake-$1" FAKE_LOG="$CASE_DIR/fake-$1/calls.log"
  rm -rf "$FAKE"; mkdir -p "$FAKE/ctl" "$FAKE/bin"
  ra_stubs "$FAKE/bin"
  printf 'pi-hole\nunbound\ntor-haproxy\n' >"$FAKE/running"
  echo t0-old >"$FAKE/started"
  printf 'generation\t1\ntor_pid\t1001\n' >"$FAKE/ctl/tor-generation"
  : >"$FAKE_LOG"
  export HOME="$CASE_DIR/home-$1" XDG_CONFIG_HOME="$CASE_DIR/home-$1/.config"
  mkdir -p "$XDG_CONFIG_HOME/containers/systemd"
  export PATH="$FAKE/bin" ND_PLATFORM="$1" ND_STATE_DIR="$CASE_DIR/state-$1" ND_BOOT_ID=boot-a
  export ND_ROUTES_FILE="$NICE_DNS_ROOT/routes/providers.tsv" ND_ROUTE_DIR="$CASE_DIR/route-$1"
  export ND_CONTAINER_FALLBACK=/nonexistent CONTAINER_BIN="$FAKE/bin/container"
  export ND_RECOVERY_ACK_S=3 ND_RECOVERY_SERVICE_S=6 ND_RECOVERY_CMD_DEADLINE=5 TMPDIR="$CASE_DIR/tmp"
  unset ND_PROXY_CONTAINER
  mkdir -p "$TMPDIR"
  if declare -F nd_platform_name >/dev/null && [ "$(nd_platform_name)" != "$1" ]; then
    fail "ra_fake $1: this shell already loaded the $(nd_platform_name) adapter; run each platform in its own subshell"
  fi
  # shellcheck source=lib/recovery.sh
  # The controller's shell options (health/nice-dns-health:27).
  set -uo pipefail
  . "$NICE_DNS_ROOT/lib/recovery.sh" || fail "cannot source lib/recovery.sh"
  assert_eq "$1" "$(nd_platform_name)" "the $1 adapter is the one loaded"
  nd_state_init || fail "state init"
}

ra_journal() { awk -F '\t' 'NR > 1 { print $3 " " $4 }' "$ND_STATE_DIR/recovery.tsv" 2>/dev/null; }
ra_field() { printf '%s\n' "$2" | awk -F '\t' -v k="$1" '$1 == k { v = $2 } END { print v }'; }

# ra_obs <file> <route state for every identity route> [compat state]
ra_obs() {
  { printf 'schema\tnice-dns-observations/1\n'
    printf 'obs\truntime\thealthy\t5\trunning: pi-hole unbound tor-haproxy\n'
    printf 'obs\troute:cloudflare-onion\t%s\t900\tprobe\nobs\troute:cloudflare-exit\t%s\t900\tprobe\n' "$2" "$2"
    printf 'obs\troute:quad9-exit\t%s\t900\tprobe\nobs\troute:cloudflare-legacy\t%s\t900\tprobe\n' "$2" "${3:-$2}"; } >"$1"
}

# ra_outage_state: committed state with a full outage well past every timer.
ra_outage_state() {
  local tok now
  now="$(date +%s)"
  printf 'schema\tnice-dns-controller-state/1\nboot_id\tboot-a\nupdated\t%s\nstarted\t%s\nroute\tcloudflare-exit\noutage_since\t%s\noutage_restarts\t0\nlast_action\t-\nlast_action_at\t-\nrecovery_at\t-\n' \
    "$((now - 60))" "$((now - 7200))" "$((now - 3600))" >"$CASE_DIR/seed"
  tok="$(nd_state_lock)" || fail "lock for seeding"
  nd_state_commit "$tok" 0 "$CASE_DIR/seed" >/dev/null || fail "seed commit"
  nd_state_unlock "$tok"
}

# ─────────────────────────── proxy images ────────────────────────────────────

t_image_restart_request_is_acknowledged_with_new_generation() {
  local p out
  for p in $(ra_proxies); do
    tp_setup "tor-$p"
    tp_supervised
    out="$(ND_PLATFORM=linux ND_PROXY_CONTAINER="$TP_CTR" ND_STATE_DIR="$CASE_DIR/state-$p" ND_BOOT_ID=boot-a TMPDIR="$CASE_DIR" \
      bash -c 'set -uo pipefail; . "$1/lib/recovery.sh" && nd_state_init && request_recovery tor "ra-img-1"' _ "$NICE_DNS_ROOT" 2>&1)"
    assert_rc 0 $? "$p: the image acknowledges the controller's request: $out"
    assert_eq acknowledged "$(ra_field result "$out")" "$p: result"
    assert_eq 1 "$(ra_field generation_before "$out")" "$p: generation before"
    assert_eq 2 "$(ra_field generation "$out")" "$p: the acknowledgement carries the new generation"
    assert_eq "tor requested
tor acknowledged" "$(ND_STATE_DIR="$CASE_DIR/state-$p" ra_journal)" "$p: journal: requested, then acknowledged; readiness is not part of it"
    tp_cleanup
    rm -rf "$CASE_DIR/socks"
  done
}

t_image_silence_is_not_acknowledged() {
  local p out
  for p in $(ra_proxies); do
    tp_setup "tor-$p"
    tp_supervised
    # Freeze the container right after the request is written: the image
    # cannot answer, so no acknowledgement may be reported. The checkpoint is
    # called with its step name only (lib/recovery.sh:646), so the container
    # comes from the script's $2; "$2" inside the function was empty, nothing
    # was paused, and the case passed only when the image was slow (flaky
    # until 2026-10-04).
    out="$(ND_PLATFORM=linux ND_PROXY_CONTAINER="$TP_CTR" ND_STATE_DIR="$CASE_DIR/state-$p" ND_BOOT_ID=boot-a TMPDIR="$CASE_DIR" \
      ND_RECOVERY_ACK_S=4 ND_RECOVERY_CMD_DEADLINE=5 bash -c 'set -uo pipefail; . "$1/lib/recovery.sh" && nd_state_init \
        && ctr="$2" && nd_recovery_checkpoint() { podman pause "$ctr" >/dev/null; } && request_recovery tor "ra-img-2"' _ "$NICE_DNS_ROOT" "$TP_CTR" 2>&1)"
    assert_rc 1 $? "$p: a frozen image is not acknowledged: $out"
    assert_eq not-acknowledged "$(ra_field result "$out")" "$p: result"
    assert_not_match 'acknowledged$' "$(ND_STATE_DIR="$CASE_DIR/state-$p" ra_journal | grep -v not-acknowledged)" "$p: nothing in the journal claims an acknowledgement"
    podman unpause "$TP_CTR" >/dev/null 2>&1
    tp_cleanup
    rm -rf "$CASE_DIR/socks"
  done
}

# ─────────────────────────── fakes: acknowledgement ─────────────────────────

t_request_write_is_never_an_acknowledgement() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      out="$(request_recovery tor ra-1)"; rc=$?
      assert_rc 1 "$rc" "$plat: an unanswered request: $out"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq ra-1 "$(cat "$FAKE/ctl/tor-restart-request")" "$plat: the request reached the image's control directory"
      assert_eq "$(printf 'tor requested\ntor not-acknowledged')" "$(ra_journal)" "$plat: requested, then not acknowledged"
      echo same >"$FAKE/ack"
      out="$(request_recovery tor ra-2)"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: an answer without a new generation and pid is not an acknowledgement"
      echo refused >"$FAKE/ack"
      out="$(request_recovery tor ra-3)"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: a refused answer is not an acknowledgement"
      echo new >"$FAKE/ack"
      out="$(request_recovery tor ra-4)"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: a new generation and pid is"
      assert_eq 2 "$(ra_field generation "$out")" "$plat: generation 1 -> 2"
      assert_not_match 'tor-restart-flag' "$(cat "$FAKE_LOG")" "$plat: the flag interface is never used"
      out="$(request_recovery tor 'bad id;rm')"; rc=$?
      assert_rc 2 "$rc" "$plat: an unsafe request id is refused"
      out="$(request_recovery tor legacy)"; rc=$?
      assert_rc 2 "$rc" "$plat: the reserved id is refused"
      out="$(request_recovery tor suspend)"; rc=$?
      assert_rc 2 "$rc" "$plat: so is the image's own sleep respawn id"
    ) || exit 1
  done
}

t_unsupported_image_falls_back_once_to_a_verified_service_restart() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      echo 1 >"$FAKE/cap_rc"
      : >"$FAKE/restart_changes"
      printf 'schema\tnice-dns-decision/1\naction\trestart-component\ntarget\ttor\nreason\ttest\n' >"$CASE_DIR/dec"
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-5 7)"; rc=$?
      assert_rc 0 "$rc" "$plat: the fallback is acknowledged: $out"
      assert_match '^result	unsupported$' "$out" "$plat: the image without control is reported unsupported first"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: then the service restart is acknowledged"
      assert_eq "$(printf 'tor unsupported\nservice requested\nservice acknowledged')" "$(ra_journal)" "$plat: journal phases"
      if [ "$plat" = macos ]; then
        assert_eq 1 "$(grep -c '^launchctl kickstart -k gui/[0-9]*/org.nice-dns.start-container$' "$FAKE_LOG")" "$plat: exactly one service restart"
      assert_match 'stack restart for tor-haproxy' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: the journal says the macOS fallback restarts the stack"
      else
        assert_eq 1 "$(grep -c '^systemctl --user restart tor-haproxy.service$' "$FAKE_LOG")" "$plat: exactly one service restart"
      assert_match 'proxy restart for tor-haproxy' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: the Linux fallback restarts the proxy only"
      fi
      # A service restart that never brings a new container start is not
      # acknowledged, and nothing further is attempted in the same pass.
      rm -f "$FAKE/restart_changes"
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-6 8)"; rc=$?
      assert_rc 1 "$rc" "$plat: an unverified service restart fails"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: result"
    ) || exit 1
  done
}

t_hung_runtime_is_bounded_and_cleaned() {
  local plat out start el
  for plat in linux macos; do
    (
      ra_fake "$plat"
      echo 971 >"$FAKE/hang"
      ND_RECOVERY_CMD_DEADLINE=2
      start="$(date +%s)"
      out="$(request_recovery tor ra-7)"
      el=$(( $(date +%s) - start ))
      assert_not_match '^result	acknowledged$' "$out" "$plat: no acknowledgement from a hung runtime"
      assert_match '^result	(unreachable|not-acknowledged|unsupported)$' "$out" "$plat: reported as not done"
      # At most two runtime calls (the container lookup, then the first
      # exec), each bounded by the 2 s deadline plus its 1 s kill grace. Was
      # 12 s, which hid the macOS lookup's own 10 s deadline (12.05 s every
      # time, so whole-second rounding failed it now and then).
      [ "$el" -le 8 ] || fail "$plat: the hung runtime held the request for ${el}s"
      sleep 1
      # shellcheck disable=SC2009  # pgrep is not in the stub PATH
      assert_eq 0 "$(ps -eo args 2>/dev/null | grep -c '^sleep 971$')" "$plat: no hung child is left behind"
    ) || exit 1
  done
}

# ─────────────────────────── fakes: runtime repair ──────────────────────────

t_runtime_repair_acts_only_on_its_fault() {
  local out rc
  (
  ra_fake linux
  out="$(repair_runtime runtime-down ra-8)"; rc=$?
  assert_rc 3 "$rc" "linux: a silent rootless runtime has no repair here"
  assert_eq "" "$(grep -v '^podman ps' "$FAKE_LOG")" "linux: nothing was run for it"
  printf 'pi-hole\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"
  out="$(repair_runtime containers-missing ra-9)"; rc=$?
  assert_rc 0 "$rc" "linux: missing containers are started and seen running: $out"
  assert_match '^systemctl --user start pi-hole.service$' "$(cat "$FAKE_LOG")" "linux: through pi-hole.service"
  assert_not_match 'restart|exec|kill' "$(cat "$FAKE_LOG")" "linux: nothing running is restarted"
  ) || exit 1
  (
  ra_fake macos
  # BL-068: a runtime that does not answer is started by the start-container
  # agent, in its login session (gui/<uid>), never by a `container system
  # start` from the controller, which run by hand over ssh would start a
  # second runtime in the ssh domain (2026-11-07, BL-052).
  : >"$FAKE/rt_down"
  out="$(repair_runtime runtime-down ra-10)"; rc=$?
  assert_rc 0 "$rc" "macos: the agent is kicked, then the runtime answers: $out"
  assert_eq 1 "$(grep -cE '^launchctl kickstart gui/[0-9]+/org.nice-dns.start-container$' "$FAKE_LOG")" "macos: one kickstart of the agent, without -k:
$(cat "$FAKE_LOG")"
  assert_eq "" "$(grep -E 'system start|kickstart -k' "$FAKE_LOG")" "macos: no container system start, no agent restart"
  assert_match 'kickstart org\.nice-dns\.start-container for runtime-down \(exit 0\)' "$(awk -F '\t' '$4 == "requested" { print $5 }' "$ND_STATE_DIR/recovery.tsv")" "macos: the journal names the kickstart"
  assert_match 'runtime acknowledged' "$(ra_journal)" "macos: acknowledged once the runtime answers"
  # A kickstart that fails (113: no such service) leaves the runtime down:
  # not acknowledged, and the journal holds the exit status.
  : >"$FAKE/rt_down"; printf '113\n' >"$FAKE/launchctl_fails"; : >"$FAKE_LOG"
  out="$(repair_runtime runtime-down ra-10b)"; rc=$?
  assert_rc 1 "$rc" "macos: a failed kickstart is not acknowledged: $out"
  assert_eq not-acknowledged "$(ra_field result "$out")" "macos: result"
  assert_match 'for runtime-down \(exit 113\)' "$(awk -F '\t' '$2 == "ra-10b" && $4 == "requested" { print $5 }' "$ND_STATE_DIR/recovery.tsv")" "macos: the journal holds the exit status"
  assert_eq "" "$(grep -E 'system start' "$FAKE_LOG")" "macos: and no container system start"
  rm -f "$FAKE/launchctl_fails" "$FAKE/rt_down"; : >"$FAKE_LOG"
  printf 'pi-hole\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"; : >"$FAKE_LOG"
  out="$(repair_runtime containers-missing ra-11)"; rc=$?
  assert_rc 0 "$rc" "macos: the agent recreates what is missing: $out"
  assert_match '^launchctl kickstart gui/[0-9]+/org.nice-dns.start-container$' "$(cat "$FAKE_LOG")" "macos: kickstart without -k"
  out="$(repair_runtime reboot-everything ra-12)"; rc=$?
  assert_rc 2 "$rc" "an unknown fault is refused"
  ) || exit 1
}

# ─────────────────────────── fakes: controller pass ─────────────────────────

t_route_switch_is_applied_without_touching_tor() {
  local out rc
  ra_fake linux
  apply_route() { printf 'result\tapplied\nroute\t%s\ngeneration\t%s\n' "$1" "$2"; printf '%s %s\n' "$1" "$2" >>"$CASE_DIR/applied"; return 0; }
  printf 'schema\tnice-dns-decision/1\naction\tswitch-route\ntarget\tcloudflare-exit\nreason\ttest\n' >"$CASE_DIR/dec"
  out="$(nd_recovery_apply "$CASE_DIR/dec" ra-13 9)"; rc=$?
  assert_rc 0 "$rc" "switch applied: $out"
  assert_eq "cloudflare-exit 9" "$(cat "$CASE_DIR/applied")" "apply_route got the target and generation"
  assert_eq "" "$(cat "$FAKE_LOG")" "no runtime command: Tor is not restarted for a route switch"
  assert_eq "$(printf 'route:cloudflare-exit requested\nroute:cloudflare-exit acknowledged')" "$(ra_journal)" "journal phases, per route"
}

t_tick_shadow_records_but_never_acts() {
  local out
  ra_fake linux
  ND_STATE_DIR="$ND_STATE_DIR/shadow" nd_state_init
  ND_STATE_DIR="$ND_STATE_DIR/shadow" ra_outage_state
  ra_obs "$CASE_DIR/o" unhealthy
  echo new >"$FAKE/ack"
  out="$(nd_recovery_tick shadow "$CASE_DIR/o")"
  assert_rc 0 $? "shadow pass: $out"
  assert_eq restart-component "$(ra_field action "$out")" "the decision is the restart"
  assert_eq shadow "$(ra_field result "$out")" "recorded as shadow"
  assert_eq "" "$(cat "$FAKE_LOG")" "no runtime, scheduler or route command ran"
  assert_eq "controller shadow" "$(ND_STATE_DIR="$ND_STATE_DIR/shadow" ra_journal)" "the shadow journal holds what it would do"
  assert_no_path "$ND_STATE_DIR/state.tsv" "the active state is untouched"
}

t_tick_active_records_request_acknowledgement_then_readiness() {
  local out
  ra_fake linux
  ra_outage_state
  ra_obs "$CASE_DIR/o" unhealthy
  echo new >"$FAKE/ack"
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_rc 0 $? "active pass: $out"
  assert_eq restart-component "$(ra_field action "$out")" "restart decided"
  assert_eq acknowledged "$(ra_field result "$out")" "and acknowledged by the image"
  assert_eq "tor requested
tor acknowledged" "$(ra_journal)" "no readiness in the acknowledging pass"
  # Next pass: still failing inside the readiness window -> nothing recorded.
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq "tor requested
tor acknowledged" "$(ra_journal)" "still failing: readiness is not claimed"
  ra_obs "$CASE_DIR/o" healthy
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq "tor requested
tor acknowledged
tor ready" "$(ra_journal)" "a later healthy observation records readiness"
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq 1 "$(ra_journal | grep -c 'tor ready')" "readiness is recorded once"
  assert_match '^generation	[0-9]+$' "$out" "every pass commits a generation"
}

t_tick_readiness_times_out_as_not_ready() {
  ra_fake linux
  ra_outage_state
  ra_obs "$CASE_DIR/o" unhealthy
  echo new >"$FAKE/ack"
  nd_recovery_tick active "$CASE_DIR/o" >/dev/null
  ND_RECOVERY_READY_S=0 nd_recovery_tick active "$CASE_DIR/o" >/dev/null
  assert_match 'tor not-ready$' "$(ra_journal)" "an acknowledged restart that never works is recorded not-ready"
}

t_tick_skips_while_another_pass_holds_the_lock() {
  local out rc sleeper
  ra_fake linux
  sleep 30 & sleeper=$!
  ln -s "nd-lock:$sleeper:boot-a:$(date +%s):other" "$ND_STATE_DIR/lock"
  ra_obs "$CASE_DIR/o" unhealthy
  out="$(nd_recovery_tick active "$CASE_DIR/o")"; rc=$?
  kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null
  assert_rc 3 "$rc" "a held lock skips the pass"
  assert_eq busy "$(ra_field result "$out")" "reported busy"
  assert_eq "" "$(cat "$FAKE_LOG")" "nothing was run"
}

t_no_code_path_writes_the_unacknowledged_flag() {
  local hits
  # Class sweep: every shipped script, not only the health CLI.
  hits="$(grep -rnE '(touch|>)[[:space:]]*/tmp/tor-restart-flag' "$NICE_DNS_ROOT/health" "$NICE_DNS_ROOT/lib" "$NICE_DNS_ROOT/mac" \
    "$NICE_DNS_ROOT/deb" "$NICE_DNS_ROOT/scripts" "$NICE_DNS_ROOT"/install-*.sh 2>/dev/null | grep -v ':[0-9]*:[[:space:]]*#')"
  assert_eq "" "$hits" "no shipped code touches the flag interface"
}

# ─────────────────────────── gate remediation 1 ─────────────────────────────

t_unreachable_proxy_gets_the_verified_service_restart() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      # The proxy container is not running (exec into it fails), or on macOS
      # does not exist at all: the restart path still falls back once.
      printf 'pi-hole\nunbound\n' >"$FAKE/running"
      : >"$FAKE/restart_changes"; : >"$FAKE/restart_brings_up"
      [ "$plat" = linux ] && : >"$XDG_CONFIG_HOME/containers/systemd/tor-haproxy.container"
      printf 'schema\tnice-dns-decision/1\naction\trestart-component\ntarget\ttor\nreason\ttest\n' >"$CASE_DIR/dec"
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-20 3)"; rc=$?
      assert_rc 0 "$rc" "$plat: an unreachable proxy is restarted by the service fallback: $out"
      assert_match '^result	unreachable$' "$out" "$plat: the in-image request reports unreachable first"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: the fallback is acknowledged by the container coming back"
      assert_match 'service acknowledged' "$(ra_journal)" "$plat: journal"
    ) || exit 1
  done
}

t_lost_lock_stops_every_action_before_it_changes_anything() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      export ND_RECOVERY_LOCK_TOKEN=not-the-holder
      out="$(request_recovery tor ra-21)"; rc=$?
      assert_rc 5 "$rc" "$plat: request refused without the lock"
      assert_no_path "$FAKE/ctl/tor-restart-request" "$plat: no request was written"
      : >"$FAKE/restart_changes"
      out="$(nd_recovery_restart_service ra-22)"; rc=$?
      assert_rc 5 "$rc" "$plat: service restart refused without the lock"
      assert_not_match 'systemctl|launchctl' "$(cat "$FAKE_LOG")" "$plat: no service command ran"
      out="$(repair_runtime containers-missing ra-23)"; rc=$?
      assert_rc 5 "$rc" "$plat: repair refused without the lock"
      assert_eq 3 "$(ra_journal | grep -c 'lock-lost$')" "$plat: each stop is journalled"
    ) || exit 1
  done
}

t_waits_are_bounded_in_wall_clock_seconds() {
  local out start el
  ra_fake linux
  # Every exec takes 2 s; the acknowledgement wait is 3 s. Counting passes
  # (not seconds) would wait 3 x (2 + 1) s for the answer loop alone.
  echo 2 >"$FAKE/slow"
  export ND_RECOVERY_ACK_S=3
  start="$(date +%s)"
  out="$(request_recovery tor ra-24)"
  el=$(( $(date +%s) - start ))
  assert_eq not-acknowledged "$(ra_field result "$out")" "no answer"
  # test + cat generation + write + one or two reads, each 2 s, then stop.
  [ "$el" -le 13 ] || fail "the acknowledgement wait took ${el}s; it must stop at its wall-clock budget"
}

ra_route_state() {
  local tok now
  now="$(date +%s)"
  printf 'schema\tnice-dns-controller-state/1\nboot_id\tboot-a\nupdated\t%s\nstarted\t%s\nroute\tcloudflare-onion\noutage_since\t-\noutage_restarts\t0\nlast_action\t-\nlast_action_at\t-\nrecovery_at\t-\nstreak\tcloudflare-onion\t9\t1\t1\n' \
    "$((now - 60))" "$((now - 7200))" >"$CASE_DIR/seed"
  tok="$(nd_state_lock)" || fail "seed lock"
  nd_state_commit "$tok" 0 "$CASE_DIR/seed" >/dev/null || fail "seed commit"
  nd_state_unlock "$tok"
}

ra_obs_onion_down() {
  { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
    printf 'obs\troute:cloudflare-onion\tunhealthy\t900\tp\nobs\troute:cloudflare-exit\thealthy\t900\tp\n'
    printf 'obs\troute:quad9-exit\thealthy\t900\tp\nobs\troute:cloudflare-legacy\thealthy\t900\tp\n'; } >"$1"
}

# apply_route is replaced per step; nd_recovery_apply calls it.
# shellcheck disable=SC2329
t_tick_records_a_route_only_once_applied() {
  local out
  ra_fake linux
  ra_route_state
  ra_obs_onion_down "$CASE_DIR/o"
  # No route directory mounted: route control is unavailable.
  apply_route() { echo called >>"$CASE_DIR/applied"; printf 'result\tapplied\n'; return 0; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq switch-route "$(ra_field action "$out")" "the policy wants the exit"
  assert_eq unmanaged "$(ra_field result "$out")" "without a route directory nothing is attempted"
  assert_no_path "$CASE_DIR/applied" "apply_route was not called"
  assert_eq cloudflare-onion "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "the state keeps the route that runs"
  assert_eq "" "$(ra_journal)" "nothing is journalled for an unavailable route control"
  # A route directory exists and the switch fails: not recorded, retried.
  mkdir -m 700 "$ND_ROUTE_DIR"
  printf 'schema\tnice-dns-route-desired/1\nroute\tcloudflare-onion\ngeneration\t50\n' >"$ND_ROUTE_DIR/desired.tsv"
  apply_route() { printf '%s %s\n' "$1" "$2" >>"$CASE_DIR/applied"; printf 'result\trestored\n'; return 1; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq restored "$(ra_field result "$out")" "the failed switch is reported"
  assert_eq cloudflare-onion "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "a failed switch is not recorded as selected"
  assert_match '^cloudflare-exit 5[1-9]$' "$(head -n 1 "$CASE_DIR/applied")" "the route generation is above the route layer's own (50)"
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq 2 "$(wc -l <"$CASE_DIR/applied" | tr -d ' ')" "the next pass tries the switch again"
  apply_route() { printf '%s %s\n' "$1" "$2" >>"$CASE_DIR/applied"; printf 'result\tapplied\n'; return 0; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq applied "$(ra_field result "$out")" "applied"
  assert_eq cloudflare-exit "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "only an applied switch is recorded"
}

# BL-023 (Stage 1 gate, Tier-2 I4): a pass that saw a fresh proxy and whose
# switch to the exit failed (Unbound's control socket is not up yet while its
# start waits for the route) must not record the new proxy generation:
# otherwise the next pass no longer sees the proxy as fresh, keeps the onion
# in its state, and never reconciles with the exit the start put in place.
# shellcheck disable=SC2329
t_failed_switch_on_a_fresh_proxy_is_retried_as_fresh() {
  local out old=aaaaaaaaaaaaaaaa new=bbbbbbbbbbbbbbbb now tok
  ra_fake linux
  now="$(date +%s)"
  printf 'schema\tnice-dns-controller-state/1\nboot_id\tboot-a\nupdated\t%s\nstarted\t%s\nroute\tcloudflare-onion\noutage_since\t-\noutage_restarts\t0\nlast_action\t-\nlast_action_at\t-\nrecovery_at\t-\nproxy_gen\t%s\nstreak\tcloudflare-onion\t9\t0\t0\n' \
    "$((now - 60))" "$((now - 7200))" "$old" >"$CASE_DIR/seed"
  tok="$(nd_state_lock)" || fail "seed lock"
  nd_state_commit "$tok" 0 "$CASE_DIR/seed" >/dev/null || fail "seed commit"
  nd_state_unlock "$tok"
  { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\nobs\tproxy\thealthy\t5\tgeneration:%s\n' "$new"
    printf 'obs\troute:cloudflare-onion\thealthy\t900\tp\nobs\troute:cloudflare-exit\thealthy\t900\tp\n'
    printf 'obs\troute:quad9-exit\thealthy\t900\tp\nobs\troute:cloudflare-legacy\thealthy\t900\tp\n'; } >"$CASE_DIR/o"
  mkdir -m 700 "$ND_ROUTE_DIR"
  printf 'schema\tnice-dns-route-desired/1\nroute\tcloudflare-exit\ngeneration\t8\n' >"$ND_ROUTE_DIR/desired.tsv"
  apply_route() { printf '%s %s\n' "$1" "$2" >>"$CASE_DIR/applied"; printf 'result\trefused\n'; return 2; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq switch-route "$(ra_field action "$out")" "a fresh proxy: the policy drops the onion and wants the exit"
  assert_eq cloudflare-exit "$(ra_field target "$out")" "the exit"
  assert_eq cloudflare-onion "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "the failed switch is not recorded"
  assert_eq "$old" "$(nd_state_load | awk -F '\t' '$1 == "proxy_gen" { print $2 }')" "nor is the proxy generation: the next pass is fresh again"
  apply_route() { printf '%s %s\n' "$1" "$2" >>"$CASE_DIR/applied"; printf 'result\tunchanged\n'; return 0; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq switch-route "$(ra_field action "$out")" "the next pass decides the switch again"
  assert_eq cloudflare-exit "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "now recorded"
  assert_eq "$new" "$(nd_state_load | awk -F '\t' '$1 == "proxy_gen" { print $2 }')" "with the generation it was decided for"
}

t_readiness_is_per_request_and_corroborated_by_unbound() {
  local now
  ra_fake linux
  now="$(date +%s)"
  # Two actions acknowledged before either became ready, plus one whose
  # route stays down.
  { printf 'schema\tnice-dns-recovery-journal/1\n'
    printf '%s\tnd-1\ttor\tacknowledged\tx\n' "$((now - 30))"
    printf '%s\tnd-2\troute:cloudflare-exit\tacknowledged\tx\n' "$((now - 20))"
    printf '%s\tnd-3\troute:quad9-exit\tacknowledged\tx\n' "$((now - 10))"; } >"$ND_STATE_DIR/recovery.tsv"
  { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
    printf 'obs\troute:cloudflare-onion\tunhealthy\t9\tp\nobs\troute:cloudflare-exit\thealthy\t9\tp\n'
    printf 'obs\troute:quad9-exit\tunhealthy\t9\tp\nobs\troute:cloudflare-legacy\thealthy\t9\tp\n'; } >"$CASE_DIR/o"
  echo 1 >"$FAKE/unbound_probe_rc"
  _nd_rec_readiness "$CASE_DIR/o" "$now"
  assert_not_match 'nd-1	tor	ready' "$(cat "$ND_STATE_DIR/recovery.tsv")" "Tor is not ready while Unbound cannot resolve over its route"
  assert_match 'nd-2	route:cloudflare-exit	ready' "$(cat "$ND_STATE_DIR/recovery.tsv")" "the switched-to route is ready: it answers"
  assert_not_match 'nd-3	route:quad9-exit	ready' "$(cat "$ND_STATE_DIR/recovery.tsv")" "a route switch waits for its own route, not any route"
  echo 0 >"$FAKE/unbound_probe_rc"
  _nd_rec_readiness "$CASE_DIR/o" "$now"
  assert_match 'nd-1	tor	ready	observed working .*Unbound resolves over its route' "$(cat "$ND_STATE_DIR/recovery.tsv")" "the earlier Tor restart gets its readiness, corroborated"
  assert_eq 1 "$(grep -c 'nd-2	route:cloudflare-exit	ready' "$ND_STATE_DIR/recovery.tsv")" "readiness is recorded once per request"
  printf '%s\tnd-4\ttor\tacknowledged\tx\n' "$now" >>"$ND_STATE_DIR/recovery.tsv"
  echo 127 >"$FAKE/unbound_probe_rc"
  _nd_rec_readiness "$CASE_DIR/o" "$now"
  assert_match 'nd-4	tor	ready	.*uncorroborated' "$(cat "$ND_STATE_DIR/recovery.tsv")" "an Unbound image without probe-route is ready but marked uncorroborated"
  # The compat route answering is not evidence for Tor's identity routes.
  { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
    printf 'obs\troute:cloudflare-onion\tunhealthy\t9\tp\nobs\troute:cloudflare-exit\tunhealthy\t9\tp\n'
    printf 'obs\troute:quad9-exit\tunhealthy\t9\tp\nobs\troute:cloudflare-legacy\thealthy\t9\tp\n'; } >"$CASE_DIR/o2"
  printf '%s\tnd-5\ttor\tacknowledged\tx\n' "$now" >>"$ND_STATE_DIR/recovery.tsv"
  echo 0 >"$FAKE/unbound_probe_rc"
  _nd_rec_readiness "$CASE_DIR/o2" "$now"
  assert_not_match 'nd-5	tor	ready' "$(cat "$ND_STATE_DIR/recovery.tsv")" "only an identity route counts for Tor readiness"
}

t_two_processes_racing_one_tick_wins() {
  local a b
  ra_fake linux
  ra_outage_state
  ra_obs "$CASE_DIR/o" unhealthy
  echo new >"$FAKE/ack"; echo 2 >"$FAKE/slow"
  for a in 1 2; do
    bash -c 'set -uo pipefail; . "$1/lib/recovery.sh" && nd_recovery_tick active "$2"' _ "$NICE_DNS_ROOT" "$CASE_DIR/o" >"$CASE_DIR/tick.$a" 2>&1 &
    sleep 1
  done
  wait
  a="$(ra_field result "$(cat "$CASE_DIR/tick.1")")"; b="$(ra_field result "$(cat "$CASE_DIR/tick.2")")"
  assert_eq busy "$b" "the second process finds the lock held: $(cat "$CASE_DIR/tick.2")"
  assert_ne busy "$a" "the first process acts: $(cat "$CASE_DIR/tick.1")"
  assert_eq 1 "$(grep -c ' exec tor-haproxy sh -c ' "$FAKE_LOG")" "one restart request written in total"
}

# apply_route is replaced; nd_recovery_apply calls it.
# shellcheck disable=SC2329
t_tick_records_a_route_that_already_runs() {
  local out
  ra_fake linux
  ra_route_state
  ra_obs_onion_down "$CASE_DIR/o"
  mkdir -m 700 "$ND_ROUTE_DIR"
  # The exit already runs (for example seeded at install): apply_route
  # succeeds with nothing to reload.
  apply_route() { echo "$1" >>"$CASE_DIR/applied"; printf 'result\tunchanged\nroute\t%s\n' "$1"; return 0; }
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq unchanged "$(ra_field result "$out")" "reported unchanged"
  assert_eq cloudflare-exit "$(nd_state_load | awk -F '\t' '$1 == "route" { print $2 }')" "a route that already runs is recorded"
  out="$(nd_recovery_tick active "$CASE_DIR/o")"
  assert_eq no-op "$(ra_field action "$out")" "and the next pass does not decide the switch again"
  assert_eq 1 "$(wc -l <"$CASE_DIR/applied" | tr -d ' ')" "apply_route ran once"
}

t_unbound_without_probe_tool_is_ready_uncorroborated_on_both_platforms() {
  # Live evidence (Sub-plan 3 Task 2.3, mac): the deployed Unbound image has
  # no nice-dns-unbound-start; Apple container reports a missing executable
  # as exit 1, so an acknowledged, working Tor restart was never ready.
  local plat now
  for plat in linux macos; do
    (
      ra_fake "$plat"
      now="$(date +%s)"
      { printf 'schema\tnice-dns-recovery-journal/1\n'; printf '%s\tnd-1\ttor\tacknowledged\tx\n' "$((now - 30))"; } >"$ND_STATE_DIR/recovery.tsv"
      { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
        printf 'obs\troute:cloudflare-exit\thealthy\t9\tp\n'; } >"$CASE_DIR/o-$plat"
      echo missing >"$FAKE/unbound_probe_rc"
      _nd_rec_readiness "$CASE_DIR/o-$plat" "$now"
      assert_match 'nd-1	tor	ready	.*uncorroborated' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: an Unbound image without the tool is ready, marked uncorroborated"
    ) || exit 1
  done
}

# BL-054: readiness named "no probe-route" whatever was missing; the image's
# probe-route itself says which program it lacks.
t_readiness_names_the_program_the_image_lacks_BL_054() {
  local plat now
  for plat in linux macos; do
    (
      ra_fake "$plat"
      now="$(date +%s)"
      { printf 'schema\tnice-dns-recovery-journal/1\n'; printf '%s\tnd-1\ttor\tacknowledged\tx\n' "$((now - 30))"; } >"$ND_STATE_DIR/recovery.tsv"
      { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
        printf 'obs\troute:cloudflare-exit\thealthy\t9\tp\n'; } >"$CASE_DIR/o-$plat"
      echo nodig >"$FAKE/unbound_probe_rc"
      _nd_rec_readiness "$CASE_DIR/o-$plat" "$now"
      assert_match 'nd-1	tor	ready	.*uncorroborated: the Unbound image has no dig$' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: BL-054: the reason names the missing program"
      assert_not_match 'no probe-route' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: BL-054: not the tool, which is there"
    ) || exit 1
  done
}

# BL-054: a route switch whose include never became visible in the container
# was journalled as "apply_route exit 3", and its detail called it a failed
# reload_keep_cache. The journal now carries the detail, which says timeout.
t_a_visibility_timeout_is_journalled_as_a_timeout_BL_054() {
  local out rc
  ra_fake linux
  ra_route_state
  out="$(seed_route cloudflare-onion 1)"; assert_rc 0 $? "an onion include: $out"
  # The fake container shows no include at all: the wait for it times out.
  export ND_ROUTE_READBACK_SECONDS=1
  printf 'schema\tnice-dns-decision/1\naction\tswitch-route\ntarget\tcloudflare-exit\nreason\ttest\n' >"$CASE_DIR/dec"
  out="$(nd_recovery_apply "$CASE_DIR/dec" ra-31 2)"; rc=$?
  assert_nonzero "$rc" "BL-054: the switch does not take: $out"
  assert_match 'timeout' "$(ra_field detail "$out")" "BL-054: apply_route's detail says timeout"
  assert_not_match 'reload_keep_cache failed' "$out" "BL-054: not a failed reload, which never ran"
  assert_match 'ra-31	route:cloudflare-exit	not-acknowledged	apply_route exit [0-9]+: .*timeout' "$(cat "$ND_STATE_DIR/recovery.tsv")" "BL-054: and the journal says timeout"
}

# BL-054 (Stage 2 gate, Tier-2 I1): the route layer folds an exec's stderr
# into its reasons (reload, probe-route, check-route); podman's storage
# warning came first there and became the reason.
t_a_failed_reload_is_named_by_its_error_not_podmans_warning_BL_054() {
  local out
  ra_fake linux
  out="$(seed_route cloudflare-onion 1)"; assert_rc 0 $? "an onion include: $out"
  # The container sees the include the host wrote; only the reload fails.
  cp "$ND_ROUTE_DIR/forward-route.conf" "$FAKE/ctl/forward-route.conf"
  : >"$FAKE/reload_fails"
  _nd_route_reload
  assert_nonzero $? "BL-054: the reload fails"
  assert_match '^reload_keep_cache failed: error: reload failed' "$_ND_RELOAD_WHY" "BL-054: named by the control client's error"
  assert_not_match "storage 'driver'" "$_ND_RELOAD_WHY" "BL-054: never by podman's warning"
  out="$(_nd_route_x 5 sh -c 'echo "time=\"x\" level=warning msg=\"The storage '"'"'driver'"'"' option should be set\"" >&2; echo "real error" >&2; exit 1' 2>&1)"
  assert_eq 'real error' "$out" "BL-054: every route exec's stderr leaves without the warning"
}

# BL-054: the repair of a missing container did not say which one it started.
t_a_missing_containers_repair_names_it_BL_054() {
  local plat out
  for plat in linux macos; do
    (
      ra_fake "$plat"
      printf 'pi-hole\ntor-haproxy\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"; : >"$FAKE_LOG"
      out="$(repair_runtime containers-missing ra-32 unbound)"
      assert_rc 0 $? "$plat: the repair: $out"
      assert_match 'ra-32	runtime	requested	repair of containers-missing: .*unbound' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: BL-054: the request names the missing container"
      assert_match 'ra-32	runtime	acknowledged	containers-missing \(unbound\)' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: BL-054: and so does the acknowledgement"
      if [ "$plat" = linux ]; then
        assert_match 'start unbound\.service' "$(cat "$ND_STATE_DIR/recovery.tsv")" "linux: BL-054: the unit it started"
      fi
    ) || exit 1
  done
}

t_macos_restart_rebuilds_even_when_the_cache_answers() {
  # Live evidence (Sub-plan 3 Task 2.3, run 20260926T124836Z-31c322f9, mac):
  # with Tor frozen, both service fallbacks ran `launchctl kickstart -k` and
  # mac/start-container.sh logged "stack already healthy ... reusing existing
  # state": its fast path took Pi-hole's cached answer as chain health, so the
  # proxy never restarted and the controller escalated.
  # 1. The controller's restart leaves a request the agent honours.
  local sc="$NICE_DNS_ROOT/mac/start-container.sh" out
  (
    ra_fake macos
    export XDG_STATE_HOME="$CASE_DIR/xdg"
    nd_platform_restart_proxy tor-haproxy 5 "$TMPDIR"
    assert_file "$XDG_STATE_HOME/nice-dns/restart-requested" "the restart leaves its request for the agent"
    assert_match '^launchctl kickstart -k gui/[0-9]+/org\.nice-dns\.start-container$' "$(cat "$FAKE_LOG")" "then kicks the agent"
    # A kickstart that fails leaves no request behind: a stale one would force
    # a later, unrequested rebuild (close-out evaluator, Minor).
    rm -f "$XDG_STATE_HOME/nice-dns/restart-requested"; touch "$FAKE/launchctl_fails"
    nd_platform_restart_proxy tor-haproxy 5 "$TMPDIR"
    assert_nonzero "$?" "a failed kickstart fails the restart"
    assert_no_path "$XDG_STATE_HOME/nice-dns/restart-requested" "and withdraws its request"
    rm -f "$FAKE/launchctl_fails"
  ) || exit 1
  # 2. The agent's fast path, run from the script's own functions with stubs.
  sed -n '/^dns_healthy() {/,/^}/p; /^route_verified() {/,/^}/p; /^fast_path_ok() {/,/^}/p; /^keep_running_stack() {/,/^}/p' "$sc" >"$CASE_DIR/fp.sh"
  assert_match 'fast_path_ok' "$(cat "$CASE_DIR/fp.sh")" "the fast-path decision is a function of the script"
  cat >"$CASE_DIR/run.sh" <<'RUN'
set -u
PIHOLE_IP=172.31.240.250 HEALTH_PROBE=cloudflare.com TOR_CONTAINER=tor-haproxy
RESTART_REQUEST="$W/restart-requested"
log() { printf 'log: %s\n' "$*"; }
stack_addressed_correctly() { return 0; }
dig() { printf '104.16.132.229\n'; }   # Pi-hole answers (from cache)
container() {
  case "$MODE" in
    ok) echo "port=853 name=tor.cloudflare-dns.com result=ok rcode=NOERROR ms=400" ;;
    frozen) echo "port=853 name=tor.cloudflare-dns.com result=no-answer rcode=- ms=10010 error=timeout"; return 1 ;;
    old) echo 'Error: failed to start process (cause: "internalError: "failed to find target executable /usr/local/bin/nice-dns-route-probe"")' >&2; return 1 ;;
  esac
}
. "$W/fp.sh"
if fast_path_ok; then echo decision=keep; else echo decision=rebuild; fi
# The agent's next step keeps a correctly addressed stack unless the
# controller asked for the restart (live run 20260926T143428Z-75c41c54:
# "restart requested ... rebuilding", then "stack running on expected
# addresses; leaving it alone").
if keep_running_stack; then echo stack=kept; else echo stack=rebuilt; fi
RUN
  f() { W="$CASE_DIR" MODE="$1" bash "$CASE_DIR/run.sh" 2>&1; }
  out="$(f ok)"
  assert_match 'decision=keep' "$out" "a verified route and an answering Pi-hole keep the stack"
  assert_match 'stack=kept' "$out" "and a correctly addressed stack is left alone"
  assert_match 'decision=rebuild' "$(f frozen)" "a cached answer in front of a dead route is rebuilt"
  out="$(f old)"
  assert_match 'decision=keep' "$out" "an image without the probe is judged as before (Pi-hole answers)"
  assert_match 'no verifying probe in tor-haproxy' "$out" "and the log says the route was not verified (second-pass review)"
  printf 'nd-1-svc\n' >"$CASE_DIR/restart-requested"
  out="$(f ok)"
  assert_match 'decision=rebuild' "$out" "a restart the controller requested always rebuilds"
  assert_match 'restart requested by the controller \(nd-1-svc\)' "$out" "and says so"
  assert_match 'stack=rebuilt' "$out" "and the stack is rebuilt, not left alone because its addresses are right"
  assert_no_path "$CASE_DIR/restart-requested" "the request is consumed once"
  assert_match 'decision=keep' "$(f ok)" "the next start judges the stack again"
}

t_shadow_route_decision_writes_nothing_to_stderr() {
  # The mac agent's error log held "mv: .../next.2: No such file or directory"
  # for every shadow switch-route pass: `[ shadow ] || awk ... && mv ...` ran
  # the mv in shadow mode.
  (
    ra_fake linux
    { printf 'schema\tnice-dns-observations/1\nobs\truntime\thealthy\t5\trunning: x\n'
      printf 'obs\troute:cloudflare-onion\thealthy\t9\tp\nobs\troute:cloudflare-exit\thealthy\t9\tp\n'
      printf 'obs\troute:quad9-exit\thealthy\t9\tp\nobs\troute:cloudflare-legacy\thealthy\t9\tp\n'; } >"$CASE_DIR/o"
    out="$(nd_recovery_tick shadow "$CASE_DIR/o" 2>"$CASE_DIR/err")"
    assert_match '^action	switch-route$' "$out" "a first pass with healthy routes selects one"
    assert_match '^result	shadow$' "$out" "and only records it"
    assert_eq "" "$(cat "$CASE_DIR/err")" "nothing on stderr"
  ) || exit 1
}

t_proxy_restart_goes_straight_to_the_service_restart() {
  # The policy's second restart of an outage (target proxy): no in-image
  # request, one service restart, acknowledged by a new container start.
  local plat
  for plat in linux macos; do
    (
      ra_fake "$plat"
      export XDG_STATE_HOME="$CASE_DIR/xdg-$plat"
      printf 'schema\tnice-dns-decision/1\naction\trestart-component\ntarget\tproxy\nreason\tx\n' >"$CASE_DIR/d-$plat"
      ( sleep 1; echo t1-new >"$FAKE/started" ) &
      ND_RECOVERY_LOCK_TOKEN="$(nd_state_lock)" nd_recovery_apply "$CASE_DIR/d-$plat" nd-9 5 >"$CASE_DIR/out-$plat" 2>&1
      assert_rc 0 $? "$plat: the proxy restart is acknowledged: $(cat "$CASE_DIR/out-$plat")"
      assert_eq "service requested
service acknowledged" "$(ra_journal)" "$plat: straight to the service restart, acknowledged"
      assert_no_path "$FAKE/ctl/tor-restart-request" "$plat: no in-image request"
    ) || exit 1
  done
}

t_macos_stopped_container_has_no_generation() {
  # Live run 20260926T162022Z-955da358 (mac): a service restart was
  # acknowledged with the generation "tor-haproxy stopped MB", read from the
  # stopped container's row (no STARTED; its last field is the memory unit).
  # A stopped row is not a start; only a running row's start time counts.
  (
    ra_fake macos
    printf 'pi-hole\nunbound\n' >"$FAKE/running"; printf 'tor-haproxy\n' >"$FAKE/stopped"
    out="$(nd_platform_container_generation tor-haproxy 5 "$TMPDIR" 2>&1)"
    assert_nonzero $? "a stopped proxy has no generation: $out"
    assert_not_match 'MB' "$out" "and none is invented from its memory column"
    printf 'pi-hole\nunbound\ntor-haproxy\n' >"$FAKE/running"; : >"$FAKE/stopped"; echo 2026-09-26T16:49:00Z >"$FAKE/started"
    assert_eq 'tor-haproxy running 2026-09-26T16:49:00Z' "$(nd_platform_container_generation tor-haproxy 5 "$TMPDIR")" "a running proxy's generation is its start time"
  ) || exit 1
}

t_macos_agent_refetches_bridges_only_without_a_usable_set() {
  # Gate evaluator, Material 2: after a failed bootstrap the agent ran the raw
  # Moat fetcher over a usable set (no lock, no base check, no .prev), the
  # same class d934ed5 removed from the controller. The raw fetch is now the
  # bootstrap exception only (no usable set), as on Linux; re-selecting a
  # usable set is the controller's evaluated refresh.
  local sc="$NICE_DNS_ROOT/mac/start-container.sh" out
  sed -n '/^bridges_rotate_needed() {/,/^}/p' "$sc" >"$CASE_DIR/rot.sh"
  assert_match 'bridges_rotate_needed' "$(cat "$CASE_DIR/rot.sh")" "the decision is a function of the script"
  cat >"$CASE_DIR/rot-run.sh" <<'RUN'
set -u
BRIDGE_SENTINEL="$W/sentinel"
log() { printf 'log: %s\n' "$*"; }
load_bridges() { [ "$USABLE" = 1 ]; }
. "$W/rot.sh"
if bridges_rotate_needed; then echo rotate=yes; else echo rotate=no; fi
RUN
  out="$(W="$CASE_DIR" USABLE=0 bash "$CASE_DIR/rot-run.sh")"
  assert_match 'rotate=yes' "$out" "no usable set: the bootstrap fetch runs"
  : >"$CASE_DIR/sentinel"
  out="$(W="$CASE_DIR" USABLE=1 bash "$CASE_DIR/rot-run.sh")"
  assert_match 'rotate=no' "$out" "a failed bootstrap with a usable set does not overwrite it"
  assert_match 'controller' "$out" "and says the controller's evaluated refresh re-selects"
  assert_no_path "$CASE_DIR/sentinel" "the sentinel is cleared either way"
  out="$(W="$CASE_DIR" USABLE=1 bash "$CASE_DIR/rot-run.sh")"
  assert_match 'rotate=no' "$out" "a usable set after a clean bootstrap is reused"
}

# BL-037: the agent waited 60 x 5 s for Tor, while the proxies give Tor 300 s
# from a later moment and then print their own warning (tor-socat "Tor did
# not bootstrap in time", tor-haproxy "Tor did not bootstrap in 5 minutes").
# A slow Tor was read as a bad bridge set: the sentinel was armed and the
# stack rebuilt. The agent now waits 72 x 5 s; the proxy's own warning is
# logged and leaves the bridges and the stack to the controller; only a Tor
# that printed neither line arms the sentinel. Steps 5a and 5b of the agent
# run as written, with stubs (sleep is a no-op: the short fixture interval).
t_macos_agent_waits_out_a_slow_tor_BL_037() {
  local sc="$NICE_DNS_ROOT/mac/start-container.sh" out m
  sed -n '/^tor_bootstrapped() {/,/^}/p; /^wait_for_tor_bootstrap() {/,/^}/p' "$sc" >"$CASE_DIR/tor.sh"
  sed -n '/^# 5a) /,/^# 6) /p' "$sc" >"$CASE_DIR/settle.sh"
  assert_match 'wait_for_tor_bootstrap' "$(cat "$CASE_DIR/tor.sh")" "BL-037: the wait is a function of the agent"
  assert_match 'BRIDGE_SENTINEL' "$(cat "$CASE_DIR/settle.sh")" "BL-037: steps 5a and 5b are blocks of the agent"
  cat >"$CASE_DIR/settle-run.sh" <<'RUN'
set -euo pipefail
TOR_CONTAINER=tor-socat
BRIDGE_SENTINEL="$W/sentinel"
log() { printf 'log: %s\n' "$*"; }
sleep() { :; }
container() {
  local n
  n=$(( $(cat "$W/n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$W/n"
  case "$MODE" in
    late) [ "$n" -lt 65 ] || echo "nice-dns: tor bootstrapped successfully" ;;
    socat-cap) [ "$n" -lt 3 ] || echo "WARNING: Tor did not bootstrap in time, starting socat anyway." ;;
    haproxy-cap) [ "$n" -lt 3 ] || echo "WARNING: Tor did not bootstrap in 5 minutes." ;;
    silent) ;;
  esac
  # The log goes on after its marker, longer than a pipe buffer, as a real
  # one does (a reader that stops at the marker must not fail the read).
  i=0; while [ "$i" -lt 1500 ]; do echo "[notice] filler line $i of a long tor log ......"; i=$((i + 1)); done
}
wait_for_chain() { return 1; }
rebuild_stack() { echo REBUILD; return 1; }
. "$W/tor.sh"
. "$W/settle.sh"
echo reached-step-6
RUN
  for m in late socat-cap haproxy-cap silent; do
    rm -f "$CASE_DIR/sentinel" "$CASE_DIR/n"
    out="$(W="$CASE_DIR" MODE="$m" bash "$CASE_DIR/settle-run.sh" 2>&1)"
    case "$m" in
      late)
        assert_no_path "$CASE_DIR/sentinel" "BL-037: a Tor that bootstraps at try 65 arms no sentinel: $out"
        assert_match 'log: tor bootstrapped' "$out" "BL-037: and is waited for"
        assert_not_match 'REBUILD' "$out" "BL-037: and the stack is not rebuilt" ;;
      socat-cap|haproxy-cap)
        assert_no_path "$CASE_DIR/sentinel" "BL-037: $m: the proxy's own warning arms no sentinel: $out"
        assert_match 'Tor did not bootstrap in' "$out" "BL-037: $m: the agent logs the proxy's line"
        assert_not_match 'REBUILD' "$out" "BL-037: $m: and does not rebuild the stack"
        assert_eq 3 "$(cat "$CASE_DIR/n")" "BL-037: $m: and stops waiting at the warning" ;;
      silent)
        assert_file "$CASE_DIR/sentinel" "BL-037: a Tor that printed neither line arms the sentinel: $out"
        assert_eq 72 "$(cat "$CASE_DIR/n")" "BL-037: after 72 tries"
        assert_match 'REBUILD' "$out" "BL-037: and the one rebuild is tried, as before" ;;
    esac
  done
}

t_unbound_probe_route_is_bounded() {
  # nice-dns-unbound-start probe-route is the host-side readiness
  # corroboration (DEC-006) and, since the Sub-plan 3 close-out, Unbound's
  # container health check. dig 9.20 does not bound a TLS session by +time
  # (Sub-plan 3 Task 2.3, the proxies' route probe: 20-30 s at +time=3), so
  # the whole dig runs under timeout(1). Run here on the host under busybox
  # sh (the image's shell) with the route file moved and dig stubbed to hang.
  local bb sh b s t0 t1 out rc
  bb="$(command -v busybox)" || { echo "SKIP-REASON: no busybox for the image's shell" >&2; return 1; }
  b="$CASE_DIR/bin"; mkdir -p "$b"
  for t in awk sed head cat printf timeout sleep; do ln -sf "$bb" "$b/$t"; done
  printf '#!%s sh\nexec sleep 60\n' "$bb" >"$b/dig"
  printf '#!%s sh\nprintf "%%s\\n" "%s"\n' "$bb" "$CASE_DIR/ca.pem" >"$b/unbound-checkconf"
  chmod +x "$b/dig" "$b/unbound-checkconf"; : >"$CASE_DIR/ca.pem"
  printf 'forward-zone:\n  name: "."\n  forward-tls-upstream: yes\n  forward-addr: 127.0.0.1@18532#one.one.one.one\n' >"$CASE_DIR/route.conf"
  s="$CASE_DIR/start.sh"
  sed "s|^ROUTE=.*|ROUTE=$CASE_DIR/route.conf|" "$NICE_DNS_ROOT/unbound/start.sh" >"$s"
  t0="$(date +%s)"
  out="$(PATH="$b" NICE_DNS_PROBE_TIMEOUT=2 "$bb" sh "$s" probe-route 2>&1)"; rc=$?
  t1="$(date +%s)"
  assert_ne 0 "$rc" "a probe whose dig never answers fails: $out"
  [ $((t1 - t0)) -le 10 ] || fail "probe-route ran $((t1 - t0)) s with a 2 s bound: $out"
  assert_match 'forwarder=127\.0\.0\.1@18532#one\.one\.one\.one .*rcode=- error=timeout' "$out" "the expiry is reported as a timeout"
}

# ─────────────────────────── fakes: Unbound restart ─────────────────────────

# ra_ub_obs <file> <verdict> <reason>: routes healthy, with an unbound record.
ra_ub_obs() { ra_obs "$1" healthy; printf 'obs\tunbound\t%s\t40\t%s\n' "$2" "$3" >>"$1"; }
ra_dec() { printf 'schema\tnice-dns-decision/1\naction\trestart-component\ntarget\t%s\nreason\ttest\n' "$1" >"$CASE_DIR/dec"; }

t_unbound_restart_journals_requested_acknowledged_ready() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"
      ra_dec unbound
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-u1 7)"; rc=$?
      assert_rc 0 "$rc" "$plat: a new Unbound generation is the acknowledgement: $out"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq unbound "$(ra_field component "$out")" "$plat: component"
      assert_eq "$(printf 'unbound requested\nunbound acknowledged')" "$(ra_journal)" "$plat: no readiness in the acknowledging call"
      if [ "$plat" = linux ]; then
        assert_eq 1 "$(grep -c '^systemctl --user restart unbound.service$' "$FAKE_LOG")" "linux: Unbound alone, once"
        assert_eq 1 "$(grep -c '^systemctl ' "$FAKE_LOG")" "linux: no other unit is touched"
      else
        assert_eq 1 "$(grep -c '^launchctl kickstart -k gui/[0-9]*/org.nice-dns.start-container$' "$FAKE_LOG")" "macos: the stack's kickstart, once"
        assert_file "$HOME/.local/state/nice-dns/restart-requested" "macos: asks the agent to rebuild"
      fi
      # Readiness is a later observation of Unbound itself, not of the routes.
      ra_ub_obs "$CASE_DIR/obs" unhealthy 'control: exit 1'
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_eq "$(printf 'unbound requested\nunbound acknowledged')" "$(ra_journal)" "$plat: still failing, not ready"
      ra_ub_obs "$CASE_DIR/obs" healthy 'control and route answer'
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_eq "$(printf 'unbound requested\nunbound acknowledged\nunbound ready')" "$(ra_journal)" "$plat: ready once observed healthy"
    ) || exit 1
  done
}

t_unbound_restart_without_a_new_generation_is_not_acknowledged() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      ra_dec unbound
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-u2 7)"; rc=$?
      assert_rc 1 "$rc" "$plat: an unchanged generation fails: $out"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq "$(printf 'unbound requested\nunbound not-acknowledged')" "$(ra_journal)" "$plat: journal"
      if [ "$plat" = macos ]; then
        : >"$FAKE/launchctl_fails"
        out="$(nd_recovery_apply "$CASE_DIR/dec" ra-u3 7)"; rc=$?
        assert_rc 1 "$rc" "macos: a failed kickstart"
        assert_eq 0 "$(find "$HOME/.local/state/nice-dns" -name restart-requested | wc -l | tr -d ' ')" "macos: a failed kickstart withdraws the request"
      fi
    ) || exit 1
  done
}

t_unbound_restart_is_refused_without_the_lock_and_in_shadow() {
  local plat out rc i
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"
      ra_dec unbound
      out="$(ND_RECOVERY_LOCK_TOKEN=not-the-holder nd_recovery_apply "$CASE_DIR/dec" ra-u4 7)"; rc=$?
      assert_rc 5 "$rc" "$plat: a lost lock stops it: $out"
      assert_eq "" "$(grep -E '^(systemctl|launchctl)' "$FAKE_LOG")" "$plat: nothing was restarted"
      export ND_POLICY_STARTUP_S=0
      ra_ub_obs "$CASE_DIR/obs" unhealthy 'control: exit 1'
      for i in 1 2 3; do out="$(nd_recovery_tick shadow "$CASE_DIR/obs")"; done
      assert_eq unbound "$(ra_field target "$out")" "$plat: shadow decides the restart"
      assert_eq shadow "$(ra_field result "$out")" "$plat: and only records it"
      assert_eq "" "$(grep -E '^(systemctl|launchctl)' "$FAKE_LOG")" "$plat: shadow runs no restart"
    ) || exit 1
  done
}

t_every_policy_restart_target_has_a_handler() {
  local plat t out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"; echo new >"$FAKE/ack"
      # shellcheck disable=SC2013  # the targets are single words in the source
      for t in $(grep -oE 'action=restart-component target=[a-z-]+' "$NICE_DNS_ROOT/lib/policy.sh" | sed 's/.*target=//' | sort -u); do
        ra_dec "$t"
        # The fake's new generation is per second; each target starts from an old one.
        echo t0-old >"$FAKE/started"
        out="$(nd_recovery_apply "$CASE_DIR/dec" "ra-h-$t" 7)"; rc=$?
        assert_rc 0 "$rc" "$plat: policy target $t has a handler: $out"
      done
      ra_dec no-such-component
      nd_recovery_apply "$CASE_DIR/dec" ra-h-x 7 >/dev/null; assert_rc 2 $? "$plat: an unknown target is refused"
    ) || exit 1
  done
}

# ─────────────────────────── fakes: stack restart ───────────────────────────

t_stack_restart_is_acknowledged_by_a_new_generation() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"
      ra_dec stack
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-s1 7)"; rc=$?
      assert_rc 0 "$rc" "$plat: a new proxy generation: $out"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq "$(printf 'stack requested\nstack acknowledged')" "$(ra_journal)" "$plat: journal"
      if [ "$plat" = linux ]; then
        assert_eq 1 "$(grep -c '^systemctl --user restart nice-dns-pod.service$' "$FAKE_LOG")" "linux: the pod, once"
      else
        assert_eq 1 "$(grep -c '^launchctl kickstart -k gui/[0-9]*/org.nice-dns.start-container$' "$FAKE_LOG")" "macos: the kickstart, once"
      fi
      ra_obs "$CASE_DIR/obs" healthy
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_eq "$(printf 'stack requested\nstack acknowledged\nstack ready')" "$(ra_journal)" "$plat: ready through a route and Unbound"
      rm -f "$FAKE/restart_changes"; : >"$FAKE_LOG"
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-s2 7)"; rc=$?
      assert_rc 1 "$rc" "$plat: an unchanged generation is not acknowledged"
    ) || exit 1
  done
}

t_stack_restart_brings_back_a_missing_proxy() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      printf 'pi-hole\nunbound\n' >"$FAKE/running"; : >"$FAKE/restart_brings_up"; : >"$FAKE/restart_changes"
      printf '[Container]\n' >"$XDG_CONFIG_HOME/containers/systemd/tor-haproxy.container"
      printf 'tor-haproxy\n' >"$FAKE/stopped"
      ra_dec stack
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-s3 7)"; rc=$?
      assert_rc 0 "$rc" "$plat: the proxy is back: $out"
    ) || exit 1
  done
}

t_first_escalation_of_an_outage_is_reported_once() {
  local out tok
  (
    ra_fake linux
    ra_outage_state
    nd_recovery_first_escalation; assert_rc 0 $? "the first escalation of an outage"
    nd_recovery_first_escalation; assert_rc 1 $? "not the second"
    nd_recovery_first_escalation; assert_rc 1 $? "or the third"
    # A later outage is a new one.
    nd_state_load | awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "outage_since" { $2 = 1760000000 } { print }' >"$CASE_DIR/seed2"
    tok="$(nd_state_lock)" || fail "lock"
    nd_state_commit "$tok" 1 "$CASE_DIR/seed2" >/dev/null || fail "commit"
    nd_state_unlock "$tok"
    nd_recovery_first_escalation; assert_rc 0 $? "a new outage reports again"
    nd_state_load | awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "outage_since" { $2 = "-" } { print }' >"$CASE_DIR/seed3"
    tok="$(nd_state_lock)" || fail "lock"
    nd_state_commit "$tok" 2 "$CASE_DIR/seed3" >/dev/null || fail "commit"
    nd_state_unlock "$tok"
    nd_recovery_first_escalation; assert_rc 1 $? "an escalation with no outage is not one"
  ) || exit 1
}

# ─────────────────────────── fakes: repair by name ──────────────────────────

# ra_repair_dec <names>: the decision the policy writes for a missing container.
ra_repair_dec() { printf 'schema\tnice-dns-decision/1\naction\trepair-runtime\ntarget\tcontainers-missing\nreason\truntime fault: containers-missing: %s (running: pi-hole)\n' "$1" >"$CASE_DIR/dec"; }

t_missing_container_is_started_by_name() {
  local out rc
  (
    ra_fake linux
    # The 10-29 fault: Pi-hole active, the proxy unit stopped.
    printf 'pi-hole\nunbound\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"
    ra_repair_dec tor-haproxy
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-n1 7)"; rc=$?
    assert_rc 0 "$rc" "the proxy comes back: $out"
    assert_eq 1 "$(grep -c '^systemctl --user reset-failed tor-haproxy.service$' "$FAKE_LOG")" "its failed state is cleared"
    assert_eq 1 "$(grep -c '^systemctl --user start tor-haproxy.service$' "$FAKE_LOG")" "it is started by name"
    assert_eq 0 "$(grep -c '^systemctl --user start pi-hole.service$' "$FAKE_LOG")" "a running Pi-hole is not what gets started"
    assert_eq "$(printf 'runtime requested\nruntime acknowledged')" "$(ra_journal)" "journal"
    assert_not_match 'restart|exec|kill' "$(cat "$FAKE_LOG")" "nothing running is restarted"

    : >"$FAKE_LOG"; printf 'pi-hole\n' >"$FAKE/running"
    ra_repair_dec 'unbound tor-haproxy'
    nd_recovery_apply "$CASE_DIR/dec" ra-n2 7 >/dev/null
    assert_eq 1 "$(grep -c '^systemctl --user start unbound.service$' "$FAKE_LOG")" "every missing name is started"
    assert_eq 1 "$(grep -c '^systemctl --user start tor-haproxy.service$' "$FAKE_LOG")" "all of them"

    # Only the stack's own names reach systemctl.
    : >"$FAKE_LOG"; printf 'pi-hole\n' >"$FAKE/running"
    ra_repair_dec 'unbound;rm evil.service'
    nd_recovery_apply "$CASE_DIR/dec" ra-n3 7 >/dev/null
    assert_not_match 'evil|;rm' "$(cat "$FAKE_LOG")" "a strange name is dropped"
  ) || exit 1
  (
    ra_fake macos
    printf 'pi-hole\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"
    ra_repair_dec tor-haproxy
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-n4 7)"; rc=$?
    assert_rc 0 "$rc" "macos: the agent recreates it: $out"
    assert_match '^launchctl kickstart gui/[0-9]+/org.nice-dns.start-container$' "$(cat "$FAKE_LOG")" "macos: unchanged"
  ) || exit 1
}

# The refused-socket fault (Task 1.6; .claude/evidence/1.6): reproduced on mint,
# exit 126 with a stale systemd/private, exit 125 with podman's tmp gone too.
t_a_stuck_user_manager_is_repaired_by_a_reexec() {
  local out rc
  (
    ra_fake linux
    printf 'pi-hole\nunbound\n' >"$FAKE/running"
    echo 126 >"$FAKE/exec_status"
    : >"$FAKE/start_fails"; : >"$FAKE/reexec_heals"; : >"$FAKE/start_brings_up"
    ra_repair_dec tor-haproxy
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-m1 7)"; rc=$?
    assert_rc 0 "$rc" "the proxy comes back: $out"
    assert_eq 1 "$(grep -c '^systemctl --user daemon-reexec$' "$FAKE_LOG")" "the manager is re-executed once"
    [ "$(grep -n 'daemon-reexec' "$FAKE_LOG" | cut -d: -f1)" -lt "$(grep -n 'start tor-haproxy' "$FAKE_LOG" | cut -d: -f1)" ] || fail "the re-exec comes before the start"
    assert_eq 0 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "a re-exec that heals needs no pod restart"
    assert_match 'daemon-reexec' "$(cat "$ND_STATE_DIR/recovery.tsv")" "the journal says what the repair did"
    assert_eq "$(printf 'runtime requested\nruntime acknowledged')" "$(ra_journal)" "journal phases"
  ) || exit 1
}

t_a_reset_podman_is_repaired_by_a_pod_restart() {
  local out rc
  (
    ra_fake linux
    printf 'nice-dns-infra\n' >"$FAKE/running"
    echo 125 >"$FAKE/exec_status"
    : >"$FAKE/start_fails"; : >"$FAKE/pod_restart_heals"
    ra_repair_dec 'pi-hole unbound tor-haproxy'
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-m2 7)"; rc=$?
    assert_rc 0 "$rc" "the stack comes back: $out"
    assert_eq 1 "$(grep -c '^systemctl --user daemon-reexec$' "$FAKE_LOG")" "the re-exec is tried first, and once"
    assert_eq 1 "$(grep -c '^systemctl --user restart nice-dns-pod.service$' "$FAKE_LOG")" "then the pod restarts, once"
    assert_match 'nice-dns-pod' "$(cat "$ND_STATE_DIR/recovery.tsv")" "the journal says so"
  ) || exit 1
}

t_an_ordinary_missing_container_gets_no_reexec_or_pod_restart() {
  local out rc
  (
    ra_fake linux
    printf 'pi-hole\nunbound\n' >"$FAKE/running"; : >"$FAKE/start_brings_up"
    ra_repair_dec tor-haproxy
    nd_recovery_apply "$CASE_DIR/dec" ra-m3 7 >/dev/null; assert_rc 0 $? "started by name"
    assert_eq 0 "$(grep -c 'daemon-reexec' "$FAKE_LOG")" "a unit stopped cleanly needs no re-exec"
    assert_eq 0 "$(grep -c 'restart' "$FAKE_LOG")" "nor any restart"
    # A failed start with an ordinary status is not this fault either.
    : >"$FAKE_LOG"; printf 'pi-hole\nunbound\n' >"$FAKE/running"; rm -f "$FAKE/start_brings_up"
    echo 1 >"$FAKE/exec_status"; : >"$FAKE/start_fails"
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-m4 7)"; rc=$?
    assert_rc 1 "$rc" "still missing is not acknowledged: $out"
    assert_eq 0 "$(grep -c -e 'daemon-reexec' -e 'nice-dns-pod' "$FAKE_LOG")" "exit 1 restarts nothing"
    assert_match 'not-acknowledged' "$(ra_journal)" "and it is journalled, not silent"
  ) || exit 1
}

t_the_pod_restart_repair_is_rate_limited() {
  (
    ra_fake linux
    printf 'pi-hole\nunbound\n' >"$FAKE/running"
    echo 125 >"$FAKE/exec_status"; : >"$FAKE/start_fails"
    ra_repair_dec tor-haproxy
    nd_recovery_apply "$CASE_DIR/dec" ra-p1 7 >/dev/null
    assert_eq 1 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "the first failed repair restarts the pod"
    nd_recovery_apply "$CASE_DIR/dec" ra-p2 7 >/dev/null
    assert_eq 1 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "the next, a cooldown later, does not: Pi-hole is still serving"
    assert_match 'not-acknowledged' "$(ra_journal)" "it stays journalled"
    ND_POLICY_RETRY_S=0 nd_recovery_apply "$CASE_DIR/dec" ra-p3 7 >/dev/null
    assert_eq 2 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "a retry interval later, it does again"
    # A new boot forgets it, and so does a clock that moved back (mint's dead RTC).
    ND_BOOT_ID=boot-b nd_recovery_apply "$CASE_DIR/dec" ra-p4 7 >/dev/null
    assert_eq 3 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "a new boot does not wait out the last boot's interval"
    export ND_BOOT_ID=boot-b
    printf 'boot-b %s\n' "$(( $(date +%s) + 86400 ))" >"$ND_STATE_DIR/pod-repair-at"
    nd_recovery_apply "$CASE_DIR/dec" ra-p5 7 >/dev/null
    assert_eq 4 "$(grep -c 'restart nice-dns-pod' "$FAKE_LOG")" "a marker in the future holds nothing"
  ) || exit 1
}

t_a_hung_service_manager_cannot_outlast_the_repair_budget() {
  local start el
  (
    ra_fake linux
    printf 'nice-dns-infra\n' >"$FAKE/running"
    echo 973 >"$FAKE/systemctl_hang"
    export ND_RECOVERY_SERVICE_S=3
    ra_repair_dec 'pi-hole unbound tor-haproxy'
    start="$(date +%s)"
    nd_recovery_apply "$CASE_DIR/dec" ra-b1 7 >/dev/null
    el=$(( $(date +%s) - start ))
    # Per-call deadlines times eight calls would be over 30 s.
    assert_eq 1 "$(( el <= 18 ))" "the repair ends near its budget, took $el s"
    sleep 1
    # shellcheck disable=SC2009  # pgrep is not in the stub PATH
    assert_eq 0 "$(ps -eo args 2>/dev/null | grep -c '^sleep 973$')" "no hung child is left"
  ) || exit 1
}

# ─────────────────────────── fakes: paused containers ───────────────────────

ra_paused_dec() { printf 'schema\tnice-dns-decision/1\naction\trepair-runtime\ntarget\tcontainers-paused\nreason\tcontainers-paused: %s (paused 2 passes)\n' "$1" >"$CASE_DIR/dec"; }

t_a_paused_container_is_unpaused_and_acknowledged() {
  local out rc
  (
    ra_fake linux
    printf 'unbound\n' >"$FAKE/paused"
    ra_paused_dec unbound
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-p1 7)"; rc=$?
    assert_rc 0 "$rc" "linux: unpaused and seen running: $out"
    assert_eq 1 "$(grep -c '^podman unpause unbound$' "$FAKE_LOG")" "linux: podman unpause unbound"
    assert_eq "$(printf 'runtime requested\nruntime acknowledged')" "$(ra_journal)" "linux: journal"
    assert_match 'acknowledged.*unbound running' "$(awk -F '\t' '$4 == "acknowledged" { print $4 " " $5 }' "$ND_STATE_DIR/recovery.tsv")" "linux: acknowledged by a new running reading"
    assert_not_match 'systemctl --user (start|restart|reset-failed)|daemon-reexec|kill' "$(cat "$FAKE_LOG")" "linux: nothing is started or restarted"

    : >"$FAKE_LOG"; printf 'unbound\n' >"$FAKE/paused"; : >"$FAKE/unpause_fails"
    out="$(nd_recovery_apply "$CASE_DIR/dec" ra-p2 7)"; rc=$?
    assert_rc 1 "$rc" "linux: still paused is not acknowledged: $out"
    assert_match 'not-acknowledged' "$(ra_journal | tail -n 1)" "linux: the journal says so"

    : >"$FAKE_LOG"; rm -f "$FAKE/unpause_fails"
    ra_paused_dec 'unbound;rm evil'
    nd_recovery_apply "$CASE_DIR/dec" ra-p3 7 >/dev/null
    assert_not_match 'evil|;rm' "$(cat "$FAKE_LOG")" "linux: a strange name is dropped"
  ) || exit 1
  (
    ra_fake macos
    out="$(repair_runtime containers-paused ra-p4 unbound)"; rc=$?
    assert_rc 3 "$rc" "macos: no unpause exists: $out"
    assert_eq "runtime unsupported" "$(ra_journal)" "macos: journaled unsupported, nothing run"
    assert_not_match 'unpause|launchctl' "$(cat "$FAKE_LOG")" "macos: nothing is run"
  ) || exit 1
}

t_the_linux_adapter_lists_containers_paused_or_running() {
  (
    ra_fake linux
    nd_platform_runtime_list 5 "$CASE_DIR/l" || fail "list"
    assert_match 'status=running.*status=paused' "$(grep '^podman ps' "$FAKE_LOG")" "a paused container is not missing (BL-053)"
    assert_match 'containers-paused' "$(nd_platform_runtime_repairs)" "the Linux adapter repairs a paused container"
  ) || exit 1
}

# ─────────────────────────── fakes: Pi-hole restart ─────────────────────────

# ra_ph_obs <file> <local-service verdict> [container verdict]: routes healthy,
# with Pi-hole's records.
ra_ph_obs() {
  ra_obs "$1" healthy
  printf 'obs\tcontainer:pi-hole\t%s\t20\t%s restarts 0\n' "${3:-healthy}" "$( [ "${3:-healthy}" = healthy ] && echo 'running: health healthy' || echo 'unhealthy: FTL is not answering')" >>"$1"
  printf 'obs\tlocal-service\t%s\t4\tpi.hole\n' "$2" >>"$1"
}

t_pihole_restart_journals_requested_acknowledged_ready() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"
      ra_dec pi-hole
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-ph1 7)"; rc=$?
      assert_rc 0 "$rc" "$plat: a new Pi-hole generation is the acknowledgement: $out"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq pi-hole "$(ra_field component "$out")" "$plat: component"
      assert_eq "$(printf 'pi-hole requested\npi-hole acknowledged')" "$(ra_journal)" "$plat: no readiness in the acknowledging call"
      if [ "$plat" = linux ]; then
        assert_eq 1 "$(grep -c '^systemctl --user restart pi-hole.service$' "$FAKE_LOG")" "linux: Pi-hole alone, once"
        assert_eq 1 "$(grep -c '^systemctl ' "$FAKE_LOG")" "linux: no other unit is touched"
        assert_match 'inspect .* pi-hole$' "$(grep '^podman inspect' "$FAKE_LOG" | head -n 1)" "linux: the generation read is Pi-hole's"
      else
        assert_eq 1 "$(grep -c '^launchctl kickstart -k gui/[0-9]*/org.nice-dns.start-container$' "$FAKE_LOG")" "macos: the stack's kickstart, once"
        assert_file "$HOME/.local/state/nice-dns/restart-requested" "macos: asks the agent to rebuild"
      fi
      # Readiness is a later observation of Pi-hole answering pi.hole.
      ra_ph_obs "$CASE_DIR/obs" unhealthy
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_eq "$(printf 'pi-hole requested\npi-hole acknowledged')" "$(ra_journal)" "$plat: still failing, not ready"
      ra_ph_obs "$CASE_DIR/obs" healthy
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_eq "$(printf 'pi-hole requested\npi-hole acknowledged\npi-hole ready')" "$(ra_journal)" "$plat: ready once local-service answers"
    ) || exit 1
  done
}

t_pihole_restart_without_a_new_generation_is_not_acknowledged() {
  local plat out rc
  for plat in linux macos; do
    (
      ra_fake "$plat"
      ra_dec pi-hole
      out="$(nd_recovery_apply "$CASE_DIR/dec" ra-ph2 7)"; rc=$?
      assert_rc 1 "$rc" "$plat: an unchanged generation fails: $out"
      assert_eq not-acknowledged "$(ra_field result "$out")" "$plat: result"
      assert_eq "$(printf 'pi-hole requested\npi-hole not-acknowledged')" "$(ra_journal)" "$plat: journal"
    ) || exit 1
  done
}

t_pihole_restart_is_refused_without_the_lock_and_in_shadow() {
  local plat out rc i
  for plat in linux macos; do
    (
      ra_fake "$plat"
      : >"$FAKE/restart_changes"
      ra_dec pi-hole
      out="$(ND_RECOVERY_LOCK_TOKEN=not-the-holder nd_recovery_apply "$CASE_DIR/dec" ra-ph4 7)"; rc=$?
      assert_rc 5 "$rc" "$plat: a lost lock stops it: $out"
      assert_eq "" "$(grep -E '^(systemctl|launchctl)' "$FAKE_LOG")" "$plat: nothing was restarted"
      export ND_POLICY_STARTUP_S=0
      ra_ph_obs "$CASE_DIR/obs" unhealthy unhealthy
      for i in 1 2 3; do out="$(nd_recovery_tick shadow "$CASE_DIR/obs")"; done
      assert_eq pi-hole "$(ra_field target "$out")" "$plat: shadow decides the restart"
      assert_eq shadow "$(ra_field result "$out")" "$plat: and only records it"
      assert_eq "" "$(grep -E '^(systemctl|launchctl)' "$FAKE_LOG")" "$plat: shadow runs no restart"
    ) || exit 1
  done
}

# Sub-plan 4 Task 1.4 (WF-DNS-004, DEC-006): a bridges mode change is a
# recovery action: journalled, a service restart acknowledged by a new start,
# and later observed ready by the controller's pass. It runs only under the
# state lock (unlike the bridge-adoption restart, BL-030).
t_bridges_mode_change_is_a_locked_acknowledged_restart() {
  local plat out rc tok id
  for plat in linux macos; do
    (
      ra_fake "$plat"
      tok="$(nd_state_lock)" || fail "$plat: lock"
      export ND_RECOVERY_LOCK_TOKEN="$tok"
      : >"$FAKE/restart_changes"
      id="bridges-off-$(date +%s)"
      out="$(nd_bridges_mode_change off "$id")"; rc=$?
      assert_rc 0 "$rc" "$plat: the mode change restarts the proxy: $out"
      assert_eq acknowledged "$(ra_field result "$out")" "$plat: acknowledged by a new start"
      assert_match "$id	bridges	mode-change	off" "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: the change is journalled"
      assert_match "$id	service	requested	" "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: the restart is requested"
      assert_match "$id	service	acknowledged	" "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: and acknowledged"
      if [ "$plat" = linux ]; then
        assert_match '^systemctl --user restart tor-haproxy\.service$' "$(cat "$FAKE_LOG")" "$plat: the proxy unit restarts"
      else
        assert_match '^launchctl kickstart -k ' "$(cat "$FAKE_LOG")" "$plat: the stack's agent rebuilds"
      fi
      # The controller's next pass observes readiness (DEC-006).
      ra_obs "$CASE_DIR/obs" healthy
      echo 0 >"$FAKE/unbound_probe_rc"
      _nd_rec_readiness "$CASE_DIR/obs" "$(date +%s)"
      assert_match "$id	service	ready	" "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: the restart is later observed ready"
      # Without the lock nothing changes.
      nd_state_unlock "$tok" >/dev/null
      : >"$FAKE_LOG"
      out="$(nd_bridges_mode_change on "bridges-on-$(date +%s)")"; rc=$?
      assert_rc 5 "$rc" "$plat: no mode-change restart without the lock"
      assert_not_match 'systemctl|launchctl' "$(cat "$FAKE_LOG")" "$plat: no service command ran"
      assert_not_match 'mode-change	on' "$(cat "$ND_STATE_DIR/recovery.tsv")" "$plat: and nothing is journalled as changed"
      out="$(nd_bridges_mode_change sideways "bridges-x-1")"; rc=$?
      assert_rc 2 "$rc" "$plat: an unknown mode is refused"
    ) || exit 1
  done
}
