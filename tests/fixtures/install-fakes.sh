# shellcheck shell=bash
# shellcheck disable=SC2034  # IP_* are read by the groups that source this file
# Installer fakes shared by integration/install-prepare (Sub-plan 4 Task 1.1)
# and integration/dns-transaction (Task 1.2). Sourced by group files; the
# runner provides CASE_DIR and the assert_* helpers. Each public installer
# entrypoint runs against a private HOME, a copy of the checkout and PATH
# stubs for every external command it calls; the stubs log their argv to
# $FAKE_LOG and never touch the host.
#
# By default sudo runs nothing. With $FAKE_ROOT set (ip_world), sudo runs the
# DNS helpers (deb/custom-dns-deb, mac/start-container-root.sh) as the test
# user with ND_DNS_TEST_ROOT=$FAKE_ROOT, and any command whose arguments name
# a path under $FAKE_ROOT; systemctl, sysctl and networksetup then keep their
# state under $FAKE_ROOT. Everything else stays a logged no-op.

IP_TOOLS="awk basename bash cat chmod cmp cp cut date dirname env find grep gzip head id install ln ls mkdir mkfifo mktemp mv od readlink rm rmdir sed seq sh sha256sum sort stat tail tar tee test touch tr uniq wc xargs yes"
IP_ALL="install-deb install-deb-hardened install-mac install-mac-hardened"

# The interruption predicate (requirement 4): a call that interrupts the
# running stack or touches host DNS. Preparation makes none of these.
IP_DISRUPTIVE='^sudo tee /etc/resolv\.conf( |$)
^sudo bash [^ ]*/deb/root-ops (pin|interrupt-prereqs|uninstall|nm-reload|profiles-undo|restore|dns (pin|restore))( |$)
^sudo ([^ ]*/)?usr/bin/custom-dns-deb( |$)
^sudo bash [^ ]*/custom-dns-deb (pin|restore)$
^(sudo )?networksetup -setdnsservers( |$)
^sudo systemctl (reload|restart) NetworkManager( |$)
^sudo sed .*NetworkManager\.conf
^sudo tee /etc/NetworkManager/
^sudo systemctl (disable --now|stop|restart|enable --now) custom-dns-deb
^podman (stop|kill|restart|rm|rmi|pod (rm|stop|kill|restart)|network (rm|prune|reload)|image (rm|prune)|system (migrate|reset|prune))( |$)
^systemctl --user (stop|restart|try-restart|reload-or-restart|kill|disable --now)
^container (stop|kill|rm|delete|network (rm|delete)|image (rm|delete|prune)|system stop)( |$)
^(sudo )?launchctl (unload|bootout|remove|kickstart)( |$)
^(HOMEBREW_NO_AUTO_UPDATE=1 )?brew upgrade( --formula)? container
^sudo .*start-container-root\.sh (pre|post|repair-dnsnet|restore)$
^persistent-podman\.sh
^persist\.sh'
# The subset that writes host DNS.
IP_DNS_WRITE='^sudo tee /etc/resolv\.conf( |$)
^sudo ([^ ]*/)?usr/bin/custom-dns-deb( |$)
^sudo bash [^ ]*/custom-dns-deb (pin|restore)$
^(sudo )?networksetup -setdnsservers( |$)
^sudo .*start-container-root\.sh post
^sudo tee /etc/NetworkManager/'
IP_BUILD_PULL='^(podman (build|pull)|container (build|image pull))( |$)'

ip_entrypoints() {
  local e="${NICE_DNS_OPT_ENTRYPOINTS:-all}" x out=""
  [ "$e" = all ] && { printf '%s\n' "$IP_ALL"; return 0; }
  for x in $(printf '%s' "$e" | tr ',' ' '); do
    case " $IP_ALL " in *" $x "*) out="$out $x" ;; *) fail "unknown --entrypoints value '$x' (all, $(printf '%s' "$IP_ALL" | tr ' ' ','))" ;; esac
  done
  [ -n "$out" ] || fail "--entrypoints selected nothing"
  printf '%s\n' "$out"
}
# ip_select: IP_EPS, the selected entrypoints; an invalid selection fails the
# case (a failure inside $(...) alone would only end the substitution).
ip_select() { IP_EPS="$(ip_entrypoints)" || exit 1; }
ip_platform() { case "$1" in install-deb*) echo linux ;; *) echo macos ;; esac; }
ip_flavor() { case "$1" in *-hardened) echo hardened ;; *) echo standard ;; esac; }

# ip_write_stubs <bindir> <platform>: one POSIX sh fake behind every name.
ip_write_stubs() {
  local b="$1" plat="$2" s
  mkdir -p "$b"
  cat >"$b/fakecmd" <<'STUB'
#!/bin/sh
me="$(basename "$0")"
l="$me"; for a in "$@"; do l="$l $a"; done
# brew's offline mode is part of what an install asks for: log it.
[ "$me" = brew ] && [ "${HOMEBREW_NO_AUTO_UPDATE:-}" = 1 ] && l="HOMEBREW_NO_AUTO_UPDATE=1 $l"
printf '%s\n' "$l" >>"$FAKE_LOG"
# $FAKE/apt_stale: package lists without podman, until an update that follows
# the refused install (one before it is the PPA repair's, on a host with it).
if [ -f "$FAKE/apt_stale" ]; then
  case "$l" in
    "sudo apt-get update"*) [ ! -s "$FAKE/apt_stale" ] || rm -f "$FAKE/apt_stale" ;;
    "sudo apt-get install"*" podman "*) echo refused >"$FAKE/apt_stale"; echo "E: Unable to locate package podman" >&2; exit 100 ;;
  esac
fi
# Switchable failure: a line of $FAKE/fail is an ERE matched against the call.
if [ -s "$FAKE/fail" ] && printf '%s\n' "$l" | grep -Eq -f "$FAKE/fail"; then
  echo "$me: injected failure" >&2; exit 1
fi
# Switchable interrupt: the installer gets SIGINT (Ctrl-C) at a matching call.
if [ -s "$FAKE/sigint" ] && printf '%s\n' "$l" | grep -Eq -f "$FAKE/sigint"; then
  echo "$me: injected interrupt" >&2; kill -INT "$PPID"; exit 1
fi
# A Ctrl-C as a terminal sends it: to the installer and to this call, which
# dies of it ($FAKE/sigint_group). Bash then exits by the signal itself.
if [ -s "$FAKE/sigint_group" ] && printf '%s\n' "$l" | grep -Eq -f "$FAKE/sigint_group"; then
  echo "$me: injected group interrupt" >&2; kill -INT "$PPID"; trap - INT; kill -INT $$; exit 1
fi
store="$FAKE/images"; touch "$store"
# pull_trouble <ref> <podman|container>: a pull that fails as $FAKE says
# (BL-044). pull_lookup_once fails each ref's first pull on its registry's
# name, pull_lookup_always every pull, pull_manifest_unknown fails with the
# registry's own answer. Prints that runtime's message and returns 1.
pull_trouble() {
  reg="${1%%/*}"; [ "$reg" = docker.io ] && reg=registry-1.docker.io
  lookup=0
  if [ -f "$FAKE/pull_lookup_always" ]; then lookup=1
  elif [ -f "$FAKE/pull_lookup_once" ] && ! grep -qxF -- "$1" "$FAKE/pull_seen" 2>/dev/null; then
    printf '%s\n' "$1" >>"$FAKE/pull_seen"; lookup=1
  fi
  if [ "$lookup" = 1 ]; then
    if [ "$2" = podman ]; then
      echo "Error: initializing source docker://$1: pinging container registry $reg: Get \"https://$reg/v2/\": dial tcp: lookup $reg: no such host" >&2
    else
      echo "Error: failed to resolve either repository hostname $reg" >&2
    fi
    return 1
  fi
  if [ -f "$FAKE/pull_manifest_unknown" ]; then
    # Apple's runtime says "failed to resolve" for a missing reference too:
    # not a lookup, and not to be retried.
    if [ "$2" = podman ]; then echo "Error: reading manifest $1 in $reg: manifest unknown" >&2
    else echo "Error: failed to resolve reference \"$1\": not found" >&2; fi
    return 1
  fi
  return 0
}
# unbound_start <how>: the route include Unbound reads when it starts
# ($FAKE/unbound-starts; Sub-plan 5 Task 1.2): its marker, or route-absent.
unbound_start() {
  rf="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/unbound-route/forward-route.conf"
  if [ -f "$rf" ]; then m="$(sed -n 's/.*"\(route=[^"]*\)".*/\1/p' "$rf")"; else m=route-absent; fi
  printf '%s %s\n' "$1" "$m" >>"$FAKE/unbound-starts"
}
case "$l" in "container run -d --name unbound "*) unbound_start "container run" ;; esac
img_has() { awk -v r="$1" '$1 == r { f = 1 } END { exit !f }' "$store"; }
img_id() { awk -v r="$1" '$1 == r { print $2; exit }' "$store"; }
img_add() { awk -v r="$1" '$1 != r' "$store" >"$store.t"; printf '%s %s\n' "$1" "$2" >>"$store.t"; mv "$store.t" "$store"; }
img_del() { awk -v r="$1" '$1 != r' "$store" >"$store.t"; mv "$store.t" "$store"; }
# The images Apple's runtime needs for itself, by its version ($FAKE/runtime,
# macOS worlds only; BL-071): the builder's and the init image's.
rt_builder() { echo "ghcr.io/apple/container-builder-shim/builder:0.$1.0"; }
rt_vminit() { echo "ghcr.io/apple/containerization/vminit:0.$1.0"; }
rt_props() { printf '\n[build]\ncpus = 2\nimage = "%s"\n\n[dns]\ndomain = "test"\n\n[vminit]\nimage = "%s"\n' "$(rt_builder "$1")" "$(rt_vminit "$1")"; }
new_id() { n="$(cat "$FAKE/idseq" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" >"$FAKE/idseq"; printf '%064x\n' "$n"; }
# build <args>: -t refs, --build-arg BASE_IMAGE=x must exist in the store.
do_build() {
  tags=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -t|--tag) tags="$tags $2"; shift ;;
      --build-arg) case "$2" in BASE_IMAGE=*) img_has "${2#BASE_IMAGE=}" || { echo "base ${2#BASE_IMAGE=} not found" >&2; exit 1; } ;; esac; shift ;;
      -f|--file) shift ;;
    esac
    shift
  done
  printf '%s\n' "$PWD" >>"$FAKE/build-cwd"
  id="$(new_id)"
  for t in $tags; do img_add "$t" "$id"; done
  return 0
}
case "$me" in
  pkexec)
    # The helper path (Sub-plan 5 Task 2.2): polkit refuses with the status in
    # $FAKE/pkexec_rc (126 dismissed, 127 not authorised), for every call or,
    # with $FAKE/pkexec_on (an ERE), the calls it matches, and with
    # $FAKE/pkexec_after every call after the first it matches; otherwise the
    # program runs, as this user (ip_fake_helper writes the helper). Each call
    # logs its parent's pid, polkit's subject, to $FAKE/pkexec-ppids.
    printf '%s\n' "$PPID" >>"$FAKE/pkexec-ppids"
    if [ -s "$FAKE/pkexec_rc" ]; then
      if [ ! -s "$FAKE/pkexec_on" ] || [ -f "$FAKE/pkexec_refusing" ] || printf '%s\n' "$l" | grep -Eq -f "$FAKE/pkexec_on"; then
        [ ! -f "$FAKE/pkexec_after" ] || : >"$FAKE/pkexec_refusing"
        exit "$(cat "$FAKE/pkexec_rc")"
      fi
    fi
    exec "$@" ;;
  sudo)
    # $FAKE/sudo_needs_password: `sudo -n` fails, as on a host with no
    # NOPASSWD rule and no live ticket (lib/root.sh's fallback then refuses).
    if [ "${1:-}" = -n ] && [ -f "$FAKE/sudo_needs_password" ]; then echo "sudo: a password is required" >&2; exit 1; fi
    # ...and `sudo -v` cannot ask for one: a test run has no terminal.
    if [ "${1:-}" = -v ] && [ -f "$FAKE/sudo_needs_password" ]; then echo "sudo: a terminal is required to read the password" >&2; exit 1; fi
    # root-ops runs as this user in its test mode (Sub-plan 5): each root
    # step it takes comes back to this stub through ND_ROOT_TEST_SUDO and is
    # logged, and in a world run, as the direct sudo line it replaced.
    if [ "$1" = bash ]; then
      case "$2" in */deb/root-ops|*/mac/root-ops)
        # As root, root-ops ignores its test mode and acts on the host.
        if [ "$(id -u)" = 0 ]; then echo "fake sudo: refusing to run root-ops as root in a test" >&2; exit 1; fi
        ND_ROOT_TEST_SUDO="$0" ND_ROOT_TEST_IN=1; export ND_ROOT_TEST_SUDO ND_ROOT_TEST_IN
        if [ -n "${FAKE_ROOT:-}" ]; then ND_DNS_TEST_ROOT="$FAKE_ROOT"; export ND_DNS_TEST_ROOT; fi
        exec "$@" ;;
      esac
    fi
    # The root steps root-ops took, for the tests' accounting.
    [ -n "${ND_ROOT_TEST_IN:-}" ] && printf '%s\n' "$l" >>"$FAKE/root-inner.log"
    # root-ops' runtime verb, `launchctl asuser <uid> sudo -n -u <user>
    # <bin> system <x>`, acts on the same runtime state as the fake CLI, as
    # it reaches the gui runtime (BL-052); logged here only (BL-068).
    if [ "$1 ${2:-}" = "launchctl asuser" ] && [ "${9:-}" = system ]; then
      case "${10:-}" in
        start) rm -f "$FAKE/rt_down" ;;
        stop) [ -f "$FAKE/rt_stop_noop" ] || : >"$FAKE/rt_down" ;;
        status) [ ! -f "$FAKE/rt_down" ] || exit 1 ;;
      esac
      exit 0
    fi
    # In a world ($FAKE_ROOT), the DNS helpers and commands on paths under
    # the fake root run, as this user; nothing else ever does.
    if [ -n "${FAKE_ROOT:-}" ]; then
      # Only when every absolute path argument lies inside the test world.
      run=0 safe=1
      for a in "$@"; do
        case "$a" in "$FAKE_ROOT"/*|*/custom-dns-deb|*/start-container-root.sh|*/91-nice-dns-ipv6) run=1 ;; esac
        case "$a" in /*) case "$a" in "${FAKE%/fake}"/*) ;; *) safe=0 ;; esac ;; esac
      done
      # The sysctl stub keeps its state under the fake root: it runs too.
      [ "$1" = sysctl ] && run=1
      if [ "$run" = 1 ] && [ "$safe" = 1 ]; then ND_DNS_TEST_ROOT="$FAKE_ROOT"; export ND_DNS_TEST_ROOT; exec "$@"; fi
    fi
    # Otherwise never runs anything; a helper's status reads pinned. tee's
    # input and an install's source are kept for inspection.
    if [ "$1" = install ]; then
      n=$#; src="$(eval "printf '%s' \"\${$((n - 1))}\"")"; for a in "$@"; do p="$a"; done
      [ -f "$src" ] && cp "$src" "$FAKE/sudo-install$(printf '%s' "$p" | tr '/' '_')"
    fi
    case "$*" in *custom-dns-deb\ status|*start-container-root.sh\ status) echo pinned ;; esac
    if [ "$1" = tee ]; then
      for a in "$@"; do p="$a"; done
      cat >"$FAKE/sudo-tee$(printf '%s' "$p" | tr '/' '_')"
    fi
    exit 0 ;;
  podman)
    if [ -n "${FAKE_ROOT:-}" ]; then
      case "$1 $2" in "pod rm") rm -f "$FAKE/dns_up" ;; esac
    fi
    case "$1 $*" in exec*probe-route*)
      [ -f "$FAKE/probe_fail" ] && exit 1
      [ -n "${FAKE_ROOT:-}" ] && [ ! -f "$FAKE/dns_up" ] && exit 1
      exit 0 ;;
    esac
    case "$1" in
      ps) cat "$FAKE/podman_ps" 2>/dev/null ;;
      --version)
        # $FAKE/podman_version: the version before the PPA's is installed.
        if [ -s "$FAKE/podman_version" ] && ! grep -q '^sudo apt-get install .* podman crun' "$FAKE_LOG"; then
          echo "podman version $(cat "$FAKE/podman_version")"
        else echo "podman version 5.8.1"; fi ;;
      info) echo "1.14.0" ;;
      build) shift; do_build "$@" ;;
      pull) pull_trouble "$2" podman || exit 125; img_has "$2" || img_add "$2" "$(new_id)" ;;
      tag) img_has "$2" || exit 125; img_add "$3" "$(img_id "$2")" ;;
      image)
        case "$2" in
          exists) img_has "$3" || exit 1 ;;
          inspect) for r in "$@"; do :; done; img_has "$r" || exit 125; img_id "$r" ;;
          rm) shift 2; for r in "$@"; do case "$r" in -*) ;; *) img_del "$r" ;; esac; done ;;
        esac ;;
      rmi) shift; for r in "$@"; do case "$r" in -*) ;; *) img_del "$r" ;; esac; done ;;
    esac
    exit 0 ;;
  container)
    # A stopped runtime ($FAKE/rt_down) answers no image call until it starts.
    if [ -f "$FAKE/rt_down" ]; then
      case "$1 $2" in "system start") rm -f "$FAKE/rt_down" ;; "image "*) echo "Error: the container system is not running" >&2; exit 1 ;; esac
    fi
    # What the runtime starts needs its own images; it would fetch a missing
    # one through the host's DNS, which is the stopped stack then (BL-071).
    if [ -f "$FAKE/runtime" ]; then
      v="$(cat "$FAKE/runtime")"; need=""
      case "$1 ${2:-}" in "run "*|"start "*) need="$(rt_vminit "$v")" ;; "build "*|"builder start") need="$(rt_vminit "$v") $(rt_builder "$v")" ;; esac
      for r in $need; do img_has "$r" || { echo "Error: failed to fetch $r: HTTPClientError.connectTimeout" >&2; exit 1; }; done
      case "$*" in
        --version) echo "container CLI version 0.$v.0 (build: release, commit: unspeci)" ;;
        # $FAKE/runtime_mute: a runtime that does not print its settings.
        "system property list") [ ! -f "$FAKE/runtime_mute" ] || exit 1; rt_props "$v" ;;
      esac
    fi
    # A stop stops it, unless it ignores stops ($FAKE/rt_stop_noop), and its
    # status reads stopped while it is (BL-068).
    case "$1 ${2:-}" in
      "system stop") [ -f "$FAKE/rt_stop_noop" ] || : >"$FAKE/rt_down" ;;
      "system status") [ ! -f "$FAKE/rt_down" ] || { echo "apiserver is not running" >&2; exit 1; } ;;
    esac
    case "$1 $*" in exec*probe-route*)
      [ -f "$FAKE/probe_fail" ] && exit 1
      [ -n "${FAKE_ROOT:-}" ] && [ ! -f "$FAKE/dns_up" ] && exit 1
      exit 0 ;;
    esac
    if [ -n "${FAKE_ROOT:-}" ]; then
      case "$1" in
        stop) rm -f "$FAKE/dns_up" ;;
        run) case "$*" in *" --name tor-"*)
               if [ -f "$FAKE/never_ready" ]; then rm -f "$FAKE/never_ready"; else : >"$FAKE/dns_up"; fi ;;
             esac ;;
      esac
    fi
    case "$1" in
      build) shift; do_build "$@" ;;
      image)
        case "$2" in
          pull) pull_trouble "$3" container || exit 1; img_has "$3" || img_add "$3" "$(new_id)" ;;
          tag) img_has "$3" || exit 1; img_add "$4" "$(img_id "$3")" ;;
          inspect) img_has "$3" || { echo "Error: image not found" >&2; exit 1; }
                   printf '[{"name":"%s","index":{"digest":"sha256:%s","mediaType":"x"}}]\n' "$3" "$(img_id "$3")" ;;
          rm|delete) shift 2; for r in "$@"; do case "$r" in -*) ;; *) img_del "$r" ;; esac; done ;;
        esac ;;
    esac
    exit 0 ;;
  git)
    case "$1" in
      # $FAKE/clone_lookup_once: the first clone fails on the name (BL-044).
      clone)
        if [ -f "$FAKE/clone_lookup_once" ]; then
          rm -f "$FAKE/clone_lookup_once"
          echo "fatal: unable to access 'https://github.com/sureserverman/nice-dns.git/': Could not resolve host: github.com" >&2
          exit 128
        fi
        for a in "$@"; do d="$a"; done; mkdir -p "$d" && cp -R "$FAKE/upstream/." "$d" ;;
      -C)
        case "$3 $4" in
          "rev-parse HEAD") [ -f "$FAKE/git_head" ] || exit 128; cat "$FAKE/git_head" ;;
          "status --porcelain") cat "$FAKE/git_status" 2>/dev/null ;;
        esac ;;
    esac
    exit 0 ;;
  brew)
    case "$1 $2" in
      "list --formula") grep -qx "$3" "$FAKE/brew_installed" 2>/dev/null || exit 1 ;;
      "outdated --formula") cat "$FAKE/brew_outdated" 2>/dev/null ;;
      # The next version's package, whose own program names its images; with
      # $FAKE/package_broken it is no archive.
      "fetch --formula")
        v=$(($(cat "$FAKE/runtime") + 1)); d="$FAKE/package"
        mkdir -p "$d/container/0.$v.0/bin"
        { echo '#!/bin/sh'; echo '[ "$*" = "system property list" ] || exit 2'; echo "cat <<'EOF'"; rt_props "$v"; echo EOF; } >"$d/container/0.$v.0/bin/container"
        chmod 755 "$d/container/0.$v.0/bin/container"
        if [ -f "$FAKE/package_broken" ]; then echo broken >"$FAKE/package.tar.gz"
        else tar -czf "$FAKE/package.tar.gz" -C "$d" container; fi
        rm -rf "${d:?}" ;;
      "--cache --formula") echo "$FAKE/package.tar.gz" ;;
      "upgrade --formula") [ "$3" != container ] || echo $(($(cat "$FAKE/runtime") + 1)) >"$FAKE/runtime" ;;
    esac
    exit 0 ;;
  curl)
    o=""; u=""; w=""
    while [ $# -gt 0 ]; do case "$1" in -o) o="$2"; shift ;; -w) w="$2"; shift ;; https://*) u="$1" ;; esac; shift; done
    case "$u" in
      # The macOS gate: each attempt takes the next exit status from
      # $FAKE/gate_rcs (0, 6 or 7) when there is one.
      */mac/check-runtime.sh)
        if [ -s "$FAKE/gate_rcs" ]; then
          r="$(head -n 1 "$FAKE/gate_rcs")"; sed -i 1d "$FAKE/gate_rcs"
          [ "$r" = 0 ] || { echo "curl: ($r) Failed to connect to raw.githubusercontent.com port 443 after 1783 ms: Couldn't connect to server" >&2; exit "$r"; }
        fi
        cp "$FAKE/upstream/mac/check-runtime.sh" "$o" ;;
      # A release asset (Sub-plan 5 Task 2.4): each attempt takes the next
      # exit status from $FAKE/asset_rcs (0, 6 for a failed lookup, 7 for a
      # failed connect), then gets $FAKE/assets/<file>'s bytes when there is
      # one (Sub-plan 6 Task 2.1: the GUI's tarball), else $FAKE/asset's;
      # with neither it is not found (22). A failure prints curl's own error
      # line; -w prints what curl 8.5 prints: after a failed connect no
      # address and the time taken (BL-067).
      https://github.com/sureserverman/nice-dns/releases/download/*)
        if [ -s "$FAKE/asset_rcs" ]; then
          r="$(head -n 1 "$FAKE/asset_rcs")"; sed -i 1d "$FAKE/asset_rcs"
          if [ "$r" != 0 ]; then
            h="${u#https://}"; h="${h%%/*}"
            case "$r" in
              6) echo "curl: (6) Could not resolve host: $h" >&2 ;;
              7) echo "curl: (7) Failed to connect to $h port 443 after 1783 ms: Couldn't connect to server" >&2 ;;
              *) echo "curl: ($r) The requested URL returned error: 404" >&2 ;;
            esac
            [ -z "$w" ] || printf ' 1.784000'
            exit "$r"
          fi
        fi
        [ -z "$w" ] || printf '140.82.121.4 0.412000'
        if [ -f "$FAKE/assets/${u##*/}" ]; then cp "$FAKE/assets/${u##*/}" "$o"; exit 0; fi
        [ -f "$FAKE/asset" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
        cp "$FAKE/asset" "$o" ;;
      *) exit 22 ;;
    esac
    exit 0 ;;
  shasum) shift 2; sha256sum "$@"; exit 0 ;;
  # The macOS GUI's zip (Sub-plan 7 Task 2.1): `ditto -x -k <zip> <dir>`. The
  # fixtures' stand-in zip is a tar archive, so this unpacks it with tar.
  ditto)
    [ "$1 $2" = "-x -k" ] && [ $# = 4 ] || exit 2
    mkdir -p "$4" && tar -xf "$3" -C "$4"
    exit $? ;;
  sw_vers) echo 26.0; exit 0 ;;
  uname) case "${1:-}" in -m) echo "$FAKE_ARCH" ;; *) echo "$FAKE_UNAME" ;; esac; exit 0 ;;
  crun) echo "crun version 1.19.1"; exit 0 ;;
  dig)
    # The Mullvad step's probe (+time=5) can be made to time out alone
    # ($FAKE/dig_fail_probe: a stack slow through Tor), and a local stub
    # resolver at 127.0.0.53 can answer ($FAKE/stub_answers).
    case " $* " in *" +time=5 "*) [ -f "$FAKE/dig_fail_probe" ] && { echo ';; connection timed out'; exit 9; } ;; esac
    case "$1" in @127.0.0.53) if [ -f "$FAKE/stub_answers" ]; then echo 104.16.132.229; exit 0; fi; echo ';; connection refused'; exit 9 ;; esac
    # In a world the chain answers only while the stack is up ($FAKE/dns_up).
    if [ -n "${FAKE_ROOT:-}" ] && [ ! -f "$FAKE/dns_up" ]; then
      echo ';; connection timed out; no servers could be reached'; exit 9
    fi
    echo 104.16.132.229; exit 0 ;;
  whoami) echo tester; exit 0 ;;
  systemctl)
    if [ -n "${FAKE_ROOT:-}" ] && [ "$1" = --user ]; then
      case "$2 $3" in
        "start nice-dns-pod.service"|"restart nice-dns-pod.service")
          unbound_start "systemctl $2"
          if [ -f "$FAKE/never_ready" ]; then rm -f "$FAKE/never_ready"
          elif [ ! -f "$FAKE/rollback_never_ready" ]; then : >"$FAKE/dns_up"; fi ;;
      esac
      # The pod runs while the stack is up.
      case "$2 $*" in "is-active "*nice-dns-pod.service*) [ -f "$FAKE/dns_up" ] || exit 3 ;; esac
      # The bridge unit's last result ($FAKE/bridge_result; default success):
      # exec-condition when its ExecCondition skipped it (BL-028).
      case "$2 $*" in "show "*"-p Result"*nice-dns-fetch-bridges.service*)
        r="$(cat "$FAKE/bridge_result" 2>/dev/null || echo success)"
        case " $* " in *" --value "*) echo "$r" ;; *) echo "Result=$r" ;; esac
        exit 0 ;;
      esac
      [ -f "$FAKE/fail_user_$2" ] && exit 1
      exit 0
    fi
    if [ -n "${FAKE_ROOT:-}" ]; then
      # System units keep <unit>.{unit,enabled,active} under $FAKE_ROOT/.systemd.
      sd="$FAKE_ROOT/.systemd"; mkdir -p "$sd"
      verb="$1"; shift
      now=0; quiet=0; units=""
      for a in "$@"; do case "$a" in --now) now=1 ;; --quiet|-q) quiet=1 ;; -*) ;; *) units="$units ${a%.service}" ;; esac; done
      rc=0
      for u in $units; do
        case "$verb" in
          cat) [ -f "$sd/$u.unit" ] || rc=1 ;;
          is-enabled) v="$(cat "$sd/$u.enabled" 2>/dev/null || echo disabled)"; [ "$quiet" = 1 ] || echo "$v"; [ "$v" = enabled ] || rc=1 ;;
          is-active) v="$(cat "$sd/$u.active" 2>/dev/null || echo inactive)"; [ "$quiet" = 1 ] || echo "$v"; [ "$v" = active ] || rc=3 ;;
          enable) echo enabled >"$sd/$u.enabled"; [ "$now" = 1 ] && echo active >"$sd/$u.active" ;;
          disable) echo disabled >"$sd/$u.enabled"; [ "$now" = 1 ] && echo inactive >"$sd/$u.active" ;;
          start|restart|reload) echo active >"$sd/$u.active" ;;
          stop) echo inactive >"$sd/$u.active" ;;
        esac
      done
      exit "$rc"
    fi
    case "$*" in "is-active --quiet NetworkManager") [ -f "$FAKE/nm_active" ] || exit 3 ;; esac
    exit 0 ;;
  pfctl)
    # The anchor's rules are kept in $FAKE/pf.rules; pf starts disabled.
    case "$*" in
      "-s info") echo "Status: Disabled" ;;
      -E) echo "Token : 4242" ;;
      *"-f -") cat >"$FAKE/pf.rules" ;;
    esac
    exit 0 ;;
  route)
    # The container bridge the stack's address routes through ($FAKE/bridge,
    # default bridge100; an empty file: no route).
    if [ "$*" = "-n get 172.31.240.250" ]; then
      if [ -f "$FAKE/bridge" ]; then b="$(cat "$FAKE/bridge")"; else b=bridge100; fi
      [ -z "$b" ] || echo "  interface: $b"
    fi
    exit 0 ;;
  networksetup)
    if [ -n "${FAKE_ROOT:-}" ]; then
      # Services in $FAKE_ROOT/.netsvc/list; DNS servers in .netsvc/dns/<name>.
      ns="$FAKE_ROOT/.netsvc"; mkdir -p "$ns/dns"
      case "$1" in
        -listallnetworkservices) echo 'An asterisk (*) denotes that a network service is disabled.'; cat "$ns/list" ;;
        -getdnsservers) if [ -s "$ns/dns/$2" ]; then cat "$ns/dns/$2"; else echo "There aren't any DNS Servers set on $2."; fi ;;
        -setdnsservers)
          svc="$2"; shift 2
          if [ "$*" = Empty ]; then rm -f "$ns/dns/$svc"; else : >"$ns/dns/$svc"; for a in "$@"; do echo "$a" >>"$ns/dns/$svc"; done; fi ;;
      esac
      exit 0
    fi
    [ "$1" = -listallnetworkservices ] && printf 'An asterisk (*) denotes that a network service is disabled.\nWi-Fi\n'
    exit 0 ;;
  launchctl)
    # The session's launchd domain ($FAKE/managername; Aqua, a login
    # session, by default) and whether the user has a GUI login session at
    # all ($FAKE/no_gui_session: launchctl print gui/<uid> fails as it does
    # for a uid with none, 112) (BL-052).
    case "$1" in
      managername) cat "$FAKE/managername" 2>/dev/null || echo Aqua; exit 0 ;;
      print) case "${2:-}" in gui/*) [ ! -f "$FAKE/no_gui_session" ] || exit 112 ;; esac ;;
    esac
    if [ -n "${FAKE_ROOT:-}" ] && [ "$1" = load ]; then
      case "$*" in *org.nice-dns.start-container.plist)
        if [ ! -f "$FAKE/rollback_never_ready" ]; then
          : >"$FAKE/dns_up"
          # The agent's first run: a healthy stack is pinned (start-container.sh fast path).
          if [ -s "$FAKE/agent_helper" ]; then
            echo 'agent: start-container-root.sh post' >>"$FAKE_LOG"
            ND_DNS_TEST_ROOT="$FAKE_ROOT" bash "$(cat "$FAKE/agent_helper")" post >/dev/null 2>&1
          fi
        fi ;;
      esac
    fi
    exit 0 ;;
  nmcli)
    # With profiles in $FAKE_ROOT/.nm/<uuid>/{dns,ignore,device} (a test made
    # them), the connection-profile calls the DNS helper makes are stateful.
    # Optional per profile: type (default generic), ipv6 (its ipv6.method,
    # default auto) and file (default a keyfile under /etc), as nmcli 1.46
    # prints them.
    if [ -n "${FAKE_ROOT:-}" ] && [ -d "$FAKE_ROOT/.nm" ]; then
      nm="$FAKE_ROOT/.nm"
      case "$*" in
        "-t -f UUID con show") ls "$nm"; exit 0 ;;
        "-t -f UUID,TYPE,FILENAME con show")
          for p in "$nm"/*; do
            u="${p##*/}"
            printf '%s:%s:%s\n' "$u" "$(cat "$p/type" 2>/dev/null || echo generic)" \
              "$(cat "$p/file" 2>/dev/null || echo "/etc/NetworkManager/system-connections/$u.nmconnection")"
          done
          exit 0 ;;
        "-g ipv6.method con show "*) u="${*##* }"; [ -d "$nm/$u" ] || exit 10; cat "$nm/$u/ipv6" 2>/dev/null || echo auto; exit 0 ;;
        "con mod "*" ipv6.method "*) u="$3"; [ -d "$nm/$u" ] || exit 10; printf '%s\n' "$5" >"$nm/$u/ipv6"; exit 0 ;;
        "-g ipv4.dns,ipv4.ignore-auto-dns con show "*) u="${*##* }"; [ -d "$nm/$u" ] || exit 10; cat "$nm/$u/dns" "$nm/$u/ignore"; exit 0 ;;
        "-g GENERAL.DEVICES con show "*) u="${*##* }"; cat "$nm/$u/device" 2>/dev/null; exit 0 ;;
        "con mod "*" ipv4.dns  ipv4.ignore-auto-dns no") u="$3"; [ -d "$nm/$u" ] || exit 10; : >"$nm/$u/dns"; printf 'no\n' >"$nm/$u/ignore"; exit 0 ;;
      esac
    fi
    exit 0 ;;
  cosign) [ -f "$FAKE/cosign_fail" ] && exit 1; exit 0 ;;
  dpkg) exit 1 ;;
  sysctl)
    if [ -n "${FAKE_ROOT:-}" ]; then
      sc="$FAKE_ROOT/.sysctl"; mkdir -p "$sc"
      # set <key> <value>: like the kernel, writing net.ipv6.conf.all.*
      # also sets that switch on every existing device (ip-sysctl.rst).
      set_key() {
        echo "$2" >"$sc/$1"
        case "$1" in net.ipv6.conf.all.disable_ipv6)
          for d in "$FAKE_ROOT"/proc/sys/net/ipv6/conf/*/disable_ipv6; do [ -f "$d" ] && echo "$2" >"$d"; done ;;
        esac
      }
      case "$1" in
        -n) cat "$sc/$2" 2>/dev/null || echo 0 ;;
        -q|-w) for a in "$@"; do case "$a" in *=*) set_key "${a%%=*}" "${a#*=}" ;; esac; done ;;
        --system)
          cat "$FAKE_ROOT"/etc/sysctl.d/*.conf 2>/dev/null | while IFS= read -r line; do
            case "$line" in ''|'#'*) continue ;; esac
            k="$(printf '%s' "${line%%=*}" | tr -d ' ')"; v="$(printf '%s' "${line#*=}" | tr -d ' ')"
            set_key "$k" "$v"
          done ;;
      esac
    fi
    exit 0 ;;
  mullvad)
    # Mullvad's DNS setting, printed as `mullvad dns get` prints it (measured
    # 2026-10-12, Mullvad 2026.3), kept in $FAKE/mullvad_dns. Linked only by a
    # test that puts Mullvad on the host (dt_mullvad).
    st="$FAKE/mullvad_dns"
    case "$1 $2" in
      "dns get")
        [ -f "$FAKE/mullvad_unreadable" ] && { echo "Error: Management RPC server or client error" >&2; exit 1; }
        cat "$st"; exit 0 ;;
      "dns set")
        all="$*"
        case "$3" in
          custom) shift 3; { echo "Custom DNS: yes"; echo "Servers:"; for a in "$@"; do echo "$a"; done; } >"$st" ;;
          default)
            shift 3; f=" $* "
            {
              echo "Custom DNS: no"
              for k in ads trackers malware adult-content gambling social-media; do
                v=false; case "$f" in *" --block-$k "*) v=true ;; esac
                printf 'Block %s: %s\n' "$(printf '%s' "$k" | tr '-' ' ')" "$v"
              done
            } >"$st" ;;
          *) exit 2 ;;
        esac
        # Connected ($FAKE/mullvad_connected, in a world), Mullvad writes its
        # tunnel servers into resolv.conf: custom 127.0.0.1 -> 127.0.0.1,
        # anything else -> its tunnel resolver. $FAKE/mullvad_settle holds how
        # many sleeps pass before a custom 127.0.0.1 write lands.
        if [ -n "${FAKE_ROOT:-}" ] && [ -f "$FAKE/mullvad_connected" ]; then
          rf="$FAKE_ROOT/etc/resolv.conf"; rm -f "$rf"
          if [ "$all" = "dns set custom 127.0.0.1" ] && [ -s "$FAKE/mullvad_settle" ]; then
            printf 'nameserver 10.64.0.1\n' >"$rf"; cp "$FAKE/mullvad_settle" "$FAKE/mullvad_pending"
          elif [ "$all" = "dns set custom 127.0.0.1" ]; then printf 'nameserver 127.0.0.1\n' >"$rf"
          else printf 'nameserver 10.64.0.1\n' >"$rf"; fi
        fi
        echo "Updated DNS settings"; exit 0 ;;
    esac
    exit 2 ;;
  sleep)
    # A command deadline (nd_bounded's watchdog) must really wait, or it kills
    # the command it guards at once. The installer's own polls are 5 s or less.
    # A new generation id that is taken waits 1 s for the next second's id
    # (nd_install_begin): returning at once would try the same id three
    # times, so two installs in one second failed (`generation … already
    # exists`, 2026-11-18). That wait is real; it costs about 2 s a group.
    # A retry's 20 s wait returns at once in a world with $FAKE/instant_retry.
    case "${1:-0}" in
      1) /bin/sleep 1 ;;
      20) [ -f "$FAKE/instant_retry" ] || exec /bin/sleep 20 ;;
      *[!0-9]*) ;;
      *) [ "$1" -lt 15 ] || exec /bin/sleep "$1" ;;
    esac
    if [ -s "$FAKE/mullvad_pending" ]; then
      n=$(($(cat "$FAKE/mullvad_pending") - 1))
      if [ "$n" -le 0 ]; then rm -f "$FAKE/mullvad_pending" "$FAKE_ROOT/etc/resolv.conf"; printf 'nameserver 127.0.0.1\n' >"$FAKE_ROOT/etc/resolv.conf"
      else echo "$n" >"$FAKE/mullvad_pending"; fi
    fi
    exit 0 ;;
esac
exit 0
STUB
  chmod 755 "$b/fakecmd"
  for s in sudo git curl shasum uname dig whoami systemctl sleep apt-get add-apt-repository dpkg dpkg-divert loginctl sysctl apparmor_parser usermod nmcli lsb_release update-grub; do
    ln -s fakecmd "$b/$s"
  done
  if [ "$plat" = linux ]; then
    for s in podman crun pkexec; do ln -s fakecmd "$b/$s"; done
  else
    for s in container brew softwareupdate sw_vers networksetup launchctl ifconfig dscacheutil killall pfctl route ditto xattr; do ln -s fakecmd "$b/$s"; done
  fi
  for s in $IP_TOOLS; do [ -e "$b/$s" ] || ln -s "$(type -P "$s")" "$b/$s"; done
}

# ip_tree <dir>: a copy of the checkout with the persistence scripts stubbed.
ip_tree() {
  local d="$1" f
  mkdir -p "$d"
  for f in install-deb.sh install-deb-hardened.sh install-mac.sh install-mac-hardened.sh nice-dns lib deb mac scripts unbound pihole pihole-hardened health routes release; do
    cp -R "$NICE_DNS_ROOT/$f" "$d/"
  done
  # shellcheck disable=SC2016  # expanded by the stubs
  cat >"$d/deb/persistent-podman.sh" <<'STUB'
#!/bin/sh
l="persistent-podman.sh"; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
if [ -n "${FAKE_ROOT:-}" ]; then
  # Like the real one: quadlets, then the pod restart, then the controller.
  m="deploy $(cat "$FAKE/git_head")"
  q="$HOME/.config/containers/systemd"; mkdir -p "$q"
  for f in nice-dns.network nice-dns.pod unbound.container pi-hole.container "tor-$1.container"; do printf '%s %s\n' "$f" "$m" >"$q/$f"; done
  mkdir -p "$q/pi-hole.container.d"; printf 'drop-in %s\n' "$m" >"$q/pi-hole.container.d/50-nice-dns-caps.conf"
  rf="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/unbound-route/forward-route.conf"
  if [ -f "$rf" ]; then r="$(sed -n 's/.*"\(route=[^"]*\)".*/\1/p' "$rf")"; else r=route-absent; fi
  printf 'persistent-podman.sh %s\n' "$r" >>"$FAKE/unbound-starts"
  if [ -f "$FAKE/never_ready" ]; then rm -f "$FAKE/never_ready"; else : >"$FAKE/dns_up"; fi
fi
[ -f "$FAKE/persist_fail" ] && exit 1
# The controller: its self-check, and an uninstall that removes it.
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\n# controller deploy %s\nprintf "nice-dns-health %%s\\n" "$*" >>"$FAKE_LOG"\ncase "$1" in self-check) [ -f "$FAKE/selfcheck_fail" ] && exit 1; echo ok ;; uninstall) rm -f "$0" ;; esac\nexit 0\n' "$(cat "$FAKE/git_head")" >"$HOME/.local/bin/nice-dns-health"
exit 0
STUB
  # shellcheck disable=SC2016
  cat >"$d/mac/persist.sh" <<'STUB'
#!/bin/sh
l="persist.sh"; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
if [ -n "${FAKE_ROOT:-}" ]; then
  # Like the real one: root helpers and sudoers, the controller, then the
  # start-container agent (whose first run pins DNS).
  m="deploy $(cat "$FAKE/git_head")"
  mkdir -p "$FAKE_ROOT/usr/local/sbin" "$FAKE_ROOT/etc/sudoers.d"
  for f in start-container.sh start-container-root.sh nice-dns-fetch-bridges.sh; do printf '%s %s\n' "$f" "$m" >"$FAKE_ROOT/usr/local/sbin/$f"; done
  printf 'sudoers %s\n' "$m" >"$FAKE_ROOT/etc/sudoers.d/start-container"
fi
[ -f "$FAKE/persist_fail" ] && exit 1
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\n# controller deploy %s\nprintf "nice-dns-health %%s\\n" "$*" >>"$FAKE_LOG"\ncase "$1" in self-check) [ -f "$FAKE/selfcheck_fail" ] && exit 1; echo ok ;; uninstall) rm -f "$0" ;; esac\nexit 0\n' "$(cat "$FAKE/git_head")" >"$HOME/.local/bin/nice-dns-health"
sh "$HOME/.local/bin/nice-dns-health" self-check >/dev/null || exit 1
if [ -n "${FAKE_ROOT:-}" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  printf 'controller agent %s\n' "$(cat "$FAKE/git_head")" >"$HOME/Library/LaunchAgents/org.nice-dns.health.plist"
  printf 'agent %s deploy %s\n' "$1" "$(cat "$FAKE/git_head")" >"$HOME/Library/LaunchAgents/org.nice-dns.start-container.plist"
  launchctl load "$HOME/Library/LaunchAgents/org.nice-dns.start-container.plist"
fi
exit 0
STUB
  chmod 755 "$d/deb/persistent-podman.sh" "$d/mac/persist.sh"
}

ip_bridges() {
  local f="$1" i
  mkdir -p "$(dirname "$f")"
  : >"$f"
  for i in 1 2 3 4 5; do
    printf 'BRIDGE%s=obfs4 192.0.2.%s:443 %040d cert=abc%s iat-mode=0\n' "$i" "$i" "$i" "$i" >>"$f"
  done
}

# ip_env <entrypoint>: a fresh world. Sets IP_W (world), IP_TREE (checkout
# copy), IP_HOME, IP_BIN, FAKE, FAKE_LOG, IP_STATE (the manifest dir).
ip_env() {
  local ep="$1" plat
  plat="$(ip_platform "$ep")"
  IP_W="$CASE_DIR/w-$ep" FAKE_ROOT=""
  rm -rf "$IP_W"
  mkdir -p "$IP_W"
  IP_TREE="$IP_W/src/nice-dns" IP_HOME="$IP_W/home" IP_BIN="$IP_W/bin"
  FAKE="$IP_W/fake" FAKE_LOG="$IP_W/fake/calls.log"
  mkdir -p "$FAKE" "$IP_HOME" "$IP_W/tmp"
  # /usr/share as the UI's detection reads it (ND_INST_SHARE): a desktop.
  IP_SHARE="$IP_W/share"
  mkdir -p "$IP_SHARE/xsessions"; : >"$IP_SHARE/xsessions/x.desktop"
  : >"$FAKE_LOG"
  ip_tree "$IP_TREE"
  ip_tree "$FAKE/upstream"
  ip_write_stubs "$IP_BIN" "$plat"
  printf '0123456789abcdef0123456789abcdef01234567\n' >"$FAKE/git_head"
  : >"$FAKE/nm_active"
  printf 'git\ncontainer\n' >"$FAKE/brew_installed"
  if [ "$plat" = linux ]; then
    IP_STATE="$IP_HOME/.local/state/nice-dns-install"
    IP_UNAME=Linux IP_ARCH=x86_64
    # The subordinate id files the lib reads (ND_INST_ETC): by default the
    # user already has ranges, as on any host that ran rootless podman.
    mkdir -p "$IP_W/etc"
    printf 'tester:100000:65536\n' >"$IP_W/etc/subuid"
    printf 'tester:100000:65536\n' >"$IP_W/etc/subgid"
  else
    IP_STATE="$IP_HOME/Library/Application Support/nice-dns-install"
    IP_UNAME=Darwin IP_ARCH=arm64
    ip_bridges "$IP_HOME/.config/nice-dns/bridges.env"
    # The runtime at version 0.1.0, with the images it needs for itself.
    echo 1 >"$FAKE/runtime"
    printf '%s %064d\n' ghcr.io/apple/container-builder-shim/builder:0.1.0 1 ghcr.io/apple/containerization/vminit:0.1.0 2 >"$FAKE/images"
  fi
}

# ip_run <script> [args...]: run an entrypoint in the world; IP_RC, IP_OUT.
ip_run() {
  local cwd="${IP_CWD:-$IP_W}"
  IP_OUT="$(cd "$cwd" && env -i HOME="$IP_HOME" USER=tester LOGNAME=tester PATH="${IP_PATH_EXTRA:+$IP_PATH_EXTRA:}$IP_BIN" \
    TMPDIR="$IP_W/tmp" XDG_STATE_HOME="$IP_HOME/.local/state" XDG_CONFIG_HOME="$IP_HOME/.config" XDG_DATA_HOME="${IP_XDG_DATA_HOME:-}" \
    XDG_RUNTIME_DIR="$IP_W/run" FAKE="$FAKE" FAKE_LOG="$FAKE_LOG" FAKE_UNAME="$IP_UNAME" FAKE_ARCH="$IP_ARCH" \
    ND_INST_ETC="$IP_W/etc" ND_INST_SHARE="$IP_SHARE" NICE_DNS_UI="${IP_UI:-}" ND_INST_SUDO_KEEPALIVE=0 ND_INST_REQUIRE_SIGNATURES="${ND_INST_REQUIRE_SIGNATURES:-}" FAKE_ROOT="${FAKE_ROOT:-}" ND_INST_ROOT="${FAKE_ROOT:-}" ND_PERSIST_ROOT="${ND_PERSIST_ROOT:-}" ND_INST_HELPER_STAGED="${ND_INST_HELPER_STAGED:-}" ND_INST_ROOT_OWNER="${ND_INST_ROOT_OWNER:-}" ND_INST_BREW_DIRS="${ND_INST_BREW_DIRS:-$IP_W/no-brew}" bash "$@" 2>&1 </dev/null)"
  IP_RC=$?
}
ip_install() { ip_run "$IP_TREE/$1.sh" "${@:2}"; }

# ip_fake_helper <file> [version] [deb|mac]: a stand-in for gui/helper's
# nice-dns-helper (default version: the one that platform's root-ops expects,
# deb by default). --version prints it; any
# other call is `--tree <dir> <verb> [args]`, logged as `nice-dns-helper
# <args>` and run as the real one does, through the root-held root-ops copy
# beside it (<dir of the helper>/nice-dns/root-ops, as /usr/libexec and
# /usr/local/libexec hold them), in root-ops' test mode (the fake sudo logs
# each root step root-ops takes).
ip_fake_helper() {
  local v="${2:-$(sed -n 's/^ND_HELPER_VERSION=//p' "$NICE_DNS_ROOT/${3:-deb}/root-ops")}"
  mkdir -p "$(dirname "$1")"
  # shellcheck disable=SC2016  # expanded by the helper
  printf '#!/bin/sh\n[ "$1" = --version ] && { echo %s; exit 0; }\n[ "$1" = --tree ] || exit 2\nl="nice-dns-helper"; for a in "$@"; do l="$l $a"; done; printf "%%s\\n" "$l" >>"$FAKE_LOG"\nND_ROOT_TREE="$2"; shift 2\nND_ROOT_TEST_SUDO="$(command -v sudo)" ND_ROOT_TEST_IN=1 ND_DNS_TEST_ROOT="$FAKE_ROOT"\nexport ND_ROOT_TREE ND_ROOT_TEST_SUDO ND_ROOT_TEST_IN ND_DNS_TEST_ROOT\nexec bash "$(dirname "$0")/nice-dns/root-ops" "$@"\n' "$v" >"$1"
  chmod 755 "$1"
}

ip_lines() { grep -nE -f <(printf '%s\n' "$2") "$1" 2>/dev/null || true; }
ip_first() { ip_lines "$1" "$2" | head -n 1 | cut -d: -f1; }
ip_last() { ip_lines "$1" "$2" | tail -n 1 | cut -d: -f1; }
ip_gen_current() { cat "$IP_STATE/current" 2>/dev/null; }
ip_row() { awk -F '\t' -v k="$2" '$1 == k { $1 = ""; sub(/^\t/, ""); print; exit }' OFS='\t' "$1"; }
ip_manifest() { printf '%s/generations/%s/prepare.tsv\n' "$IP_STATE" "$1"; }
ip_refs() { awk -F '\t' '$1 == "image" { print $3 }' "$1"; }
ip_has_image() { awk -v r="$1" '$1 == r { f = 1 } END { exit !f }' "$FAKE/images"; }
ip_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

ip_assert_untouched() {
  local what="$1"
  assert_eq "" "$(ip_lines "$FAKE_LOG" "$IP_DISRUPTIVE")" "$what: no disruptive call"
  assert_eq "" "$(ip_lines "$FAKE_LOG" "$IP_DNS_WRITE")" "$what: no DNS write"
}

# ─────────────────────────── worlds (dns-transaction, installers-interaction)

DT_PIN_MAC=172.31.240.250

dt_platforms() {
  local p="${NICE_DNS_OPT_PLATFORMS:-all}" x out=""
  [ "$p" = all ] && { printf 'linux macos\n'; return 0; }
  for x in $(printf '%s' "$p" | tr ',' ' '); do
    case "$x" in linux|macos) out="$out $x" ;; *) fail "unknown --platforms value '$x' (all, linux, macos)" ;; esac
  done
  printf '%s\n' "$out"
}
dt_select_platforms() { DT_PLATS="$(dt_platforms)" || exit 1; }
dt_ep_of() { if [ "$1" = linux ]; then echo install-deb; else echo install-mac; fi; }

# dt_world <entrypoint> <state>: ip_env plus a fake root in <state>.
#   linux: resolved (resolv.conf -> the systemd-resolved stub), file (a plain
#          DHCP resolv.conf), missing, legacy (an install from before records)
#   macos: fresh (Wi-Fi 192.168.1.1, Ethernet 9.9.9.9 149.112.112.112,
#          Thunderbolt Bridge empty), legacy (every service pinned)
dt_world() {
  local ep="$1" st="$2" r k s
  ip_env "$ep"
  FAKE_ROOT="$IP_W/root"; r="$FAKE_ROOT"
  mkdir -p "$r/etc" "$r/etc/sysctl.d" "$r/.systemd" "$r/.sysctl" "$r/run/systemd/resolve" "$r/usr/bin" "$r/usr/local/sbin"
  if [ "$(ip_platform "$ep")" = linux ]; then
    printf 'nameserver 127.0.0.53\noptions edns0 trust-ad\n' >"$r/run/systemd/resolve/stub-resolv.conf"
    : >"$r/.systemd/systemd-resolved.unit"; : >"$r/.systemd/NetworkManager.unit"
    echo enabled >"$r/.systemd/systemd-resolved.enabled"; echo active >"$r/.systemd/systemd-resolved.active"
    echo enabled >"$r/.systemd/NetworkManager.enabled"; echo active >"$r/.systemd/NetworkManager.active"
    printf '0\n' >"$r/.sysctl/net.ipv6.conf.all.disable_ipv6"
    printf '0\n' >"$r/.sysctl/net.ipv6.conf.default.disable_ipv6"
    printf '0\n' >"$r/.sysctl/net.ipv6.conf.lo.disable_ipv6"
    printf '1024\n' >"$r/.sysctl/net.ipv4.ip_unprivileged_port_start"
    # Per-device IPv6 switches as NetworkManager leaves them (the NIC with
    # ipv6.method auto, Mullvad's tunnel taking default): Task 2.1, 2026-10-12.
    for k in enp1s0 wg0-mullvad; do mkdir -p "$r/proc/sys/net/ipv6/conf/$k"; printf '0\n' >"$r/proc/sys/net/ipv6/conf/$k/disable_ipv6"; done
    case "$st" in
      resolved) ln -s ../run/systemd/resolve/stub-resolv.conf "$r/etc/resolv.conf" ;;
      file) printf '# Generated by NetworkManager\nsearch lan\nnameserver 192.168.1.1\n' >"$r/etc/resolv.conf"; chmod 644 "$r/etc/resolv.conf" ;;
      missing) ;;
      legacy)
        printf 'nameserver 127.0.0.1\n' >"$r/etc/resolv.conf"
        echo disabled >"$r/.systemd/systemd-resolved.enabled"; echo inactive >"$r/.systemd/systemd-resolved.active"
        mkdir -p "$r/etc/NetworkManager/conf.d" "$r/etc/systemd/system"
        printf '[main]\ndns=none\n' >"$r/etc/NetworkManager/conf.d/90-nice-dns.conf"
        : >"$r/etc/systemd/system/custom-dns-deb.service" ;;
    esac
  else
    mkdir -p "$r/.netsvc/dns"
    printf '%s\n' "$IP_TREE/mac/start-container-root.sh" >"$FAKE/agent_helper"
    printf 'Wi-Fi\nEthernet\nThunderbolt Bridge\n' >"$r/.netsvc/list"
    case "$st" in
      fresh)
        printf '192.168.1.1\n' >"$r/.netsvc/dns/Wi-Fi"
        printf '9.9.9.9\n149.112.112.112\n' >"$r/.netsvc/dns/Ethernet" ;;
      legacy)
        for s in Wi-Fi Ethernet 'Thunderbolt Bridge'; do printf '%s\n' "$DT_PIN_MAC" >"$r/.netsvc/dns/$s"; done
        : >"$r/usr/local/sbin/start-container.sh" ;;
    esac
  fi
  export FAKE_ROOT
}

# dt_dns_state: the host DNS state the installers own, canonical, for exact
# comparison (the helpers' own record is not part of it).
dt_dns_state() {
  local r="$FAKE_ROOT" f k s
  if [ -f "$r/.netsvc/list" ]; then
    while IFS= read -r s; do printf 'service %s: %s\n' "$s" "$(cat "$r/.netsvc/dns/$s" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"; done <"$r/.netsvc/list"
    return 0
  fi
  if [ -L "$r/etc/resolv.conf" ]; then printf 'resolv symlink %s\n' "$(readlink "$r/etc/resolv.conf")"
  elif [ -f "$r/etc/resolv.conf" ]; then printf 'resolv file %s\n' "$(ip_mode "$r/etc/resolv.conf")"; sed 's/^/  /' "$r/etc/resolv.conf"
  else echo 'resolv missing'; fi
  for k in systemd-resolved.enabled systemd-resolved.active; do printf '%s %s\n' "$k" "$(cat "$r/.systemd/$k" 2>/dev/null)"; done
  for k in all default lo; do printf 'sysctl %s %s\n' "$k" "$(cat "$r/.sysctl/net.ipv6.conf.$k.disable_ipv6" 2>/dev/null)"; done
  for f in "$r"/proc/sys/net/ipv6/conf/*/disable_ipv6; do [ -f "$f" ] && printf 'device %s %s\n' "$(basename "$(dirname "$f")")" "$(cat "$f")"; done
  for f in "$r"/.nm/*/; do [ -d "$f" ] && printf 'profile %s ipv6 %s\n' "$(basename "$f")" "$(cat "$f/ipv6" 2>/dev/null || echo auto)"; done
  for f in etc/NetworkManager/conf.d/90-nice-dns.conf etc/NetworkManager/dispatcher.d/90-nice-dns-pin \
           etc/NetworkManager/dispatcher.d/91-nice-dns-ipv6 etc/NetworkManager/dispatcher.d/pre-up.d/91-nice-dns-ipv6 \
           etc/systemd/system/custom-dns-deb.service etc/sysctl.d/99-nice-dns-disable-ipv6.conf \
           etc/systemd/system/NetworkManager-wait-online.service.d/10-wait-for-connectivity.conf usr/bin/custom-dns-deb; do
    [ -e "$r/$f" ] && printf 'owned %s\n' "$f"
  done
  return 0
}

# dt_pinned: every owned resolver setting points at the stack.
dt_pinned() {
  local s
  if [ -f "$FAKE_ROOT/.netsvc/list" ]; then
    while IFS= read -r s; do [ "$(cat "$FAKE_ROOT/.netsvc/dns/$s" 2>/dev/null)" = "$DT_PIN_MAC" ] || return 1; done <"$FAKE_ROOT/.netsvc/list"
    return 0
  fi
  [ -f "$FAKE_ROOT/etc/resolv.conf" ] && [ ! -L "$FAKE_ROOT/etc/resolv.conf" ] && [ "$(cat "$FAKE_ROOT/etc/resolv.conf")" = 'nameserver 127.0.0.1' ]
}

# dt_helper <platform> <verb>: one helper call as the installer makes it.
dt_helper() {
  local h
  if [ "$1" = linux ]; then h="$IP_TREE/deb/custom-dns-deb"; else h="$IP_TREE/mac/start-container-root.sh"; fi
  DT_OUT="$(env -i HOME="$IP_HOME" PATH="$IP_BIN" FAKE="$FAKE" FAKE_LOG="$FAKE_LOG" FAKE_ROOT="$FAKE_ROOT" \
    ND_DNS_TEST_ROOT="$FAKE_ROOT" bash "$h" "$2" 2>&1)"
  DT_RC=$?
}
dt_pin_verb() { if [ "$1" = linux ]; then echo pin; else echo post; fi; }
dt_receipt() { if [ "$1" = linux ]; then echo "$FAKE_ROOT/var/lib/nice-dns/dns-owned/receipt.tsv"; else echo "$FAKE_ROOT/var/db/nice-dns/dns-owned/receipt.tsv"; fi; }

# dt_deploy_state: the deployment an install replaces (marker files, the
# :latest images the stack runs, whether it answers).
dt_deploy_state() {
  local f
  for f in "$IP_HOME/.config/containers/systemd"/* "$IP_HOME/.local/bin/nice-dns-health" \
           "$IP_HOME/Library/LaunchAgents"/*.plist "$FAKE_ROOT/usr/local/sbin"/* "$FAKE_ROOT/etc/sudoers.d"/*; do
    [ -f "$f" ] && printf '%s: %s\n' "${f#"$IP_W"/}" "$(cat "$f")"
  done
  # The references the stack runs; pulled upstream bases are build inputs.
  awk '$1 ~ /^(localhost\/)?(unbound|pi-hole|pi-hole-hardened-base):latest$|^docker\.io\/sureserver\/tor-(haproxy|socat):latest$/' \
    "$FAKE/images" 2>/dev/null | sort
  [ -f "$FAKE/dns_up" ] && echo 'stack answers'
  return 0
}

# dt_installed <entrypoint>: a completed install at source A, log cleared,
# the next install at source B.
dt_installed() {
  ip_install "$1"
  assert_rc 0 "$IP_RC" "$1: the first install: $IP_OUT"
  : >"$FAKE_LOG"
  printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' >"$FAKE/git_head"
}

dt_linux_states() { printf 'resolved file missing\n'; }
dt_fresh_state() { if [ "$(ip_platform "$1")" = linux ]; then echo resolved; else echo fresh; fi; }

