# shellcheck shell=bash
# Health fakes shared by unit/observations and integration/controller-interaction
# (Sub-plan 3). Sourced by group files; the runner provides CASE_DIR. POSIX sh
# stubs for dig, podman/container, networksetup, scutil, systemctl,
# journalctl, launchctl, ss, lsof and uname, whose behaviour comes from files
# under $FAKE and whose calls are appended to $FAKE_LOG; the runtime fake also
# plays the proxy image's /app/data/control restart interface.
#
#   ob_write_stubs <bindir>      write the stubs
#   ob_dig_file <file> <qname> <status> [owner TYPE rdata]...
#   ob_dig <qname> <status> [...]   the same into $FAKE/dig/<qname>
#   ob_fake_data <dir> <platform>   a healthy stack

# ob_write_stubs <bindir>: POSIX sh fakes. Behaviour comes from files under
# $FAKE; every call is appended to $FAKE_LOG.
ob_write_stubs() {
  local b="$1"
  mkdir -p "$b"
  cat >"$b/dig" <<'STUB'
#!/bin/sh
l=dig; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
server="" port=53 q=""
while [ $# -gt 0 ]; do
  case "$1" in
    @*) server="${1#@}" ;;
    -p) port="$2"; shift ;;
    +*|-*) ;;
    *) [ -z "$q" ] && q="$1" ;;
  esac
  shift
done
f="$FAKE/dig/$q"
if [ "$server" != "$(cat "$FAKE/addr")" ] || [ "$port" != 53 ] || [ ! -f "$f" ]; then
  printf '\n; <<>> DiG 9.10.6 <<>> @%s %s\n; (1 server found)\n;; global options: +cmd\n;; connection timed out; no servers could be reached\n' "$server" "$q"
  exit 9
fi
if [ -f "$f.hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 9; fi
cat "$f"
exit "$(cat "$f.rc" 2>/dev/null || echo 0)"
STUB
  # One runtime fake serves as podman (Linux) and container (macOS).
  cat >"$b/podman" <<'STUB'
#!/bin/sh
me="$(basename "$0")"
l="$me"; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
if [ -f "$FAKE/rt.hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi
# $FAKE/rt.warn: podman prints its storage-driver warning on every call, as
# on a host whose storage.conf names no driver (mint, podman 5.8.1; BL-054).
if [ -f "$FAKE/rt.warn" ] && [ "$me" = podman ]; then
  echo 'time="2026-11-19T07:06:24Z" level=warning msg="The storage '"'"'driver'"'"' option should be set in /usr/share/containers/storage.conf. A driver was picked automatically."' >&2
fi
table() {
  printf 'ID           IMAGE                                    OS     ARCH   STATE    IP                 CPUS  MEMORY  STARTED\n'
  while IFS= read -r n; do
    # The stack's addresses (mac/start-container.sh); $FAKE/ip_<name> overrides.
    case "$n" in pi-hole) ip=172.31.240.250 ;; unbound) ip=172.31.240.251 ;; tor-*) ip=172.31.240.252 ;; *) ip=172.31.240.253 ;; esac
    [ -f "$FAKE/ip_$n" ] && ip="$(cat "$FAKE/ip_$n")"
    [ -n "$n" ] && printf '%-12s %-40s linux  arm64  running  %s/29  1     256 MB  %s\n' "$n" "$n:latest" "$ip" "$(cat "$FAKE/started" 2>/dev/null || echo 2026-09-23T22:16:33Z)"
  done <"$FAKE/running"
  if [ "$1" = all ] && [ -f "$FAKE/stopped" ]; then
    while IFS= read -r n; do
      [ -n "$n" ] && printf '%-12s %-40s linux  arm64  stopped                     1     256 MB\n' "$n" "$n:latest"
    done <"$FAKE/stopped"
  fi
}
ctr=0
if [ "$me" = podman ] && [ "$1 ${2:-}" = "container inspect" ]; then ctr=1; shift; fi
case "$1" in
  ps)
    if [ "$me" = container ]; then echo "Error: Plugin 'container-ps' not found."; exit 0; fi
    if [ -f "$FAKE/rt.down" ]; then printf 'Error: cannot open storage:\tdatabase is locked\nsecond line\n' >&2; exit 125; fi
    # $FAKE/paused: names in $FAKE/running that are paused. Plain `ps` lists
    # running containers only, as podman does; the status filter lists both.
    case "$*" in
      *status=running*) cat "$FAKE/running" ;;
      *-a*) cat "$FAKE/running" "$FAKE/stopped" 2>/dev/null ;;
      *) grep -vxF -f "$FAKE/paused" "$FAKE/running" 2>/dev/null || { [ -s "$FAKE/paused" ] || cat "$FAKE/running"; } ;;
    esac
    exit 0 ;;
  ls|list)
    [ "$me" = container ] || { echo "Error: unknown command \"$1\" for \"podman\"" >&2; exit 125; }
    if [ -f "$FAKE/rt.errexit0" ]; then echo "Error: XPC connection error: Connection invalid"; exit 0; fi
    if [ -f "$FAKE/rt.down" ]; then echo "Error: failed to connect to the container API server" >&2; exit 1; fi
    # $FAKE/state.hang: `ls -a` (the container-state read) never answers.
    case "${2:-}" in
      -a|--all)
        if [ -f "$FAKE/state.hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi
        table all ;;
      *) table running ;;
    esac
    exit 0 ;;
  exec)
    # `exec --user U C cmd...` (the Unbound container, run as unbound).
    if [ "$2" = --user ]; then a1="$1"; shift 3; set -- "$a1" "$@"; fi
    c="$2"; shift 2
    if ! grep -qxF "$c" "$FAKE/running"; then echo "Error: no container with name or ID \"$c\" found: no such container" >&2; exit 125; fi
    case "$1" in
      /usr/local/bin/nice-dns-route-probe)
        port="$2" name="$3"
        mode="$(cat "$FAKE/probe/$port" 2>/dev/null || echo ok)"
        case "$mode" in
          ok) echo "port=$port name=$name result=ok rcode=NOERROR ms=412"; exit 0 ;;
          nxdomain) echo "port=$port name=$name result=ok rcode=NXDOMAIN ms=380"; exit 0 ;;
          servfail) echo "port=$port name=$name result=dns-error rcode=SERVFAIL ms=90"; exit 1 ;;
          no-answer) echo "port=$port name=$name result=no-answer rcode=- ms=10004"; exit 1 ;;
          timeout) echo "port=$port name=$name result=no-answer rcode=- ms=10002 error=timeout"; exit 1 ;;
          wrong-port) echo "port=1 name=$name result=ok rcode=NOERROR ms=5"; exit 0 ;;
          garbage) printf 'OCI runtime exec failed:\texec failed\nno such file\n' >&2; exit 126 ;;
          hang) sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1 ;;
        esac ;;
      # Unbound's control client: $FAKE/unbound_control is refused, hang (a
      # frozen daemon: the socket accepts and never answers) or missing.
      unbound-control)
        case "$(cat "$FAKE/unbound_control" 2>/dev/null)" in
          refused) echo 'error: connect: Connection refused for /run/unbound/control.sock' >&2; exit 1 ;;
          exec-error) printf 'time="x" level=warning msg="Failed to add conmon to systemd sandbox cgroup"\nError: OCI runtime error\n' >&2; exit 125 ;;
          hang) sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1 ;;
          missing)
            if [ "$me" = container ]; then echo 'Error: failed to start process (cause: "internalError: "failed to find target executable unbound-control"")' >&2; exit 1; fi
            echo 'Error: crun: executable file `unbound-control` not found in $PATH' >&2; exit 127 ;;
        esac
        exit 0 ;;
      # A plain exec: $FAKE/exec_hang is a runtime that cannot exec at all.
      true) if [ -f "$FAKE/exec_hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi; exit 0 ;;
      /usr/local/bin/nice-dns-unbound-start)
        if [ -f "$FAKE/unbound_probe_hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi
        if [ "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null)" = exec-error ]; then printf 'time="x" level=warning msg="sandbox cgroup"\nError: OCI runtime error\n' >&2; exit 125; fi
        # "missing": an Unbound image without the tool, as each runtime
        # really reports it (observed 2026-09-25): podman/crun 127, Apple
        # container exit 1 with its own message.
        if [ "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null)" = missing ]; then
          if [ "$me" = container ]; then echo 'Error: failed to start process (cause: "internalError: "failed to find target executable /usr/local/bin/nice-dns-unbound-start"")' >&2; exit 1; fi
          echo 'Error: crun: executable file `/usr/local/bin/nice-dns-unbound-start` not found in $PATH: No such file or directory: OCI runtime attempted to invoke a command that was not found' >&2; exit 127
        fi
        exit "$(cat "$FAKE/unbound_probe_rc" 2>/dev/null || echo 0)" ;;
      # The proxy image's acknowledged-restart control directory
      # (/app/data/control): $FAKE/ctl holds its files; $FAKE/ack (new, same
      # or refused) makes the image answer a request.
      test) exit "$(cat "$FAKE/cap_rc" 2>/dev/null || echo 0)" ;;
      cat) f="$FAKE/ctl/$(basename "$2")"; [ -f "$f" ] || exit 1; cat "$f" ;;
      sh)
        id="$5"; mkdir -p "$FAKE/ctl"
        printf '%s\n' "$id" >"$FAKE/ctl/tor-restart-request"
        if [ -f "$FAKE/ack" ]; then
          g="$(awk -F '\t' '$1 == "generation" { print $2 }' "$FAKE/ctl/tor-generation" 2>/dev/null)"; g="${g:-1}"
          p="$(awk -F '\t' '$1 == "tor_pid" { print $2 }' "$FAKE/ctl/tor-generation" 2>/dev/null)"; st=respawned
          case "$(cat "$FAKE/ack")" in new) g=$((g + 1)); p=$((1000 + g)) ;; refused) st=refused ;; esac
          printf 'request_id\t%s\nstatus\t%s\ngeneration\t%s\ntor_pid\t%s\nutc\tx\n' "$id" "$st" "$g" "$p" >"$FAKE/ctl/tor-restart-ack"
          printf 'generation\t%s\ntor_pid\t%s\n' "$g" "$p" >"$FAKE/ctl/tor-generation"
        fi ;;
    esac
    exit 0 ;;
  logs)
    # Each CLI's own tail flag: podman --tail N, Apple container -n N (it has
    # no --tail). $FAKE/logs holds the container output.
    if [ "$me" = container ]; then want=-n; else want=--tail; fi
    if [ "$2" != "$want" ]; then echo "Error: unknown option '$2'" >&2; exit 64; fi
    if [ -f "$FAKE/logs.hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi
    cat "$FAKE/logs" 2>/dev/null; exit 0 ;;
  inspect)
    # `inspect -f {{.Image}} <name>`: the image a container runs, from
    # $FAKE/image_<name> (no file: no such container).
    case "$*" in *'{{.Image}}'*)
      for n in "$@"; do :; done
      [ -f "$FAKE/image_$n" ] || { echo "Error: no such container $n" >&2; exit 125; }
      cat "$FAKE/image_$n"; exit 0 ;;
    esac
    # The container-state format (nd_platform_container_state): podman's
    # output is $FAKE/state_<name>; $FAKE/state_<name>.fail is an inspect
    # error, $FAKE/state.hang no answer; otherwise running, stopped or absent.
    case "$*" in *'{{.RestartCount}}'*)
      for n in "$@"; do :; done
      if [ -f "$FAKE/state.hang" ]; then sleep "$(cat "$FAKE/hang_secs")" & wait; exit 1; fi
      if [ -f "$FAKE/state_$n.fail" ]; then echo "Error: no such object: \"$n\"" >&2; exit 125; fi
      if [ -f "$FAKE/state_$n" ]; then cat "$FAKE/state_$n"; exit 0; fi
      if grep -qxF "$n" "$FAKE/running"; then echo 'running healthy 0 0'; exit 0; fi
      if grep -qxF "$n" "$FAKE/stopped" 2>/dev/null; then echo 'exited none 0 0'; exit 0; fi
      # Gone: a bare inspect finds the image of that name, which has no state
      # (podman 5.8.1, userver 2026-12-31); `container inspect` does not.
      if [ "$ctr" = 1 ]; then echo "Error: no such container \"$n\"" >&2; exit 125; fi
      echo "Error: template: inspect:1:19: executing \"inspect\" at <.State.Status>: can't evaluate field State in type interface {}" >&2; exit 125 ;;
    esac
    printf 'id-1 %s running\n' "$(cat "$FAKE/started" 2>/dev/null || echo 2026-09-23T22:16:33Z)" ;;
  run)
    # The image's bridge-eval (Task 2.2): -v <host>:/pool, -out /pool/<file>.
    # $FAKE/bridge_eval: "set <file>" writes that file, "fail" exits 1,
    # "slow <secs> <file>" sleeps first.
    pool="" out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -v) pool="${2%%:*}"; shift ;;
        -out) out="${2#/pool/}"; shift ;;
      esac
      shift
    done
    set -- $(cat "$FAKE/bridge_eval" 2>/dev/null || echo fail)
    case "$1" in
      set) cat "$2" >"$pool/$out" ;;
      slow) sleep "$2"; cat "$3" >"$pool/$out" ;;
      *) exit 1 ;;
    esac
    exit 0 ;;
  system) exit 0 ;;
esac
exit 0
STUB
  cp "$b/podman" "$b/container"
  cat >"$b/networksetup" <<'STUB'
#!/bin/sh
l=networksetup; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
case "$1" in
  -listallnetworkservices)
    echo "An asterisk (*) denotes that a network service is disabled."
    cat "$FAKE/services" ;;
  -getdnsservers)
    if [ -s "$FAKE/dns/$2" ]; then cat "$FAKE/dns/$2"; else echo "There aren't any DNS Servers set on $2."; fi ;;
esac
exit 0
STUB
  cat >"$b/scutil" <<'STUB'
#!/bin/sh
l=scutil; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
[ "$1" = --dns ] || exit 0
printf 'DNS configuration\n\nresolver #1\n  search domain[0] : Home\n  nameserver[0] : %s\n  flags    : Request A records\n  reach    : 0x00000002 (Reachable)\n\n' "$(cat "$FAKE/scutil_ns")"
printf 'resolver #2\n  domain   : local\n  options  : mdns\n  timeout  : 5\n  flags    : Request A records\n  reach    : 0x00000000 (Not Reachable)\n  order    : 300000\n\n'
printf 'DNS configuration (for scoped queries)\n\nresolver #1\n  search domain[0] : Home\n  nameserver[0] : 192.168.1.1\n  if_index : 15 (en0)\n  flags    : Scoped, Request A records\n  reach    : 0x00020002 (Reachable,Directly Reachable Address)\n'
exit 0
STUB
  local s
  # shellcheck disable=SC2016  # the stubs expand these when they run
  for s in systemctl journalctl launchctl ss lsof; do
    printf '#!/bin/sh\nl=%s; for a in "$@"; do l="$l $a"; done; printf "%%s\\n" "$l" >>"$FAKE_LOG"\nexit 0\n' "$s" >"$b/$s"
  done
  # A service restart (systemctl --user restart, launchctl kickstart -k)
  # gives the containers a new start time when $FAKE/restart_changes exists.
  for s in systemctl launchctl; do
    cat >"$b/$s" <<'STUB'
#!/bin/sh
me="$(basename "$0")"
l="$me"; for a in "$@"; do l="$l $a"; done; printf '%s\n' "$l" >>"$FAKE_LOG"
case "$me $*" in
  # A unit's restart count (nd_platform_container_state): $FAKE/nrestarts_<unit>,
  # 0 without one; $FAKE/nrestarts.fail is a manager that does not answer.
  "systemctl --user show -p NRestarts --value "*)
    for u in "$@"; do :; done
    if [ -f "$FAKE/nrestarts.fail" ]; then echo "Failed to connect to bus: No such file or directory" >&2; exit 1; fi
    cat "$FAKE/nrestarts_$u" 2>/dev/null || echo 0
    exit 0 ;;
  "systemctl --user restart "*|"launchctl kickstart -k "*)
    [ -f "$FAKE/restart_changes" ] && echo "restarted-$(date +%s)-$$" >"$FAKE/started" ;;
esac
exit 0
STUB
  done
  # shellcheck disable=SC2016  # expanded by the stub
  printf '#!/bin/sh\nprintf "%%s\\n" "${FAKE_UNAME:-Linux}"\n' >"$b/uname"
  for s in dig podman container networksetup scutil systemctl journalctl launchctl ss lsof uname; do chmod 755 "$b/$s"; done
}

# ob_dig_file <file> <qname> <status> [owner TYPE rdata]...: a full dig
# response (header, question, answer and, for negative answers, authority).
ob_dig_file() {
  local f="$1" q="$2" st="$3" r o t d
  shift 3
  {
    printf '\n; <<>> DiG 9.18.39-0ubuntu0.24.04.2-Ubuntu <<>> -p 53 @x %s A\n; (1 server found)\n;; global options: +cmd\n;; Got answer:\n' "$q"
    printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 4242\n' "$st"
    printf ';; flags: qr rd ra; QUERY: 1, ANSWER: %s, AUTHORITY: 0, ADDITIONAL: 1\n\n' "$#"
    printf ';; OPT PSEUDOSECTION:\n; EDNS: version: 0, flags:; udp: 1232\n;; QUESTION SECTION:\n;%s.\t\t\tIN\tA\n\n' "$q"
    if [ $# -gt 0 ]; then
      printf ';; ANSWER SECTION:\n'
      for r in "$@"; do
        o="${r%% *}"; t="${r#* }"; d="${t#* }"; t="${t%% *}"
        printf '%s.\t300\tIN\t%s\t%s\n' "$o" "$t" "$d"
      done
      printf '\n'
    fi
    case "$st" in NXDOMAIN|NOERROR)
      [ $# -eq 0 ] && printf ';; AUTHORITY SECTION:\n%s.\t1800\tIN\tSOA\tns1.example. hostmaster.example. 1 2 3 4 5\n\n' "$q" ;;
    esac
    printf ';; Query time: 3 msec\n;; SERVER: x#53(x) (UDP)\n;; WHEN: Thu Sep 25 06:00:00 BST 2026\n;; MSG SIZE  rcvd: 59\n\n'
  } >"$f"
}
ob_dig() { ob_dig_file "$FAKE/dig/$1" "$@"; }

# ob_fake_data <fake dir> <platform>: a healthy stack.
ob_fake_data() {
  local d="$1" svc
  mkdir -p "$d/dig" "$d/probe" "$d/dns"
  : >"$d/calls.log"
  printf 'pi-hole\nunbound\ntor-haproxy\n' >"$d/running"
  if [ "$2" = macos ]; then printf '172.31.240.250\n' >"$d/addr"; else printf '127.0.0.1\n' >"$d/addr"; fi
  printf '%s\n' $((4000 + RANDOM % 900)) >"$d/hang_secs"
  printf 'Ethernet\nThunderbolt Bridge\nWi-Fi\n*USB 10/100/1000 LAN\n' >"$d/services"
  for svc in Ethernet 'Thunderbolt Bridge' Wi-Fi; do printf '172.31.240.250\n' >"$d/dns/$svc"; done
  printf '172.31.240.250\n' >"$d/scutil_ns"
  ob_dig_file "$d/dig/pi.hole" pi.hole NOERROR "pi.hole A 10.88.0.5"
  ob_dig_file "$d/dig/doubleclick.net" doubleclick.net NOERROR "doubleclick.net A 0.0.0.0"
  ob_dig_file "$d/dig/cloudflare.com" cloudflare.com NOERROR "cloudflare.com A 104.16.132.229" "cloudflare.com A 104.16.133.229"
  mkdir -p "$d/ctl"
  printf 'generation\t1\ntor_pid\t1001\n' >"$d/ctl/tor-generation"
}

# ob_install_state [publish...]: an installed Linux generation as the
# installer records it ($XDG_STATE_HOME/nice-dns-install: current, and the
# generation's prepare.tsv and activated), its quadlets
# ($XDG_CONFIG_HOME/containers/systemd/nice-dns.pod with the given
# PublishPort values, default the loopback ones; no other unit), and the
# runtime running exactly the recorded images ($FAKE/image_<container>).
# OB_GEN is the generation.
ob_install_state() {
  local sd="$XDG_STATE_HOME/nice-dns-install" q="$XDG_CONFIG_HOME/containers/systemd" p
  OB_GEN=20261012T120000Z-0123456789ab
  mkdir -p "$sd/generations/$OB_GEN" "$q"
  printf '%s\n' "$OB_GEN" >"$sd/current"
  printf '2026-10-12T12:05:00Z\n' >"$sd/generations/$OB_GEN/activated"
  {
    printf 'schema\tnice-dns-install-prepare/1\ngeneration\t%s\nplatform\tlinux\nvariant\thaproxy\n' "$OB_GEN"
    printf 'source_commit\t0123456789abcdef0123456789abcdef01234567\n'
    printf 'lock\tsha256:%064d\n' 7
    printf 'image\tunbound\tlocalhost/unbound:%s\t%064d\n' "$OB_GEN" 1
    printf 'image\tpi-hole\tlocalhost/pi-hole:%s\t%064d\n' "$OB_GEN" 2
    printf 'image\tproxy\tlocalhost/tor-haproxy:%s\t%064d\n' "$OB_GEN" 3
  } >"$sd/generations/$OB_GEN/prepare.tsv"
  printf '%064d\n' 1 >"$FAKE/image_unbound"
  printf '%064d\n' 2 >"$FAKE/image_pi-hole"
  printf '%064d\n' 3 >"$FAKE/image_tor-haproxy"
  rm -rf "$q"/*.container "$q"/*.d
  [ $# -gt 0 ] || set -- 127.0.0.1:53:53/tcp 127.0.0.1:53:53/udp 127.0.0.1:8880:80
  { printf '[Pod]\nPodName=nice-dns\n'; for p in "$@"; do printf 'PublishPort=%s\n' "$p"; done; } >"$q/nice-dns.pod"
}
