#!/usr/bin/env bash
# Disposable test-target adapter (sub-plan 01, Task 2.1; ARCH-03, ARCH-09).
#
# Usage:
#   bash tests/live/target.sh validate --targets FILE
#   bash tests/live/target.sh <operation> ALIAS --targets FILE [--component NAME]
#
# Operations (a fixed allow-list; there is no free-form remote command):
#   probe            read-only identity (machine id, hostname, platform, versions)
#   snapshot         read-only capture of containers, images and DNS ownership
#                    into $ARTIFACT_DIR/targets/ALIAS/ (required before any
#                    mutation, and bound to the machine it was taken from)
#   sever-upstream   stop the Tor proxy container (--component tor-haproxy|tor-socat)
#                    while Pi-hole and Unbound keep listening
#   heal-upstream    start that container again
#   restore          start every allow-listed container the snapshot saw running;
#                    on Linux also put back a bridges.env cut-bridges left
#                    (bridges.env.harness-cut, a run killed in BT-ON-FEW)
#   config           read-only effective configuration: image references and
#                    digests, Pi-hole variant and upstreams, Unbound config,
#                    proxy listeners/backends, health tooling, DNS owner.
#                    Filtered at the source: never process arguments, env,
#                    torrc or pihole.toml secrets (bridge lines, the web-login hash).
#   health           the verdict of the target's existing health mechanisms:
#                    runtime healthcheck state (observed, never invoked) and
#                    the installed nice-dns-health, run with its recovery
#                    grace forced out of reach so it can only log
#   collect          run tests/live/collect.sh on the target against its
#                    client resolver (Pi-hole): --workload W --count N
#                    [--timeout-ms MS] [--pause-ms MS] --identity FILE;
#                    samples on stdout. With --after-sleep SECS (30..600;
#                    needs the run's snapshot) the target first suspends for
#                    SECS seconds and wakes by its own alarm (Linux: sudo
#                    rtcwake -m mem; macOS: sudo pmset relative wake, then
#                    pmset sleepnow), and the queries start once its default
#                    gateway answers: DEC-012's wake sample. With no default
#                    route after NICE_DNS_WAKE_ROUTE_S (1..600, default 60)
#                    seconds, Linux brings the Wi-Fi profile that was active
#                    before the sleep back once (sudo nmcli, by UUID) and waits
#                    as long again, noting `note wifi-recovered` on the woke
#                    line; still no route fails the call with `no default
#                    route after the wake` and no sample (BL-026). With
#                    --after-sleep SECS --first-answer CAP (30..600) the
#                    one query is replaced by DEC-014's `first_answer` row,
#                    timed from the wake and capped at CAP, between `route`
#                    and `proxy_generation` rows read before the sleep and
#                    after the answer; DEC-012's sample is unchanged (BL-025).
#   freeze-upstream  SIGSTOP the tor process inside --component, so every
#                    listener (Pi-hole, Unbound, the proxy) stays up while
#                    upstream is dead; a detached remote timer thaws it after
#                    NICE_DNS_FREEZE_MAX_SECS (default 900) whatever happens here
#   thaw-upstream    SIGCONT that tor process
#   install-cell     reinstall the stack as --cell PROXY/PIHOLE with the
#                    product's own installer (install-{deb,mac}{,-hardened}.sh)
#                    run from this checkout's `git archive` of --source-sha
#                    SHA, sent inline (the target's own DNS may be the broken
#                    stack being replaced, so nothing is fetched there). Every
#                    entrypoint installs the tree it sits in (Sub-plan 4 Task
#                    1.1), so no platform depends on GitHub main any more. The
#                    installer's output is streamed back; it may carry bridge
#                    lines, so keep it out of portable evidence. It and
#                    uninstall-cell end at NICE_DNS_INSTALL_CELL_MAX (1..7200,
#                    default 1800) seconds, `command` at NICE_DNS_COMMAND_MAX
#                    (default 900), build-proxy and arm-prepare at
#                    NICE_DNS_BUILD_MAX (default 3600): a call that never
#                    returns fails with `timeout: <op>` (BL-060). The read-only
#                    reports, fresh-name, fault-route and heal-route end at
#                    NICE_DNS_REPORT_MAX (default 300)
#   helper-report    read-only (Sub-plan 5 Task 2.6): nice-dns-helper on the
#                    target (present, owner uid, mode, --version), the sha256
#                    of the root-held root-ops it runs, and on Linux the polkit
#                    action and test rule, on macOS its owner file.
#   polkit-test-rule --mode add|remove, Linux only: a temporary polkit rule,
#                    /etc/polkit-1/rules.d/90-nice-dns-test.rules, granting the
#                    target user org.nice-dns.helper with no password, so a run
#                    without a terminal needs no one at the screen. Never
#                    shipped; the group removes it whatever happens.
#   uninstall-cell   the same entrypoint and archive, run with `uninstall`
#                    (--cell names the entrypoint; the proxy is ignored).
#   lifecycle-report read-only (Sub-plan 4 Task 2.3): the installed generation
#                    and the images the containers run, the controller's
#                    install record, the nice-dns volumes, the state markers,
#                    DNS ownership, schedules, the macOS sudoers rule, Linux
#                    :53 listeners, and the Pi-hole admin API asked
#                    anonymously, with a wrong password and with the
#                    deployment's (read on the target from its file, never
#                    printed; the session is closed again), and a salted id
#                    of that password to compare across a reinstall.
#   watch-dns        read-only: one row per 2 s of the host's resolver
#                    settings for NICE_DNS_WATCH_SECS (10..3600, default 1800)
#                    or until the caller hangs up; streamed.
#   mark-state       write the run's marker into each state the deployment
#                    must keep (the Tor data volume, the anchor volume) and
#                    one operator allow rule through the admin API. Hardened
#                    cells also need the pi-hole-hardened sibling, which has
#                    no public source (no GitHub repo, no Docker Hub image):
#                    --hardened-sha SHA must equal this checkout's sibling
#                    ../pi-hole-hardened HEAD, whose `git archive` is sent
#                    inline and unpacked next to the clone.
#   quiesce-agents   stop the schedules that could mutate the stack beside the
#                    controller under test: macOS org.nice-dns.health (the old
#                    30-minute run), org.nice-dns.bridge-eval,
#                    org.nice-dns.health-bridges and org.nice-dns.health-update
#                    (launchctl bootout; the plists stay); Linux
#                    nice-dns-health.timer, nice-dns-health-bridges.timer and
#                    nice-dns-health-update.timer (stopped; the update check
#                    writes the controller's update cache). The stack's own
#                    starter and the read-only debug monitor keep running.
#   resume-agents    start those schedules again (the inverse): macOS loads
#                    each agent whose plist is installed and that is not
#                    loaded; Linux starts each timer that is installed and
#                    not active. A tune cell that stops early calls it.
#   build-proxy      build --component's image on the target from the sibling
#                    checkout's `git archive` of --source-sha (sent inline) as
#                    nice-dns-candidate/<component>:<sha12> and tag it as the
#                    published docker.io/sureserver/<component>:latest the
#                    stack runs; prints the previous and the candidate image
#   recreate-proxy   recreate --component through the stack's own path (Linux
#                    its quadlet service; macOS the start-container agent,
#                    which rebuilds the whole stack) and wait for a new start
#   install-controller
#                    install health/nice-dns-health from this checkout's
#                    `git archive` of --source-sha, --mode shadow|active
#   fault-route      make one identity route (--route cloudflare-onion|
#                    cloudflare-exit|quad9-exit) of --component fail while
#                    every other route works: tor-haproxy puts its servers in
#                    maintenance, tor-socat SIGSTOPs its listener; a detached
#                    timer heals it after NICE_DNS_FREEZE_MAX_SECS
#                    With --component unbound --mode tls-name (BL-042) the
#                    running --route keeps its address and port but gets a
#                    wrong TLS name in Unbound (unbound-control forward_add
#                    +t ...#nd-wrong-name.invalid, which replaces the root
#                    forward in one step); --mode tls-control sets the
#                    route's own name the same way, the positive control. A
#                    detached timer reloads Unbound's config after
#                    NICE_DNS_FREEZE_MAX_SECS
#   heal-route       undo fault-route (--mode tls-name|tls-control:
#                    unbound-control reload, then the timer is stopped)
#   ui-source        put a clean clone of --source-sha (HEAD only, from a git
#                    bundle) at ~/.nice-dns-harness-ui/nice-dns, Linux only
#   ui-session       a real terminal on the target (ssh -tt), on the caller's
#                    own terminal, running one fixed command by --mode: ui
#                    (nice-dns ui), install (from ui-source's clone),
#                    uninstall, reinstall-none or reinstall-auto (the kept
#                    source, --ui none or auto). sudo asks its questions there.
#                    Exit: the command's own (2 also for a refusal here)
#   transport-report read-only (Sub-plan 4 Task 2.3, BL-042): the running
#                    route; cloudflare.com (signed), neverssl.com (unsigned)
#                    and dnssec-failed.org through the client resolver and at
#                    Unbound's own listener (rcode, ad or noad); whether TCP
#                    8953 listens in the Unbound container, its control
#                    interface, whether that is a Unix socket and answers
#   route-report     read-only (Sub-plan 5 Task 1.2): Unbound's route as the
#                    host holds it (the directory's mode, the include's
#                    marker and forwarder, desired.tsv), whether the
#                    container reads the host's include at /etc/unbound/route
#                    (desired.tsv is 0600, unreadable to Unbound's user), the
#                    running route read back over the control socket, the
#                    image's probe-route verdict, and one fresh name
#                    through Pi-hole. Run with the installed controller's
#                    own bundle (lib/recovery.sh).
#   route-apply      switch Unbound to --route (an identity route) with the
#                    installed bundle's apply_route, under the controller's
#                    state lock, at the next generation; prints its result
#   route-onion      Sub-plan 5 Task 1.4: leave a persisted cloudflare-onion
#                    include at the next generation, files only, under the
#                    controller's state lock (what the controller leaves once
#                    it has promoted the onion). The running Unbound is not
#                    reloaded: the include is what the next start reads, so a
#                    restart after it shows whether the start demotes the
#                    onion (lib/recovery.sh start_route)
#   arm-prepare      Sub-plan 5 Task 1.3 (DEC-012): the two arms of an
#                    interleaved comparison, as local image tags nd-arm-*.
#                    candidate: the images the stack runs now. baseline:
#                    Unbound and Pi-hole built from this checkout's `git
#                    archive` of --source-sha (b85bc9b; macOS with that
#                    commit's installer rewrites), the proxy --component
#                    pulled at --proxy-tag. macOS builds in a stack-down
#                    window (the builder wedges dnsnet otherwise), then
#                    restarts the runtime and the stack's agent.
#   arm-set          point the stack's image names at --mode baseline|
#                    candidate, restart the stack through its own path (Linux
#                    the pod service; macOS the start-container agent, after
#                    removing the three containers) and wait until Pi-hole
#                    answers; prints the resolver, the time from the restart
#                    command to the first answer (DEC-014: `first_answer`, up
#                    to 600 s) and the images that run, and fails unless
#                    they are the arm's
#   capture-dns      Sub-plan 5 Task 2.1: tcpdump on the default-route
#                    interface of each family (ports 53 and 853) while
#                    --count A and AAAA queries for fresh probe names go
#                    through the client resolver and the installed
#                    controller refreshes the bridge pool once; prints one
#                    row per packet (a name only when it is a probe name or
#                    the declared bootstrap name bridges.torproject.org)
#   fault-network    drop every outbound packet to a non-private address
#                    (Linux an nft table, macOS a pf anchor; the LAN stays),
#                    recording each DNS destination tried; a restore lifts it
#                    after NICE_DNS_FREEZE_MAX_SECS whatever happens here
#   heal-network     print the DNS destinations tried, lift the fault and
#                    cancel its restore
#   thaw-on-request  wait (up to NICE_DNS_FREEZE_MAX_SECS) until the image
#                    claims the controller's restart request, then SIGCONT
#                    the frozen tor of --component: its pending TERM ends it
#                    and the image respawns it (the in-image acknowledged
#                    restart); after the wait it thaws anyway and fails
#   wedge-runtime    macOS: start a container on the default network (the
#                    observed trigger of the dnsnet wedge); Linux: stop
#                    pi-hole.service (the stack's containers go missing)
#   heal-runtime     remove the macOS wedge container (Linux: nothing to undo)
#   bridges-refresh  run the installed controller's bridges-refresh now
#   install-agent    macOS: replace the LaunchAgent's root-owned
#                    /usr/local/sbin/start-container.sh with this checkout's
#                    `git archive` of --source-sha (sudo -n: the disposable
#                    Mac's sudo asks for no credential; nothing prompts). A cell
#                    installed from origin/main otherwise keeps its old agent.
#                    Its root helper start-container-root.sh too, then the
#                    helper's post (the pin the agent makes), so its host-side
#                    state applies at once (Sub-plan 5 Task 2.1)
#   set-tunables     --mode fast writes the installed controller's
#                    tunables.tsv (30 s startup allowance, grace and cooldown:
#                    the live gate's extra configurations, user decision
#                    2026-09-26); --mode default removes it (the real timers).
#                    The ladder hold keeps its real 660 s: a shorter one
#                    recreates the proxy mid-bootstrap (live, mint haproxy,
#                    run 20260927T082335Z-3babdc89: 70 s after the first)
#   hold-bridge-refresh
#                    stamp the controller's outage-refresh rate limit
#                    (bridges.last = now), so an outage in the next hour does
#                    not re-evaluate bridges (test-only: keeps the in-image
#                    restart path deterministic)
#   prune-generations
#                    macOS: delete the images of generations older than the
#                    newest one (whose pre- tags are its rollback), dangling
#                    images and the builder cache, so
#                    an install and a proxy build have room (BL-024); keeps
#                    vminit and everything a container uses. Linux: no-op
#   freeze-unbound   SIGSTOP the unbound process in its container, which keeps
#                    running with routes healthy; a detached timer thaws it
#                    after NICE_DNS_FREEZE_MAX_SECS whatever happens here
#   thaw-unbound     SIGCONT that process and cancel the timer
#   stop-proxy       stop --component's own unit (macOS: its container) while
#                    Pi-hole keeps running, as on 2026-10-29
#   freeze-service   SIGSTOP the DNS process of --component pi-hole|unbound
#                    (pihole-FTL, unbound) inside its container; a detached
#                    timer thaws it after NICE_DNS_FREEZE_MAX_SECS whatever
#                    happens here
#   thaw-service     SIGCONT that process and cancel the timer
#   pause-container  Linux: pause --component's container (podman pause); a
#                    detached timer unpauses it after NICE_DNS_FREEZE_MAX_SECS.
#                    macOS has no pause: refused
#   unpause-container
#                    Linux: unpause it (a running one is left alone) and
#                    cancel the timer
#   stop-container   stop --component (Linux: its unit; macOS: the container).
#                    No timer: start-container undoes it
#   start-container  start it again (Linux: its unit; macOS: `container start`,
#                    the same container with its environment)
#   crash-container  Linux: crash the proxy --component --times N (1..9),
#                    each ABRT --every S (20..300) seconds after the unit has
#                    restarted from the last one (NRestarts rose) and the
#                    container runs again. The signal goes to tini's children: tini as
#                    PID 1 neither blocks nor handles ABRT, so `podman kill
#                    --signal ABRT` is dropped by the kernel (mint
#                    2026-11-05). A detached sequence, which ends by itself
#                    after NICE_DNS_FREEZE_MAX_SECS; its record is
#                    ~/.nice-dns-crash.tsv
#   stop-crash       end that sequence now
#   crash-report     read-only: the sequence's record, the unit's NRestarts
#                    and each exit-to-restart delay since it started
#   fresh-name      read-only: one fresh name through the client resolver;
#                    after the identity, prints fresh_name, the name and the status
#   command          run the nice-dns command: --mode restart|reinstall|uninstall
#                    by its installed full path (reinstall --local: the branch
#                    may not be published), --mode install --cell PROXY/standard
#                    --source-sha SHA from this checkout's `git archive`, sent
#                    inline. macOS runs it in the user's GUI context (BL-052:
#                    an install from plain ssh leaves the runtime where the
#                    start agent cannot see it). --mode bridges-on|bridges-off
#                    runs `nice-dns bridges on|off`, --mode status runs
#                    `nice-dns status --tsv` (bridges-toggle plan, Task 2.1).
#                    --mode switch-proxy-haproxy|switch-proxy-socat|
#                    switch-pihole-standard|switch-pihole-hardened runs
#                    `nice-dns switch proxy|pihole <choice>`, --mode
#                    reinstall-cell --cell PROXY/PIHOLE runs `nice-dns
#                    reinstall --local PROXY --PIHOLE` (app-switches-autocheck
#                    plan, Task 3.1)
#   switch-report    read-only (app-switches-autocheck Task 3.1): whether a
#                    pi-hole-hardened checkout exists anywhere the old sibling
#                    lookup or a person would put one, whether the kept source
#                    carries pihole-hardened/base, and what the running
#                    Pi-hole is (hardened: /pihole in the container)
#   update-schedule  run the controller's update schedule once by hand, as its
#                    timer would (Linux: start nice-dns-health-update.service,
#                    a oneshot, so start waits for it; macOS: kickstart
#                    gui/<uid>/org.nice-dns.health-update, then wait up to
#                    120 s until the job is no longer running)
#   command-report   read-only: each container's start, the command and its
#                    kept source, the image names, quadlets, agents, units and
#                    root scripts, and whether each list could be read
#   proxy-supervisor-lines
#                    read-only: the running proxy's `tor-supervisor: spawned
#                    tor pid=N generation=N <how>` lines (<how>: `direct (no
#                    bridges)` or `with N bridge(s)`), at most the last 20,
#                    read from the container's own log and filtered in the
#                    same pipe on the target: no other log line is printed or
#                    kept, and nothing after the <how> words (bridge lines
#                    are secret). Then `supervisor_container <c> <generation>`:
#                    the container whose log that was, named as the
#                    controller's journal names it (`<c> restarted: <gen>`;
#                    Linux: Id StartedAt Status, macOS: name state started),
#                    or `changing` when it restarted while its log was read
#   cut-bridges      Linux only, test-only (BT-ON-FEW, BL-060): keep the first
#                    --keep N (1..9) bridges of ~/.config/nice-dns/bridges.env,
#                    renumbered, and the whole file as bridges.env.harness-cut
#                    beside it (refused when that copy exists or the file holds
#                    no more than N). Prints only the counts; the proxy reads
#                    the cut file at its next start
#   restore-bridges  put bridges.env.harness-cut back as bridges.env (prints
#                    the count, or `none` when no cut copy is kept)
#   mac-runtime-ssh  NOT USED since OD-8: on 2026-11-07 it broke the mac's
#                    vmnet (interface creation failed) until InternetSharing
#                    was restarted. target.sh reaches a gui/<uid> runtime
#                    through the gui session instead (ND_GUI).
#                    macOS only (OD-7, BL-052): move the container runtime
#                    into the ssh-visible launchd domain for an install over
#                    ssh: boot out every gui/<uid> com.apple.container.*
#                    service, then `container system start`. Quiesce the
#                    controller agents first; mac-runtime-gui undoes it
#   mac-runtime-gui  macOS only: put the runtime back in gui/<uid>:
#                    `container system stop`, kickstart of
#                    gui/<uid>/org.nice-dns.start-container, then wait (up to
#                    900 s) until `container ls` shows Pi-hole, Unbound and a
#                    proxy running and a fresh name answers
#   controller-report
#                    read-only: the controller's install receipt, tick lines,
#                    state and journals (active and shadow), the bridge set's
#                    hash (never its lines), the proxy generation, the HAProxy
#                    summary lines and one `observe`; redacted at the source
#
# Targets file: TSV data, never sourced; owned by the user, not a symlink and
# not group/world-writable. One row per target:
#   alias  platform(linux|macos)  ssh-alias  SHA256:<host key>  disposable  YYYY-MM-DD
# "disposable" is the explicit designation that the target may lose DNS
# during tests; the date records when it was designated.
#
# Guards, all enforced before any remote command is sent:
#   - ssh runs with BatchMode, StrictHostKeyChecking=yes and no forwarding;
#     the pinned SHA256 key must already be in known_hosts (no trust on first
#     use) and match the targets file.
#   - the ssh hostname must not be this machine (loopback, local names or
#     addresses); the remote machine id must differ from this machine's and
#     the remote platform must match the row.
#   - mutations require a snapshot of the same machine id in this run.
#   - state paths under $ARTIFACT_DIR must not be symlinks.
# No credentials live here: authentication is the user's ssh agent/config.
# ProxyCommand/ProxyJump from the user's own ssh config are inside that trust
# boundary and are not overridden; the remote machine-id check, not the
# ssh -G hostname, is the authoritative "not this machine" guard.
#
# Exit: 0 done; 1 the remote operation failed; 2 refused (nothing mutating sent);
#   3 collect wrote samples but at least one attempt failed (data, not an error).
# Portability: Bash 3.2, BSD/GNU userland; remote side is /bin/sh.

set -u
# State, receipts and payloads are owner-only even when run standalone
# (tests/run.sh sets the same umask for the harness).
umask 077

die() { printf 'target.sh: %s\n' "$*" >&2; exit 2; }

TAB="$(printf '\t')"
OPS='validate probe snapshot sever-upstream heal-upstream restore config health collect freeze-upstream thaw-upstream install-cell uninstall-cell quiesce-agents resume-agents build-proxy recreate-proxy install-controller fault-route heal-route controller-report thaw-on-request wedge-runtime heal-runtime bridges-refresh hold-bridge-refresh prune-generations install-agent set-tunables lifecycle-report watch-dns mark-state route-report route-apply route-onion arm-prepare arm-set capture-dns fault-network heal-network freeze-unbound thaw-unbound stop-proxy fresh-name command command-report freeze-service thaw-service pause-container unpause-container stop-container start-container crash-container stop-crash crash-report proxy-supervisor-lines mac-runtime-ssh mac-runtime-gui helper-report polkit-test-rule gui-report gui-session switch-report update-schedule cut-bridges restore-bridges transport-report ui-source ui-session'
FAULT_ROUTES='cloudflare-onion cloudflare-exit quad9-exit'
COMPONENTS='pi-hole unbound tor-haproxy tor-socat'
UPSTREAM_COMPONENTS='tor-haproxy tor-socat'
ND_CHECKOUT="$(cd "$(dirname "$0")/../.." && pwd -P)"

op="${1:-}"
[ $# -gt 0 ] && shift
case " $OPS " in *" $op "*) ;; *) die "unknown operation '$op' (allowed: $OPS)" ;; esac
alias_=''
if [ "$op" != validate ]; then
  alias_="${1:-}"
  [ $# -gt 0 ] && shift
  case "$alias_" in ''|-*) die "usage: target.sh $op ALIAS --targets FILE" ;; esac
fi
targets='' component='' c_workload='' c_count='' c_timeout=5000 c_pause=0 c_identity='' c_sleep='' has_sleep='' c_fa='' has_fa='' i_cell='' i_sha='' i_hsha='' i_route='' i_mode='' i_ptag='' i_times='' i_every='' i_keep=''
while [ $# -gt 0 ]; do
  case "$1" in
    --targets|--component|--workload|--count|--timeout-ms|--pause-ms|--identity|--after-sleep|--first-answer|--cell|--source-sha|--hardened-sha|--route|--mode|--proxy-tag|--times|--every|--keep)
      [ $# -ge 2 ] || die "option $1 needs a value"
      case "$1" in
        --targets) targets="$2" ;;
        --component) component="$2" ;;
        --workload) c_workload="$2" ;;
        --count) c_count="$2" ;;
        --timeout-ms) c_timeout="$2" ;;
        --pause-ms) c_pause="$2" ;;
        --identity) c_identity="$2" ;;
        --after-sleep) c_sleep="$2" has_sleep=1 ;;
        --first-answer) c_fa="$2" has_fa=1 ;;
        --cell) i_cell="$2" ;;
        --hardened-sha) i_hsha="$2" ;;
        --source-sha) i_sha="$2" ;;
        --route) i_route="$2" ;;
        --mode) i_mode="$2" ;;
        --proxy-tag) i_ptag="$2" ;;
        --times) i_times="$2" ;;
        --every) i_every="$2" ;;
        --keep) i_keep="$2" ;;
      esac
      shift 2 ;;
    *) die "unknown option '$1'" ;;
  esac
done
[ -n "$targets" ] || die "missing --targets FILE"
if [ "$op" = capture-dns ]; then
  [ -z "$c_workload$c_identity$has_sleep$has_fa" ] || die "--workload/--identity/--after-sleep/--first-answer are only valid for collect"
  [[ "$c_count" =~ ^[1-9][0-9]?$ ]] || die "capture-dns needs --count 1..99"
elif [ "$op" != collect ] && [ -n "$c_workload$c_count$c_identity$has_sleep$has_fa" ]; then
  die "--workload/--count/--identity/--after-sleep/--first-answer are only valid for collect"
fi
if [ -n "$has_sleep" ]; then
  [[ "$c_sleep" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$c_sleep" -ge 30 ] && [ "$c_sleep" -le 600 ] || die "--after-sleep must be 30..600 (seconds)"
fi
if [ -n "$has_fa" ]; then
  # BL-025: the wake class's first answer, so only after a sleep.
  [ -n "$has_sleep" ] || die "--first-answer needs --after-sleep"
  [[ "$c_fa" =~ ^[1-9][0-9]{1,2}$ ]] && [ "$c_fa" -ge 30 ] && [ "$c_fa" -le 600 ] || die "--first-answer must be 30..600 (seconds)"
fi
case "$op" in install-cell|uninstall-cell) ;; command) [ -z "$i_hsha" ] || die "--hardened-sha is not valid for command" ;; *) [ -z "$i_cell$i_hsha" ] || die "--cell/--hardened-sha are only valid for install-cell, uninstall-cell and command" ;; esac
case "$op" in install-cell|uninstall-cell|build-proxy|install-controller|install-agent|arm-prepare|command|ui-source) ;; *) [ -z "$i_sha" ] || die "--source-sha is only valid for install-cell, uninstall-cell, build-proxy, install-controller, install-agent, arm-prepare, command and ui-source" ;; esac
case "$op" in fault-route|heal-route|route-apply) ;; *) [ -z "$i_route" ] || die "--route is only valid for fault-route, heal-route and route-apply" ;; esac
case "$op" in install-controller|set-tunables|arm-set|command|polkit-test-rule|gui-session|ui-session|fault-route|heal-route) ;; *) [ -z "$i_mode" ] || die "--mode is only valid for install-controller, set-tunables, arm-set, command, polkit-test-rule, gui-session, ui-session, fault-route and heal-route" ;; esac
if [ "$op" = fault-route ] || [ "$op" = heal-route ]; then case "$i_mode" in ''|tls-name|tls-control) ;; *) die "$op takes only --mode tls-name|tls-control" ;; esac; fi
if [ "$op" = polkit-test-rule ]; then case "$i_mode" in add|remove) ;; *) die "polkit-test-rule needs --mode add|remove" ;; esac; fi
if [ "$op" = gui-session ]; then case "$i_mode" in screenshot|screenshot-settings|restart|update-check|bridges-off|bridges-on|proxy-haproxy|proxy-socat|open|launch|running) ;; *) die "gui-session needs --mode screenshot|screenshot-settings|restart|update-check|bridges-off|bridges-on|proxy-haproxy|proxy-socat|open|launch|running" ;; esac; fi
if [ "$op" = ui-session ]; then
  # shellcheck disable=SC2016 # $HOME expands on the target
  case "$i_mode" in
    ui) UI_CMD='"$HOME/.local/bin/nice-dns" ui' ;;
    install) UI_CMD='bash "$HOME/.nice-dns-harness-ui/nice-dns/nice-dns" install' ;;
    uninstall) UI_CMD='"$HOME/.local/bin/nice-dns" uninstall' ;;
    reinstall-none|reinstall-auto) UI_CMD='"$HOME/.local/bin/nice-dns" reinstall --local --ui '"${i_mode#reinstall-}" ;;
    *) die "ui-session needs --mode ui|install|uninstall|reinstall-none|reinstall-auto" ;;
  esac
fi
if [ "$op" = ui-source ]; then
  [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] && [ "$(git -C "$ND_CHECKOUT" rev-parse HEAD)" = "$i_sha" ] || die "ui-source needs --source-sha to be HEAD"
fi
case "$op" in arm-prepare) [[ "$i_ptag" =~ ^v[0-9]+(\.[0-9]+)*$ ]] || die "arm-prepare needs --proxy-tag vN[.N]" ;; *) [ -z "$i_ptag" ] || die "--proxy-tag is only valid for arm-prepare" ;; esac
if [ "$op" = arm-set ]; then case "$i_mode" in baseline|candidate) ;; *) die "arm-set needs --mode baseline|candidate" ;; esac; fi
if [ "$op" = arm-prepare ]; then
  [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] || die "arm-prepare needs --source-sha <40-hex commit>"
  [ "$(git -C "$ND_CHECKOUT" cat-file -t "$i_sha" 2>/dev/null)" = commit ] || die "--source-sha $i_sha is not a commit in $ND_CHECKOUT"
fi
if [ "$op" = crash-container ]; then
  [[ "$i_times" =~ ^[1-9]$ ]] || die "crash-container needs --times 1..9"
  [[ "$i_every" =~ ^[0-9]{2,3}$ ]] && [ "$i_every" -ge 20 ] && [ "$i_every" -le 300 ] || die "crash-container needs --every 20..300 (seconds)"
else
  [ -z "$i_times$i_every" ] || die "--times/--every are only valid for crash-container"
fi
if [ "$op" = cut-bridges ]; then
  [[ "$i_keep" =~ ^[1-9]$ ]] || die "cut-bridges needs --keep 1..9"
else
  [ -z "$i_keep" ] || die "--keep is only valid for cut-bridges"
fi
if [ "$op" = set-tunables ]; then case "$i_mode" in fast|default) ;; *) die "set-tunables needs --mode fast|default" ;; esac; fi
if [ "$op" = command ]; then
  case "$i_mode" in
    install|install-git)
      case "$i_cell" in haproxy/standard|socat/standard) ;; *) die "command --mode $i_mode needs --cell haproxy|socat/standard" ;; esac
      [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] || die "command --mode $i_mode needs --source-sha <40-hex commit>"
      [ "$(git -C "$ND_CHECKOUT" cat-file -t "$i_sha" 2>/dev/null)" = commit ] || die "--source-sha $i_sha is not a commit in $ND_CHECKOUT"
      # install-git (Sub-plan 6 Task 2.3) sends a git bundle of HEAD, so the
      # install records a clean commit: only HEAD can be bundled this way.
      [ "$i_mode" = install ] || [ "$(git -C "$ND_CHECKOUT" rev-parse HEAD)" = "$i_sha" ] || die "command --mode install-git needs --source-sha to be HEAD" ;;
    restart|reinstall|uninstall|reinstall-helper|uninstall-helper|bridges-on|bridges-off|status|switch-proxy-haproxy|switch-proxy-socat|switch-pihole-standard|switch-pihole-hardened) [ -z "$i_cell$i_sha" ] || die "--cell/--source-sha are only for command --mode install" ;;
    reinstall-cell)
      case "$i_cell" in haproxy/standard|haproxy/hardened|socat/standard|socat/hardened) ;; *) die "command --mode reinstall-cell needs --cell haproxy|socat/standard|hardened" ;; esac
      [ -z "$i_sha" ] || die "--source-sha is not valid for command --mode reinstall-cell" ;;
    *) die "command needs --mode install|install-git|restart|reinstall|reinstall-cell|uninstall|reinstall-helper|uninstall-helper|bridges-on|bridges-off|status|switch-proxy-haproxy|switch-proxy-socat|switch-pihole-standard|switch-pihole-hardened" ;;
  esac
fi

# ─── targets file (data only) ────────────────────────────────────────────────

file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
file_uid() { stat -c %u "$1" 2>/dev/null || stat -f %u "$1"; }

RE_ALIAS='^[a-z0-9][a-z0-9-]{0,31}$'
RE_SSH='^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$'
RE_KEY='^SHA256:[A-Za-z0-9+/]{43}$'
RE_DATE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'

T_PLATFORM='' T_SSH='' T_KEY='' T_DATE=''
load_targets() {
  local f="$1" ln=0 a p s k d dt extra seen='|' mode found=no
  [ -L "$f" ] && die "targets file $f is a symlink; refusing"
  [ -f "$f" ] || die "targets file $f not found"
  [ "$(file_uid "$f")" = "$(id -u)" ] || die "targets file $f is not owned by $(id -un)"
  mode="$(file_mode "$f")"
  case "$mode" in *[2367][0-7]|*[2367]) die "targets file $f is group- or world-writable (mode $mode)" ;; esac
  while IFS="$TAB" read -r a p s k d dt extra || [ -n "${a:-}" ]; do
    ln=$((ln + 1))
    case "$a" in ''|'#'*) continue ;; esac
    [ -z "${extra:-}" ] || die "targets file $f:$ln: more than 6 columns"
    [ -n "${dt:-}" ] || die "targets file $f:$ln: expected 6 tab-separated columns (alias platform ssh host_key designation designated_on)"
    [[ "$a" =~ $RE_ALIAS ]] || die "targets file $f:$ln: bad alias"
    case "$p" in linux|macos) ;; *) die "targets file $f:$ln: platform must be linux or macos" ;; esac
    [[ "$s" =~ $RE_SSH ]] || die "targets file $f:$ln: ssh alias has unexpected characters"
    [[ "$k" =~ $RE_KEY ]] || die "targets file $f:$ln: host key must be a SHA256 fingerprint"
    [ "$d" = disposable ] || die "targets file $f:$ln: designation must be the literal 'disposable'"
    [[ "$dt" =~ $RE_DATE ]] || die "targets file $f:$ln: designated_on must be YYYY-MM-DD"
    case "$seen" in *"|$a|"*) die "targets file $f:$ln: duplicate alias '$a'" ;; esac
    seen="$seen$a|"
    if [ "$op" = validate ]; then
      printf '%s\t%s\t%s\t%s\n' "$a" "$p" "$s" "$dt"
    elif [ "$a" = "$alias_" ]; then
      T_PLATFORM="$p" T_SSH="$s" T_KEY="$k" T_DATE="$dt" found=yes
    fi
  done <"$f"
  if [ "$op" != validate ] && [ "$found" != yes ]; then
    die "unknown alias '$alias_' (not in targets file $f)"
  fi
  return 0
}

load_targets "$targets"
[ "$op" = validate ] && exit 0
case "$op" in
  mac-runtime-ssh|mac-runtime-gui)
    [ "$T_PLATFORM" = macos ] || die "$op is macOS only (the container runtime's launchd domain, BL-052); $alias_ is $T_PLATFORM" ;;
esac
# OD-8: moving the runtime broke the mac's vmnet (2026-11-07); refused unless
# asked for by name.
[ "$op" != mac-runtime-ssh ] || [ "${NICE_DNS_ALLOW_RUNTIME_MOVE:-}" = yes ] \
  || die "mac-runtime-ssh is retired (OD-8): moving the container runtime broke the mac's vmnet on 2026-11-07; set NICE_DNS_ALLOW_RUNTIME_MOVE=yes to run it anyway"

case "$op" in
  fault-route|heal-route)
    # BL-042: a TLS-name fault is Unbound's; a route fault is the proxy's.
    if [ "$i_mode" = tls-name ] || [ "$i_mode" = tls-control ]; then
      [ "$component" = unbound ] || die "$op --mode $i_mode needs --component unbound"
    else
      case " $UPSTREAM_COMPONENTS " in
        *" $component "*) [ -n "$component" ] || die "--component is required" ;;
        *) die "component '$component' is not an upstream component (allowed: $UPSTREAM_COMPONENTS)" ;;
      esac
    fi ;;
  sever-upstream|heal-upstream|freeze-upstream|thaw-upstream|build-proxy|recreate-proxy|thaw-on-request|arm-prepare|arm-set|stop-proxy)
    case " $UPSTREAM_COMPONENTS " in
      *" $component "*) [ -n "$component" ] || die "--component is required" ;;
      *) die "component '$component' is not an upstream component (allowed: $UPSTREAM_COMPONENTS)" ;;
    esac ;;
  freeze-service|thaw-service)
    case "$component" in pi-hole|unbound) ;; *) die "$op needs --component pi-hole|unbound" ;; esac ;;
  pause-container|unpause-container|stop-container|start-container)
    case " $COMPONENTS " in
      *" $component "*) [ -n "$component" ] || die "--component is required" ;;
      *) die "component '$component' is not a stack component (allowed: $COMPONENTS)" ;;
    esac ;;
  crash-container)
    case " $UPSTREAM_COMPONENTS " in
      *" $component "*) [ -n "$component" ] || die "--component is required" ;;
      *) die "crash-container crashes the proxy only (allowed: $UPSTREAM_COMPONENTS)" ;;
    esac ;;
  *) [ -z "$component" ] || die "--component is only valid for sever/heal/freeze/thaw-upstream, build/recreate-proxy, fault/heal-route, thaw-on-request, arm-prepare/arm-set, stop-proxy, freeze/thaw-service, pause/unpause/stop/start-container and crash-container" ;;
esac
case "$op" in
  fault-route|heal-route|route-apply)
    # The identity routes only: `compat` is never selected (DEC-005).
    case " $FAULT_ROUTES " in
      *" $i_route "*) [ -n "$i_route" ] || die "--route is required" ;;
      *) die "route '$i_route' is not an identity route (allowed: $FAULT_ROUTES)" ;;
    esac ;;
  build-proxy)
    [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] || die "build-proxy needs --source-sha <40-hex commit of the $component sibling>"
    PSIB="$(cd "$ND_CHECKOUT/.." && pwd -P)/$component"
    [ "$(git -C "$PSIB" cat-file -t "$i_sha" 2>/dev/null)" = commit ] || die "--source-sha $i_sha is not a commit in $PSIB" ;;
  install-controller|install-agent)
    [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] || die "$op needs --source-sha <40-hex nice-dns commit>"
    [ "$(git -C "$ND_CHECKOUT" cat-file -t "$i_sha" 2>/dev/null)" = commit ] || die "--source-sha $i_sha is not a commit in $ND_CHECKOUT"
    [ "$op" = install-agent ] || case "$i_mode" in shadow|active) ;; *) die "install-controller needs --mode shadow|active" ;; esac ;;
esac

# collect parameters travel as NAME=value words in the ssh command, so every
# value is checked against a narrow character set here, before connecting.
RE_WORD='^[a-z0-9][a-z0-9-]{0,31}$'
RE_IDVAL='^[A-Za-z0-9._:@,/+=-]{1,512}$'
RE_RUNID='^[A-Za-z0-9._-]{1,64}$'
freeze_max="${NICE_DNS_FREEZE_MAX_SECS:-900}"
case "$freeze_max" in ''|*[!0-9]*) die "NICE_DNS_FREEZE_MAX_SECS must be an integer" ;; esac
[ "$freeze_max" -ge 60 ] && [ "$freeze_max" -le 1800 ] || die "NICE_DNS_FREEZE_MAX_SECS must be 60..1800"
INSTALL_ENV=''
watch_secs="${NICE_DNS_WATCH_SECS:-1800}"
# Outer limits of the calls with no bound of their own on the target (BL-060):
# an install or uninstall cell, the installed command, and the image builds
# and pulls of build-proxy and arm-prepare. Each op checks only its own.
case "$op" in
  install-cell|uninstall-cell) op_limit_var=NICE_DNS_INSTALL_CELL_MAX op_limit="${NICE_DNS_INSTALL_CELL_MAX:-1800}" ;;
  command) op_limit_var=NICE_DNS_COMMAND_MAX op_limit="${NICE_DNS_COMMAND_MAX:-900}" ;;
  build-proxy|arm-prepare) op_limit_var=NICE_DNS_BUILD_MAX op_limit="${NICE_DNS_BUILD_MAX:-3600}" ;;
  # The read-only reports and the route faults (Stage 2 gate, I5): a wedged
  # podman exec or unbound-control cannot hold the run.
  config|health|controller-report|lifecycle-report|route-report|command-report|fresh-name|crash-report|proxy-supervisor-lines|helper-report|gui-report|switch-report|transport-report|fault-route|heal-route)
    op_limit_var=NICE_DNS_REPORT_MAX op_limit="${NICE_DNS_REPORT_MAX:-300}" ;;
  *) op_limit_var='' op_limit='' ;;
esac
if [ -n "$op_limit_var" ]; then
  case "$op_limit" in ''|*[!0-9]*) die "$op_limit_var must be an integer (seconds)" ;; esac
  [ "$op_limit" -ge 1 ] && [ "$op_limit" -le 7200 ] || die "$op_limit_var must be 1..7200 (seconds)"
  command -v timeout >/dev/null 2>&1 || die "$op needs timeout(1) on this machine for its outer limit ($op_limit_var)"
fi
# How long a wake waits for a default route, and again after bringing the
# Wi-Fi back (BL-026).
wake_route="${NICE_DNS_WAKE_ROUTE_S:-60}"
case "$wake_route" in ''|*[!0-9]*) die "NICE_DNS_WAKE_ROUTE_S must be an integer (seconds)" ;; esac
[ "$wake_route" -ge 1 ] && [ "$wake_route" -le 600 ] || die "NICE_DNS_WAKE_ROUTE_S must be 1..600 (seconds)"
case "$watch_secs" in ''|*[!0-9]*) die "NICE_DNS_WATCH_SECS must be an integer" ;; esac
[ "$watch_secs" -ge 10 ] && [ "$watch_secs" -le 3600 ] || die "NICE_DNS_WATCH_SECS must be 10..3600"
if [ "$op" = mark-state ]; then
  [[ "${RUN_ID:-}" =~ $RE_RUNID ]] || die "mark-state needs RUN_ID (the run's id) in the environment"
fi
if [ "$op" = install-cell ] || [ "$op" = uninstall-cell ]; then
  case "$i_cell" in haproxy/standard|haproxy/hardened|socat/standard|socat/hardened) ;;
    *) die "$op needs --cell haproxy|socat/standard|hardened" ;; esac
  [[ "$i_sha" =~ ^[0-9a-f]{40}$ ]] || die "$op needs --source-sha <40-hex commit>"
  [ "$(git -C "$ND_CHECKOUT" cat-file -t "$i_sha" 2>/dev/null)" = commit ] || die "--source-sha $i_sha is not a commit in $ND_CHECKOUT"
  INSTALL_ENV="NICE_DNS_ACTION=${op%-cell} NICE_DNS_PROXY=${i_cell%/*} NICE_DNS_PIHOLE=${i_cell#*/} NICE_DNS_SOURCE_SHA=$i_sha"
  HSIB="$(cd "$ND_CHECKOUT/.." && pwd -P)/pi-hole-hardened"
  if [ "${i_cell#*/}" = hardened ]; then
    [[ "$i_hsha" =~ ^[0-9a-f]{40}$ ]] || die "a hardened cell needs --hardened-sha <40-hex pi-hole-hardened commit>"
    [ "$(git -C "$HSIB" rev-parse HEAD 2>/dev/null)" = "$i_hsha" ] \
      || die "--hardened-sha $i_hsha is not the HEAD of $HSIB"
    INSTALL_ENV="$INSTALL_ENV NICE_DNS_HARDENED_SHA=$i_hsha"
  else
    [ -z "$i_hsha" ] || die "--hardened-sha is only for hardened cells"
  fi
fi
ID_ENV=''
if [ "$op" = collect ]; then
  [[ "$c_workload" =~ $RE_WORD ]] || die "collect needs --workload NAME (lowercase word)"
  [[ "$c_count" =~ ^[1-9][0-9]{0,4}$ ]] || die "collect needs --count 1..99999"
  [[ "$c_timeout" =~ ^[1-9][0-9]{3,5}$ ]] || die "--timeout-ms must be 1000..999999"
  [[ "$c_pause" =~ ^[0-9]{1,6}$ ]] || die "--pause-ms must be 0..999999"
  [[ "${RUN_ID:-}" =~ $RE_RUNID ]] || die "collect needs RUN_ID (the run's id) in the environment"
  [ -n "$c_identity" ] && [ -f "$c_identity" ] && [ ! -L "$c_identity" ] || die "collect needs --identity FILE (a regular file)"
  for k in target_id platform proxy pihole source_rev images; do
    v="$(awk -F '\t' -v k="$k" '$1 == k { print $2; n++ } END { if (n != 1) exit 1 }' "$c_identity")" \
      || die "identity file needs exactly one '$k' row"
    [[ "$v" =~ $RE_IDVAL ]] || die "identity value for '$k' has unexpected characters"
    ID_ENV="$ID_ENV NICE_DNS_ID_$(printf '%s' "$k" | tr '[:lower:]' '[:upper:]')=$v"
    case "$k" in
      target_id) [ "$v" = "$alias_" ] || die "identity target_id '$v' is not the alias '$alias_'" ;;
      platform) [ "$v" = "$T_PLATFORM" ] || die "identity platform '$v' is not the target's '$T_PLATFORM'" ;;
    esac
  done
fi

# ─── this machine ────────────────────────────────────────────────────────────

local_machine_id() {
  if [ -r /etc/machine-id ]; then cat /etc/machine-id
  else ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | awk -F'"' '/IOPlatformUUID/ { print $4 }'
  fi
}

local_addresses() {
  printf '127.0.0.1\n::1\nlocalhost\n0.0.0.0\n'
  hostname 2>/dev/null
  hostname -s 2>/dev/null
  hostname -f 2>/dev/null
  if command -v ip >/dev/null 2>&1; then
    ip -o addr show 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }'
  else
    ifconfig 2>/dev/null | awk '$1 == "inet" || $1 == "inet6" { sub(/%.*/, "", $2); print $2 }'
  fi
}

# ─── ssh ─────────────────────────────────────────────────────────────────────

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no
  -o ForwardAgent=no -o ForwardX11=no -o ClearAllForwardings=yes
  -o PermitLocalCommand=no -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=15
  -o ServerAliveInterval=30 -o ServerAliveCountMax=6)

preconnect_guards() {
  local cfg host port name kh files f fps='' line
  cfg="$(ssh -G "$T_SSH" 2>/dev/null)" || die "ssh -G $T_SSH failed"
  host="$(printf '%s\n' "$cfg" | awk '$1 == "hostname" { print $2; exit }')"
  port="$(printf '%s\n' "$cfg" | awk '$1 == "port" { print $2; exit }')"
  files="$(printf '%s\n' "$cfg" | awk '$1 == "userknownhostsfile" { for (i = 2; i <= NF; i++) print $i }')"
  [ -n "$host" ] || die "ssh -G $T_SSH gave no hostname"
  if local_addresses | grep -Fxq -- "$host"; then
    die "ssh target $T_SSH resolves to this machine ($host); the developer/production DNS host is never a test target"
  fi
  if [ -z "$port" ] || [ "$port" = 22 ]; then name="$host"; else name="[$host]:$port"; fi
  for kh in "" $files; do
    case "$kh" in \~/*) kh="$HOME/${kh#\~/}" ;; esac
    if [ -z "$kh" ]; then
      line="$(ssh-keygen -F "$name" -l 2>/dev/null)" || continue
    else
      [ -f "$kh" ] || continue
      line="$(ssh-keygen -F "$name" -l -f "$kh" 2>/dev/null)" || continue
    fi
    # "NAME TYPE SHA256:..." per key; take the fingerprint field, not a column.
    fps="$fps$(printf '%s\n' "$line" | awk '!/^#/ { for (i = 1; i <= NF; i++) if ($i ~ /^SHA256:/) print $i }')
"
  done
  [ -n "$(printf '%s' "$fps" | tr -d '\n')" ] \
    || die "host key for $name is not in known_hosts; verify it out of band and add it (no trust on first use)"
  printf '%s' "$fps" | grep -Fxq -- "$T_KEY" \
    || die "host key mismatch for $name: known_hosts has $(printf '%s' "$fps" | tr '\n' ' '), targets file pins $T_KEY"
}

# remote_run <env-prefix> : sends the op's constant script to /bin/sh -s
# (collect first prepends the bundle: collect.sh and its two manifests, copied
# verbatim from this checkout into a remote temporary directory).
# The whole payload is built and checked before ssh starts, so a bundle that
# fails is never half-sent (a pipeline would report only ssh's status). Not
# `set -o pipefail` file-wide: guards such as `local_addresses | grep -Fxq`
# must not turn a SIGPIPE'd producer into a false negative.
remote_run() {
  local payload rc
  payload="$(mktemp "${TMPDIR:-/tmp}/nice-dns-payload.XXXXXX")" || return 1
  if ! build_payload >"$payload"; then
    rm -f "$payload"
    printf 'target.sh: could not build the remote payload; nothing was sent\n' >&2
    return 2
  fi
  if [ -n "${RR_LIMIT:-}" ]; then
    # The outer limit (BL-060): a remote call that never returns ends here.
    # Only the ssh client is stopped; what it started on the target may run on.
    # shellcheck disable=SC2029 # $1 is checked NAME=value words, meant to expand here
    timeout -k 10 "$RR_LIMIT" ssh "${SSH_OPTS[@]}" "$T_SSH" "$1 /bin/sh -s" <"$payload"
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      printf 'target.sh: timeout: %s on %s did not return within %ss (its outer limit); the call failed\n' "$op" "$alias_" "$RR_LIMIT" >&2
    fi
  else
    # shellcheck disable=SC2029 # $1 is checked NAME=value words, meant to expand here
    ssh "${SSH_OPTS[@]}" "$T_SSH" "$1 /bin/sh -s" <"$payload"
    rc=$?
  fi
  rm -f "$payload"
  return "$rc"
}

build_payload() {
  if [ "$op" = collect ]; then remote_bundle || return 1; fi
  case "$op" in install-cell|uninstall-cell|install-controller|install-agent|arm-prepare) source_bundle || return 1 ;; esac
  if [ "$op" = command ] && [ -n "$i_sha" ]; then
    if [ "$i_mode" = install-git ]; then git_bundle || return 1; else source_bundle || return 1; fi
  fi
  if [ "$op" = ui-source ]; then git_bundle || return 1; fi
  if [ "$op" = build-proxy ]; then proxy_bundle || return 1; fi
  case "$op" in install-cell|uninstall-cell) [ -z "$i_hsha" ] || hardened_bundle || return 1 ;; esac
  remote_script
}

BUNDLE_EOF=__NICE_DNS_BUNDLE_EOF__
remote_bundle() {
  local f
  # shellcheck disable=SC2016 # remote shell text, expanded on the target
  printf '%s\n' 'ND_BUNDLE=$(mktemp -d "${TMPDIR:-/tmp}/nice-dns-collect.XXXXXX") || exit 1' \
    'trap '"'"'rm -rf "$ND_BUNDLE"'"'"' EXIT' \
    'mkdir -p "$ND_BUNDLE/tests/live" "$ND_BUNDLE/tests/manifests" || exit 1'
  for f in tests/live/collect.sh tests/manifests/workloads.tsv tests/manifests/matrix.tsv; do
    [ -f "$ND_CHECKOUT/$f" ] || { printf 'target.sh: bundle file %s missing\n' "$f" >&2; return 1; }
    if grep -q "$BUNDLE_EOF" "$ND_CHECKOUT/$f"; then printf 'target.sh: %s contains the bundle delimiter\n' "$f" >&2; return 1; fi
    printf "cat >\"\$ND_BUNDLE/%s\" <<'%s'\n" "$f" "$BUNDLE_EOF"
    cat "$ND_CHECKOUT/$f"
    printf '%s\n' "$BUNDLE_EOF"
  done
}

source_bundle() {
  # nice-dns at the pinned commit, base64 tar.gz, decoded into ND_SOURCE_TGZ.
  # shellcheck disable=SC2016 # remote shell text, expanded on the target
  printf '%s\n' 'ND_SOURCE_TGZ=$(mktemp "${TMPDIR:-/tmp}/nice-dns-source.XXXXXX") || exit 1' \
    "{ base64 -d 2>/dev/null || base64 -D; } >\"\$ND_SOURCE_TGZ\" <<'$BUNDLE_EOF'"
  ( set -o pipefail; git -C "$ND_CHECKOUT" archive --format=tar "$i_sha" | gzip -9 | base64 ) || return 1
  printf '%s\n' "$BUNDLE_EOF"
}

git_bundle() {
  # nice-dns as a git bundle of HEAD (the commit, its history), base64, into
  # ND_GIT_BUNDLE: a clone of it is a clean checkout of that commit.
  local b
  b="$(mktemp "${TMPDIR:-/tmp}/nice-dns-bundle.XXXXXX")" || return 1
  git -C "$ND_CHECKOUT" bundle create "$b" HEAD >/dev/null || { rm -f "$b"; printf 'target.sh: git bundle of HEAD failed\n' >&2; return 1; }
  # shellcheck disable=SC2016 # remote shell text, expanded on the target
  printf '%s\n' 'ND_GIT_BUNDLE=$(mktemp "${TMPDIR:-/tmp}/nice-dns-bundle.XXXXXX") || exit 1' \
    "{ base64 -d 2>/dev/null || base64 -D; } >\"\$ND_GIT_BUNDLE\" <<'$BUNDLE_EOF'"
  base64 <"$b" || { rm -f "$b"; return 1; }
  rm -f "$b"
  printf '%s\n' "$BUNDLE_EOF"
}

proxy_bundle() {
  # The proxy sibling at the pinned commit (tracked files only: never the
  # untracked local bridge-eval binary), base64 tar.gz, into ND_PROXY_TGZ.
  # shellcheck disable=SC2016 # remote shell text, expanded on the target
  printf '%s\n' 'ND_PROXY_TGZ=$(mktemp "${TMPDIR:-/tmp}/nice-dns-proxy.XXXXXX") || exit 1' \
    "{ base64 -d 2>/dev/null || base64 -D; } >\"\$ND_PROXY_TGZ\" <<'$BUNDLE_EOF'"
  ( set -o pipefail; git -C "$PSIB" archive --format=tar "$i_sha" | gzip -9 | base64 ) || return 1
  printf '%s\n' "$BUNDLE_EOF"
}

hardened_bundle() {
  # The pi-hole-hardened tree at the pinned commit, base64 tar.gz, decoded
  # into ND_HARDENED_TGZ on the target.
  # shellcheck disable=SC2016 # remote shell text, expanded on the target
  printf '%s\n' 'ND_HARDENED_TGZ=$(mktemp "${TMPDIR:-/tmp}/nice-dns-hardened.XXXXXX") || exit 1' \
    "{ base64 -d 2>/dev/null || base64 -D; } >\"\$ND_HARDENED_TGZ\" <<'$BUNDLE_EOF'"
  ( set -o pipefail; git -C "$HSIB" archive --format=tar "$i_hsha" | gzip -9 | base64 ) || return 1
  printf '%s\n' "$BUNDLE_EOF"
}

remote_script() {
  cat <<'SH'
set -u
if [ "$(uname -s)" = Darwin ]; then
  plat=macos
  mid=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/ { print $4 }')
  C=$(command -v container || ls /opt/homebrew/bin/container /usr/local/bin/container 2>/dev/null | head -1)
  # OD-8 (BL-052): with the runtime in launchd gui/<uid>, `container system
  # status` over ssh says it is not registered (and the installer's datapath
  # check fails on that), though `container ls` still reaches it. Then every
  # container call (the health tool's too, through CONTAINER_BIN) and the
  # installer run inside the gui session, where the start agent runs them;
  # the runtime is never moved (moving it broke vmnet on 2026-11-07).
  ND_GUI=no
  if [ -n "$C" ] && ! "$C" system status </dev/null >/dev/null 2>&1 &&
    sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" "$C" system status </dev/null >/dev/null 2>&1; then
    g="$HOME/.nice-dns-harness-ctl"
    # Written by rename: a watchdog may run the shim while another op writes it.
    # shellcheck disable=SC2016 # $HOME, $PATH and $@ expand when the shim runs
    printf '#!/bin/sh\nexec sudo -n launchctl asuser %s sudo -n -u %s env HOME="$HOME" PATH="$PATH" "%s" "$@"\n' \
      "$(id -u)" "$(id -un)" "$C" >"$g.$$" && chmod 700 "$g.$$" && mv -f "$g.$$" "$g" &&
      C="$g" && ND_GUI=yes && CONTAINER_BIN="$g" && export CONTAINER_BIN
    rm -f "$g.$$"
  fi
  RESOLVER='172.31.240.250#53'
  HEALTH_LOG="$HOME/Library/Logs/nice-dns-health/health.log"
else
  plat=linux
  mid=$(cat /etc/machine-id 2>/dev/null)
  C=podman
  RESOLVER='127.0.0.1#53'
  HEALTH_LOG="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/health.log"
  # systemctl --user over ssh has no session bus address otherwise.
  XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"; export XDG_RUNTIME_DIR
fi
ctl() { "$C" "$@"; }
# gui_run <cmd...>: cmd inside the mac's gui session when ND_GUI is yes (OD-8).
gui_run() {
  if [ "${ND_GUI:-no}" = yes ]; then
    sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" env HOME="$HOME" PATH="$PATH" "$@"
  else
    "$@"
  fi
}
# exec never reads this script's stdin (the script itself arrives on it).
ctl_exec() { "$C" exec "$@" </dev/null; }
sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
containers() {
  # name <TAB> state <TAB> address (or -)
  if [ "$plat" = macos ]; then
    ctl list --all | awk 'NR > 1 { ip = "-"; for (i = 6; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\//) ip = $i; printf "%s\t%s\t%s\n", $1, $5, ip }'
  else
    for n in $(ctl ps -a --format '{{.Names}}'); do
      ctl inspect "$n" --format '{{.Name}}	{{.State.Status}}	{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null |
        awk -F '\t' '{ printf "%s\t%s\t%s\n", $1, $2, ($3 == "" ? "-" : $3) }'
    done
  fi
}
running() { containers | awk -F '\t' -v c="$1" '$1 == c && $2 == "running" { f = 1 } END { exit !f }'; }
identity() {
  printf 'machine_id\t%s\nhostname\t%s\nplatform\t%s\n' "$mid" "$(hostname)" "$plat"
  if [ "$plat" = macos ]; then
    printf 'os\tmacOS %s\nruntime\t%s\n' "$(sw_vers -productVersion)" "$(ctl --version 2>&1 | head -1)"
  else
    printf 'os\t%s\nruntime\t%s\n' "$(. /etc/os-release && echo "$PRETTY_NAME")" "$(podman --version)"
  fi
}
dns_owner() {
  if [ "$plat" = macos ]; then
    # Enabled services only, as mac/start-container-root.sh services(): a
    # disabled one is never nice-dns's and may carry its own DNS (round-2
    # review, 2026-09-28).
    networksetup -listallnetworkservices | tail -n +2 | { grep -v '^\*' || true; } | while IFS= read -r svc; do
      printf '%s\t%s\n' "$svc" "$(networksetup -getdnsservers "$svc" | tr '\n' ' ')"
    done
    printf 'section\tagents\n'
    launchctl list | awk '/nice-dns/'
  else
    printf 'resolv.conf\t%s\n' "$(readlink -f /etc/resolv.conf)"
    grep '^nameserver' /etc/resolv.conf
    printf 'systemd-resolved\t%s\n' "$(systemctl is-active systemd-resolved 2>&1)"
    printf 'section\tunits\n'
    systemctl --user list-units --plain --no-legend --all 'pi-hole*' 'unbound*' 'tor-*' 'nice-dns*' 2>&1
  fi
}
health_tool() {
  for t in "$HOME/.local/bin/nice-dns-health" "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/bin/nice-dns-health" "$HOME/Library/Logs/nice-dns-health/bin/nice-dns-health"; do
    [ -x "$t" ] && { printf '%s\n' "$t"; return 0; }
  done
  return 1
}
# redact: no bridge certificate or fingerprint leaves the target.
redact() {
  sed -E -e 's#cert=[A-Za-z0-9+/=]+#cert=<redacted>#g' \
    -e 's/(^|[^0-9A-Fa-f])[0-9A-F]{40}([^0-9A-Fa-f]|$)/\1<fingerprint>\2/g'
}
homebrew_path() { PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$PATH"; export PATH; }
# mac_room: a macOS build (install, arm-prepare) needs room: one tune-resolver
# cell took about 12 GiB of Apple's container store, and the mac was down to
# 271 MiB free on 2026-09-29. Refused before anything changes, never mid-build.
mac_room() {
  [ "$plat" = macos ] || return 0
  k=$(df -k "$HOME" | awk 'NR == 2 { print $4 }')
  case "$k" in ''|*[!0-9]*) echo "cannot read the free space on the mac" >&2; return 1 ;; esac
  [ "$k" -ge 20971520 ] || { echo "only $((k / 1048576)) GiB free on the mac; a build needs 20 GiB" >&2; return 1; }
}
# started <container>: its start time (changes on every recreate), or nothing.
started() {
  if [ "$plat" = macos ]; then ctl list --all | awk -v c="$1" '$1 == c && $5 == "running" { print $NF }'
  else ctl inspect "$1" --format '{{.Id}} {{.State.StartedAt}}' 2>/dev/null; fi
}
# container_gen <c>: the container's generation exactly as the controller
# writes it (nd_platform_container_generation in lib/platform/*.sh).
container_gen() {
  if [ "$plat" = macos ]; then
    ctl ls -a </dev/null 2>/dev/null | awk -v n="$1" 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "STATE") s = i; next }
      $1 == n && s && $s == "running" { print $1 " " $s " " $NF; exit }'
  else
    ctl inspect -f '{{.Id}} {{.State.StartedAt}} {{.State.Status}}' "$1" </dev/null 2>/dev/null | head -n 1
  fi
}
image_of() {
  if [ "$plat" = macos ]; then
    ctl inspect "$1" </dev/null 2>/dev/null | tr ',' '\n' | sed -n 's/.*"digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]*\)".*/\1/p' | head -1
  else ctl inspect "$1" --format '{{.Image}}' </dev/null 2>/dev/null; fi
}
tor_states() {
  # One process-state letter per tor pid in the proxy container (T = stopped).
  # Field 3 of /proc/PID/stat is the state only while comm (field 2) has no
  # space; it is the literal "(tor)" here.
  ctl_exec "$1" sh -c 'for p in $(pgrep -x tor); do awk "{ print \$3 }" /proc/$p/stat; done' | tr '\n' ' ' | sed 's/ $//'
}
# first_answer <t0 epoch s> <cap s>: DEC-014's sample. A fresh name every
# 0.5 s, each waiting 5 s as collect.sh's queries do (a shorter wait would
# abandon a slow first answer through Tor); the first answered one ends it.
# Prints: first_answer, t0 UTC, elapsed us (to the arrival, +-50 ms),
# outcome, rcode, qname, cap ms. No answer within the cap is a timeout.
first_answer() {
  perl -MTime::HiRes=time,sleep -MPOSIX=WNOHANG,strftime -e '
    my ($t0, $cap, $addr, $port) = @ARGV;
    my (%kid, $best, $q, $rc);
    my $next = time;
    while (1) {
      my $now = time;
      if ($now >= $next && $now - $t0 < $cap) {
        my $n = join("", map { sprintf "%02x", int(rand(256)) } 1 .. 8) . ".example.com";
        pipe(my $r, my $w) or die "pipe: $!";
        my $pid = fork(); die "fork: $!" unless defined $pid;
        if (!$pid) {
          close $r; open(STDOUT, ">&", $w); open(STDERR, ">", "/dev/null");
          exec("dig", "\@$addr", "-p", $port, "+time=5", "+tries=1", "+noall", "+comments", $n, "A"); exit 127;
        }
        close $w; $kid{$pid} = [$r, $n]; $next = $now + 0.5;
      }
      while ((my $pid = waitpid(-1, WNOHANG)) > 0) {
        my $k = delete $kid{$pid} or next;
        my $end = time; my $fh = $k->[0]; local $/; my $out = <$fh> // ""; close $fh;
        my ($s) = $out =~ /status: ([A-Z]+)/;
        if (defined $s && ($s eq "NOERROR" || $s eq "NXDOMAIN") && (!defined $best || $end < $best)) { ($best, $q, $rc) = ($end, $k->[1], $s); }
      }
      last if defined $best || (time - $t0 >= $cap && !%kid);
      sleep 0.05;
    }
    kill "TERM", keys %kid;
    my $iso = strftime("%Y-%m-%dT%H:%M:%S", gmtime($t0)) . sprintf(".%06dZ", int(($t0 - int($t0)) * 1e6));
    if (defined $best) {
      printf "first_answer\t%s\t%d\t%s\t%s\t%s\t%d\n", $iso, int(($best - $t0) * 1e6), $rc eq "NOERROR" ? "ok" : "nxdomain", $rc, $q, $cap * 1000;
      exit 0;
    }
    printf "first_answer\t%s\t%d\ttimeout\t-\t-\t%d\n", $iso, $cap * 1e6, $cap * 1000;
    exit 1;' "$1" "$2" "${RESOLVER%#*}" "${RESOLVER#*#}"
}
tlsu() { ctl_exec unbound unbound-control -c /usr/share/nice-dns/control.conf "$@"; }
# route_now: "<route> TAB <generation>" of the route Unbound runs, from its
# marker read over the control socket (as lib/recovery.sh route_readback);
# nothing when it cannot be read.
route_now() {
  tlsu list_local_data 2>/dev/null \
    | awk '$1 == "nice-dns-route.invalid." && $4 == "TXT" && match($0, /"route=[a-z0-9-]+ generation=[0-9]+"/) {
        split(substr($0, RSTART + 1, RLENGTH - 2), kv, /[ =]/); print kv[2] "\t" kv[4]; exit }'
}
# ub_dig <dig args>: dig at Unbound's own listener (5335): from inside the pod
# on Linux (the pod publishes only :53), at Unbound's address on macOS.
ub_dig() {
  if [ "$plat" = macos ]; then dig @172.31.240.251 -p 5335 "$@" </dev/null
  else "$C" exec pi-hole dig @127.0.0.1 -p 5335 "$@" </dev/null; fi
}
# dig_st: "<rcode> TAB ad|noad" of one dig's output (timeout when none).
dig_st() {
  awk '/status:/ { s = $0; sub(/.*status: /, "", s); sub(/,.*/, "", s) }
    /^;; flags:/ { f = ($0 ~ /flags:[^;]* ad[ ;]/) ? "ad" : "noad" }
    END { printf "%s\t%s", (s == "" ? "timeout" : s), (f == "" ? "-" : f) }'
}
# tls_route: fault-route|heal-route --mode tls-name|tls-control (BL-042).
# The running route keeps its address and port but gets a wrong TLS name at
# runtime (tls-control: its own name, by the same path), so Unbound's
# certificate check must refuse the upstream. forward_add replaces the root
# forward in one step under Unbound's lock (iterator/iter_fwd.c
# forwards_add_zone), so there is no moment with no forward. The route files
# are untouched, so `reload` (Unbound re-reads its config) heals it, and a
# detached timer reloads after NICE_DNS_FREEZE_MAX whatever happens to this
# session. The controller's readback compares forwarders by address only
# (lib/recovery.sh route_readback), so it does not see a route change.
tls_route() {
  running unbound || { echo "unbound is not running" >&2; return 1; }
  if [ "$NICE_DNS_OP" = heal-route ]; then
    # Healed whatever the route marker says; the timer stops only once healed.
    tlsu reload >&2 || { echo "unbound-control reload failed; the timer still heals it" >&2; return 1; }
    pkill -f nice-dns-tls-watchdog 2>/dev/null
    printf 'tls_name\thealed\t%s\n' "$NICE_DNS_ROUTE"
    return 0
  fi
  tr_cur=$(route_now | cut -f1)
  [ "$tr_cur" = "$NICE_DNS_ROUTE" ] || { echo "the running route is ${tr_cur:-unknown}, not $NICE_DNS_ROUTE" >&2; return 2; }
  fa=$(ctl_exec unbound cat /etc/unbound/route/forward-route.conf 2>/dev/null | awk '$1 == "forward-addr:" { print $2; exit }')
  case "$fa" in *@*'#'?*) ;; *) echo "the route's forwarder has no TLS name: ${fa:-none}" >&2; return 1 ;; esac
  if [ "$NICE_DNS_MODE" = tls-control ]; then tr_new="$fa"; else tr_new="${fa%%#*}#nd-wrong-name.invalid"; fi
  nohup sh -c 'sleep "$1"; "$2" exec unbound unbound-control -c /usr/share/nice-dns/control.conf reload' nice-dns-tls-watchdog "$NICE_DNS_FREEZE_MAX" "$C" </dev/null >/dev/null 2>&1 &
  # The root zone must still be forwarded after the change, or Unbound would
  # recurse outside Tor: otherwise it is reloaded at once.
  if ! tlsu forward_add +t . "$tr_new" >&2 \
    || ! tlsu list_forwards 2>/dev/null | awk '$1 == "." && $3 == "forward" { f = 1 } END { exit !f }'; then
    if tlsu reload >&2; then pkill -f nice-dns-tls-watchdog 2>/dev/null; fi
    echo "the root forward could not be set to $tr_new; reloaded" >&2
    return 1
  fi
  if [ "$NICE_DNS_MODE" = tls-control ]; then tr_k=control; else tr_k=faulted; fi
  printf 'tls_name\t%s\t%s\nforwarder\t%s\n' "$tr_k" "$NICE_DNS_ROUTE" "$tr_new"
}
# wake_state <before|after>: the route Unbound runs (its marker, read over the
# control socket as lib/recovery.sh route_readback does) and the proxy
# container's generation, around a timed wake (BL-025).
wake_state() {
  ws_r=$(route_now)
  [ -n "$ws_r" ] || ws_r=$(printf 'unknown\t-')
  ws_g=$(container_gen "tor-$NICE_DNS_ID_PROXY")
  printf 'route\t%s\t%s\nproxy_generation\t%s\t%s\n' "$1" "$ws_r" "$1" "${ws_g:--}"
}
case "$NICE_DNS_OP" in
  probe|snapshot)
    identity
    printf 'section\tcontainers\n'
    containers
    if [ "$NICE_DNS_OP" = snapshot ]; then
      printf 'section\timages\n'
      if [ "$plat" = macos ]; then ctl image list 2>&1; else podman images --digests --format '{{.Repository}}:{{.Tag}}\t{{.Digest}}'; fi
      printf 'section\tdns\n'
      dns_owner
    fi ;;
  config)
    identity
    printf 'section\tcontainers\n'
    containers
    printf 'section\timages\n'
    for c in pi-hole unbound tor-haproxy tor-socat; do
      if [ "$plat" = macos ]; then
        j=$(ctl inspect "$c" 2>/dev/null | tr ',' '\n' | sed 's#\\/#/#g') || continue
        ref=$(printf '%s\n' "$j" | sed -n 's/.*"reference"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
        dg=$(printf '%s\n' "$j" | sed -n 's/.*"digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]*\)".*/\1/p' | head -1)
      else
        line=$(ctl inspect "$c" --format '{{.ImageName}} {{.ImageDigest}}' 2>/dev/null) || continue
        ref=${line% *} dg=${line##* }
      fi
      [ -n "$ref$dg" ] && printf 'image\t%s\t%s\t%s\n' "$c" "${ref:--}" "${dg:--}"
    done
    if [ "$plat" = macos ]; then
      ctl list --all | awk 'NR > 1 && $5 == "running" { printf "started\t%s\t%s\n", $1, $NF }'
    else
      for c in pi-hole unbound tor-haproxy tor-socat; do
        s=$(ctl inspect "$c" --format '{{.State.StartedAt}}' 2>/dev/null) && printf 'started\t%s\t%s\n' "$c" "$s"
      done
    fi
    printf 'section\tpihole\n'
    if running pi-hole; then
      printf 'pihole_variant\t%s\n' "$(ctl_exec pi-hole sh -c 'test -d /pihole && echo hardened || echo standard')"
      ctl_exec pi-hole sh -c 'grep -h "^server=" /etc/pihole/dnsmasq.conf /etc/dnsmasq.d/*.conf 2>/dev/null; sed -n "/^[[:space:]]*upstreams[[:space:]]*=/,/]/p" /etc/pihole/pihole.toml 2>/dev/null | sed "s/[[:space:]]###.*//" | tr -d "\n" | sed "s/  */ /g"; echo' |
        sed 's/^[[:space:]]*/pihole_upstream	/'
      printf 'pihole_version\t%s\n' "$(ctl_exec pi-hole sh -c 'pihole-FTL --version 2>/dev/null | head -1')"
    fi
    printf 'section\tunbound\n'
    if running unbound; then
      printf 'unbound_version\t%s\n' "$(ctl_exec unbound sh -c 'unbound -V 2>&1 | head -1')"
      ctl_exec unbound sh -c 'grep -v "^[[:space:]]*#" /etc/unbound/unbound.conf | grep -v "^[[:space:]]*$"' |
        sed 's/^/unbound_conf	/'
    fi
    printf 'section\tproxy\n'
    for c in tor-haproxy tor-socat; do
      running "$c" || continue
      printf 'proxy_component\t%s\n' "$c"
      printf 'tor_version\t%s\n' "$(ctl_exec "$c" sh -c 'tor --version 2>/dev/null | head -1')"
      printf 'tor_state\t%s\n' "$(tor_states "$c")"
      # Never tor's own arguments or torrc: they carry bridge certificates.
      if [ "$c" = tor-haproxy ]; then
        ctl_exec "$c" sh -c 'grep -E "^[[:space:]]*(frontend|backend|bind|server|default_backend|use_backend|timeout)[[:space:]]" /etc/haproxy/haproxy.cfg' |
          sed 's/^[[:space:]]*/proxy_conf	/'
      else
        ctl_exec "$c" sh -c 'for p in $(pgrep -x socat); do tr "\000" " " </proc/$p/cmdline; echo; done' |
          sed 's/^/proxy_conf	/'
      fi
    done
    printf 'section\thealth-config\n'
    if t=$(health_tool); then printf 'health_tool\t%s\t%s\n' "$t" "$(sha_of "$t")"; else printf 'health_tool\tabsent\t-\n'; fi
    if [ "$plat" = macos ]; then
      for p in "$HOME"/Library/LaunchAgents/org.nice-dns.*.plist; do
        [ -f "$p" ] || continue
        printf 'launchd_agent\t%s\tStartInterval=%s\tKeepAlive=%s\n' "$(basename "$p" .plist)" \
          "$(plutil -extract StartInterval raw -o - "$p" 2>/dev/null || echo -)" \
          "$(plutil -extract KeepAlive raw -o - "$p" 2>/dev/null || echo -)"
      done
    else
      for c in pi-hole unbound tor-haproxy tor-socat; do
        hc=$(ctl inspect "$c" --format '{{.Config.Healthcheck}}' 2>/dev/null) || continue
        oa=$(ctl inspect "$c" --format '{{.Config.HealthcheckOnFailureAction}}' 2>/dev/null) || oa=unknown
        printf 'healthcheck\t%s\t%s\ton_failure=%s\n' "$c" "$hc" "${oa:-none}"
      done
      systemctl --user list-timers --all --no-legend 2>/dev/null | awk '/nice-dns/ { print "timer\t" $0 }'
    fi
    printf 'section\tdns\n'
    dns_owner ;;
  health)
    identity
    printf 'section\thealth\n'
    if [ "$plat" = linux ]; then
      for c in pi-hole unbound tor-haproxy tor-socat; do
        st=$(ctl inspect "$c" --format '{{.State.Status}}	{{.State.Health.Status}}	{{.State.Health.FailingStreak}}' 2>/dev/null) || continue
        printf '%s\n' "$st" | awk -F '\t' -v c="$c" '{ printf "health\tpodman:%s\t%s\tstate=%s streak=%s\n", c, ($2 == "" ? "none" : $2), $1, ($3 == "" ? "-" : $3) }'
        # The runtime's retained check history: start time and exit code of each.
        hl=$(ctl inspect "$c" --format '{{range .State.Health.Log}}{{.Start}} rc={{.ExitCode}}; {{end}}' 2>/dev/null)
        [ -n "$hl" ] && printf 'health_log\tpodman:%s\t%s\n' "$c" "$hl"
        # When this container instance started: a restart of a unit that
        # requires another would show here (Sub-plan 3 close-out, M2).
        sa=$(ctl inspect "$c" --format '{{.State.StartedAt}}' 2>/dev/null) && printf 'started\tpodman:%s\t%s\n' "$c" "$sa"
      done
    else
      launchctl list | awk '/nice-dns/ { printf "health\tlaunchd:%s\tlast_exit=%s\tpid=%s\n", $3, $2, $1 }'
    fi
    if t=$(health_tool) && "$t" help 2>/dev/null | grep -q '^  observe '; then
      # A controller-era tool: `run` is an active controller pass (it may
      # switch a route or repair the runtime), so only the read-only
      # observe runs, judged as `run` would log it.
      o=$("$t" observe </dev/null 2>/dev/null); rc=$?
      last=$(printf '%s\n' "$o" | awk -F '\t' '$1 == "obs" && $3 == "unhealthy" { printf "%s%s", s, $2; s = " " }
        $1 == "obs" && $2 ~ /^route:/ { r++; if ($3 == "healthy") ok++ }
        END { if (r > 0 && ok == 0) printf "%schain-resolves", s }')
      if [ "$rc" -eq 0 ] && [ -z "$last" ]; then v=pass; else v=fail; [ "$rc" -eq 0 ] && rc=1; fi
      printf 'health\tnice-dns-health\t%s\trc=%s failed=[%s]\n' "$v" "$rc" "$last"
    elif t=$(health_tool); then
      # A huge grace keeps the tool's own recovery path unreachable: it logs only.
      NICE_DNS_RESTART_GRACE_SECS=2147483647 "$t" run </dev/null >/dev/null 2>&1; rc=$?
      last=$(tail -n 1 "$HEALTH_LOG" 2>/dev/null | sed -n 's/.*\(\[[^]]*\]\).*/\1/p')
      if [ "$rc" -eq 0 ]; then v=pass; else v=fail; fi
      printf 'health\tnice-dns-health\t%s\trc=%s failed=%s\n' "$v" "$rc" "${last:--}"
    else
      printf 'health\tnice-dns-health\tabsent\t-\n'
    fi ;;
  collect)
    if [ -n "${NICE_DNS_SLEEP_SECS:-}" ]; then
      # DEC-012's wake sample: the machine suspends, wakes by its own alarm,
      # and the queries start as soon as its default gateway answers (up to
      # NICE_DNS_WAKE_ROUTE_S, twice that after a Wi-Fi recovery), as a
      # client's first lookup after a wake would.
      if [ -n "${NICE_DNS_FIRST_ANSWER:-}" ]; then
        command -v perl >/dev/null 2>&1 || { echo "--first-answer needs perl on the target" >&2; exit 2; }
        wake_state before
      fi
      if [ "$plat" = macos ]; then
        sudo -n pmset relative wake "$NICE_DNS_SLEEP_SECS" </dev/null >&2 || { echo "cannot schedule the wake" >&2; exit 2; }
        t=$(date +%s); pmset sleepnow </dev/null >&2
        # Asleep and awake again when the wall clock has jumped.
        while :; do
          p=$(date +%s); sleep 1; n=$(date +%s)
          [ $((n - p)) -lt 10 ] || break
          [ $((n - t)) -lt $((NICE_DNS_SLEEP_SECS + 120)) ] || { echo "the mac did not sleep" >&2; exit 2; }
        done
        slept=$((n - t))
        gw() { route -n get default 2>/dev/null | awk '$1 == "gateway:" { print $2 }'; }
        pg() { ping -c 1 -t 1 "$1" </dev/null >/dev/null 2>&1; }
      else
        # The Wi-Fi profile active before the sleep, by UUID (a name may hold
        # spaces): a resume can leave the link down for hours (BL-026).
        wprof=$(nmcli -t -f UUID,TYPE connection show --active </dev/null 2>/dev/null | awk -F: '$2 == "802-11-wireless" { print $1; exit }')
        t=$(date +%s)
        sudo -n rtcwake -m mem -s "$NICE_DNS_SLEEP_SECS" </dev/null >&2 || { echo "the target did not sleep" >&2; exit 2; }
        slept=$(( $(date +%s) - t ))
        gw() { ip route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }'; }
        pg() { ping -c 1 -W 1 "$1" </dev/null >/dev/null 2>&1; }
      fi
      # A wake sample is a whole sleep, not a nap: anything that ends the
      # sleep early (a packet on a Mac with wake on network, a key) would time
      # a machine that never really slept (2026-11-20: 26 s of 60 passed the
      # clock-jump check). Refused like a sleep that never happened, so
      # tune-idle-wake retries it.
      if [ "$slept" -lt $((NICE_DNS_SLEEP_SECS - 10)) ]; then
        echo "the sleep was cut short: woke after ${slept}s of ${NICE_DNS_SLEEP_SECS}s" >&2
        exit 2
      fi
      printf 'slept\t%s\tasked\t%s\n' "$slept" "$NICE_DNS_SLEEP_SECS" >&2
      # link_wait <secs>: 0 once the default gateway answers; 1 if there is a
      # default route but its gateway did not answer; 2 if there is no route.
      link_wait() {
        lw_i=0 lw_r=2
        while [ "$lw_i" -lt "$1" ]; do
          g=$(gw)
          if [ -n "$g" ]; then lw_r=1; if pg "$g"; then return 0; fi; else lw_r=2; fi
          lw_i=$((lw_i + 1)); sleep 1
        done
        return "$lw_r"
      }
      w0=$(date +%s) note=''
      # BL-025: the first answer is timed from the wake, the link wait included.
      [ -z "${NICE_DNS_FIRST_ANSWER:-}" ] || t0=$(perl -MTime::HiRes=time -e 'printf "%.6f", time')
      link_wait "$NICE_DNS_WAKE_ROUTE_S"; lr=$?
      if [ "$lr" -eq 2 ] && [ -n "${wprof:-}" ]; then
        # Once: as root, since an ssh session may not control the network.
        sudo -n nmcli device wifi rescan </dev/null >&2 || true
        sudo -n nmcli connection up uuid "$wprof" </dev/null >&2 || true
        link_wait "$NICE_DNS_WAKE_ROUTE_S"; lr=$?
        [ "$lr" -eq 2 ] || note=wifi-recovered
      fi
      # No route, no sample: its queries would measure the link, not the stack.
      if [ "$lr" -eq 2 ]; then
        if [ -n "${wprof:-}" ]; then echo "no default route after the wake" >&2
        else echo "no default route after the wake (no Wi-Fi profile to bring back)" >&2; fi
        exit 2
      fi
      {
        printf 'woke\t%s\tlink_after_s\t%s' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(( $(date +%s) - w0 ))"
        [ -z "$note" ] || printf '\tnote\t%s' "$note"
        printf '\n'
      } >&2
      if [ -n "${NICE_DNS_FIRST_ANSWER:-}" ]; then
        # BL-025, beside DEC-012's one-query sample: repeat fresh names until
        # one is answered (DEC-014's row), instead of the one query. A
        # timeout row exits 1, which is data, as collect.sh's failed rows are.
        # The cap counts from the wake: a link slower than the cap left no
        # time to query, which is not a stack timeout.
        [ "$(( $(date +%s) - w0 ))" -lt "$NICE_DNS_FIRST_ANSWER" ] \
          || { echo "the link took longer than the first-answer cap (${NICE_DNS_FIRST_ANSWER}s); nothing was queried" >&2; exit 2; }
        fa_rc=0; first_answer "$t0" "$NICE_DNS_FIRST_ANSWER" || fa_rc=1
        wake_state after
        exit "$fa_rc"
      fi
    fi
    {
      printf 'target_id\t%s\nplatform\t%s\nproxy\t%s\n' "$NICE_DNS_ID_TARGET_ID" "$NICE_DNS_ID_PLATFORM" "$NICE_DNS_ID_PROXY"
      printf 'pihole\t%s\nsource_rev\t%s\nimages\t%s\n' "$NICE_DNS_ID_PIHOLE" "$NICE_DNS_ID_SOURCE_REV" "$NICE_DNS_ID_IMAGES"
    } >"$ND_BUNDLE/identity.tsv"
    RUN_ID="$NICE_DNS_RUN_ID" bash "$ND_BUNDLE/tests/live/collect.sh" --resolver "$RESOLVER" \
      --workload "$NICE_DNS_WORKLOAD" --count "$NICE_DNS_COUNT" --timeout-ms "$NICE_DNS_TIMEOUT_MS" \
      --pause-ms "$NICE_DNS_PAUSE_MS" --identity "$ND_BUNDLE/identity.tsv" \
      --out "$ND_BUNDLE/samples.tsv" </dev/null >&2
    rc=$?
    [ -f "$ND_BUNDLE/samples.tsv" ] && cat "$ND_BUNDLE/samples.tsv"
    exit $rc ;;
  freeze-upstream)
    running "$NICE_DNS_COMPONENT" || { echo "$NICE_DNS_COMPONENT is not running" >&2; exit 1; }
    [ "$(ctl_exec "$NICE_DNS_COMPONENT" pgrep -x tor | grep -c .)" = 1 ] || { echo "expected exactly one tor process" >&2; exit 1; }
    # Dead-man thaw, started before the freeze: SIGCONT after the maximum
    # whatever happens to this session. Harmless if tor is already running.
    nohup sh -c 'sleep "$1"; "$2" exec "$3" pkill -CONT -x tor' nice-dns-freeze-watchdog \
      "$NICE_DNS_FREEZE_MAX" "$C" "$NICE_DNS_COMPONENT" </dev/null >/dev/null 2>&1 &
    ctl_exec "$NICE_DNS_COMPONENT" pkill -STOP -x tor || exit 1
    s=$(tor_states "$NICE_DNS_COMPONENT")
    printf 'tor_state\t%s\n' "$s"
    [ "$s" = T ] ;;
  thaw-upstream)
    ctl_exec "$NICE_DNS_COMPONENT" pkill -CONT -x tor; rc=$?
    pkill -f nice-dns-freeze-watchdog 2>/dev/null
    s=$(tor_states "$NICE_DNS_COMPONENT")
    printf 'tor_state\t%s\n' "$s"
    [ "$rc" -eq 0 ] && [ -n "$s" ] && case " $s " in *" T "*) false ;; *) true ;; esac ;;
  install-cell|uninstall-cell)
    case "$plat/$NICE_DNS_PIHOLE" in
      linux/standard) inst=install-deb.sh ;;
      linux/hardened) inst=install-deb-hardened.sh ;;
      macos/standard) inst=install-mac.sh ;;
      macos/hardened) inst=install-mac-hardened.sh ;;
      *) echo "no installer for $plat/$NICE_DNS_PIHOLE" >&2; exit 2 ;;
    esac
    # A non-login ssh shell lacks Homebrew's bin dir, which the macOS
    # installers need (brew, container); a login shell would have it.
    if [ "$plat" = macos ]; then PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$PATH"; export PATH; fi
    [ "$NICE_DNS_ACTION" = uninstall ] || mac_room || exit 2
    w=$(mktemp -d "$HOME/.nice-dns-harness-install.XXXXXX") || exit 1
    trap 'rm -rf "$w"' EXIT
    [ -s "${ND_SOURCE_TGZ:-}" ] || { echo "install without the nice-dns source archive" >&2; exit 2; }
    mkdir "$w/nice-dns" && tar -xzf "$ND_SOURCE_TGZ" -C "$w/nice-dns" || exit 1
    rm -f "$ND_SOURCE_TGZ"
    if [ "$NICE_DNS_PIHOLE" = hardened ]; then
      [ -s "${ND_HARDENED_TGZ:-}" ] || { echo "hardened cell without the pi-hole-hardened archive" >&2; exit 2; }
      mkdir "$w/pi-hole-hardened" && tar -xzf "$ND_HARDENED_TGZ" -C "$w/pi-hole-hardened" || exit 1
      rm -f "$ND_HARDENED_TGZ"
      printf 'hardened_sha\t%s\n' "$NICE_DNS_HARDENED_SHA"
    fi
    printf '%s_cell\t%s/%s\ninstaller\t%s\nsource_sha\t%s\nstarted_utc\t%s\n' "$NICE_DNS_ACTION" "$NICE_DNS_PROXY" "$NICE_DNS_PIHOLE" "$inst" \
      "$NICE_DNS_SOURCE_SHA" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # In the gui session when ssh cannot see the runtime (OD-8).
    if [ "$NICE_DNS_ACTION" = uninstall ]; then
      (cd "$w/nice-dns" && gui_run bash "./$inst" uninstall) </dev/null 2>&1
    else
      (cd "$w/nice-dns" && gui_run bash "./$inst" "$NICE_DNS_PROXY" main) </dev/null 2>&1
    fi
    rc=$?
    # Apple's runtime keeps a guest-side cause (e.g. `internalError: "mount"`,
    # live 2026-09-28, mac) only in its own log, and keeps only its errors
    # past a few minutes: take it with the failure, or it is gone.
    if [ "$rc" -ne 0 ] && [ "$plat" = macos ]; then
      echo "── runtime state after the failure ──"
      ctl ls -a </dev/null 2>&1; ctl volume list </dev/null 2>&1
      ctl system logs --last 10m </dev/null 2>&1 | tail -n 400
    fi
    printf 'finished_utc\t%s\ninstaller_exit\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc"
    exit $rc ;;
  route-report|route-apply|route-onion)
    [ "$plat" = macos ] && homebrew_path
    if [ "$plat" = macos ]; then hd="$HOME/Library/Application Support/nice-dns-health"
    else hd="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health"; fi
    b=$(awk -F '\t' 'NR == 1 && $0 != "schema\tnice-dns-health-install/1" { exit } $1 == "bundle" { print $2; exit }' "$hd/install.tsv" 2>/dev/null)
    case "$b" in ''|*[!A-Za-z0-9._-]*) echo "no installed controller bundle" >&2; exit 2 ;; esac
    [ -f "$hd/bundles/$b/lib/recovery.sh" ] || { echo "the installed bundle $b has no lib/recovery.sh" >&2; exit 2; }
    if [ "$NICE_DNS_OP" = route-report ]; then
      identity
      printf 'section\troute\nbundle\t%s\n' "$b"
      # shellcheck disable=SC2016  # expanded by the bundle's bash
      ND_PLATFORM="$plat" ND_ROUTES_FILE="$hd/bundles/$b/routes/providers.tsv" bash -c '
        . "$1/lib/recovery.sh" || exit 2
        d=$(nd_platform_route_dir)
        printf "dir_mode\t%s\n" "$(stat -c %a "$d" 2>/dev/null || stat -f %Lp "$d" 2>/dev/null || echo absent)"
        printf "include\t%s\n" "$(sed -n "s/.*\"\(route=[^\"]*\)\".*/\1/p" "$d/forward-route.conf" 2>/dev/null)"
        printf "forwarder\t%s\n" "$(awk "\$1 == \"forward-addr:\" { print \$2 }" "$d/forward-route.conf" 2>/dev/null)"
        printf "desired\t%s\n" "$(awk -F "\t" "\$1 == \"route\" || \$1 == \"generation\" { printf \"%s%s\", s, \$2; s = \" \" }" "$d/desired.tsv" 2>/dev/null)"
        h=$(cat "$d/forward-route.conf" 2>/dev/null | cksum)
        c=$(nd_platform_unbound_exec cat /etc/unbound/route/forward-route.conf 2>/dev/null </dev/null | cksum)
        if [ -s "$d/forward-route.conf" ] && [ "$h" = "$c" ]; then printf "container_sees_host\tyes\n"; else printf "container_sees_host\tno\n"; fi
        if rb=$(route_readback </dev/null); then printf "readback\t%s\n" "$(printf "%s" "$rb" | tr "\t" " ")"; else printf "readback\tnone\n"; fi
        nd_platform_unbound_exec /usr/local/bin/nice-dns-unbound-start probe-route . >/dev/null 2>&1 </dev/null
        printf "probe_route\t%s\n" "$?"
      ' _ "$hd/bundles/$b" </dev/null
      n=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
      st=$(dig "@${RESOLVER%#*}" -p "${RESOLVER#*#}" +time=10 +tries=1 "nd-route-$n.example.com" A 2>/dev/null | awk '/status:/ { sub(/,.*/, "", $6); print $6; exit }')
      printf 'client_fresh\t%s\n' "${st:-timeout}"
    elif [ "$NICE_DNS_OP" = route-onion ]; then
      # shellcheck disable=SC2016
      ND_PLATFORM="$plat" ND_ROUTES_FILE="$hd/bundles/$b/routes/providers.tsv" bash -c '
        . "$1/lib/recovery.sh" || exit 2
        nd_state_init || exit 2
        tok=$(nd_state_lock) || { echo "the controller state lock is held" >&2; exit 5; }
        d=$(nd_platform_route_dir)
        g=0
        _nd_route_read_desired "$d" 2>/dev/null && [ -n "$_ND_DES_GEN" ] && g=$_ND_DES_GEN
        i=$(_nd_route_file_info "$d/forward-route.conf" 2>/dev/null | cut -f2)
        case "$i" in ""|*[!0-9]*) ;; *) [ "$i" -gt "$g" ] && g=$i ;; esac
        g=$((g + 1)); rc=1
        if _nd_route_resolve cloudflare-onion >/dev/null \
          && _nd_route_write_desired "$d" cloudflare-onion "$g" \
          && (umask 022 && _nd_route_render cloudflare-onion "$g" "$_ND_FWD" >"$d/.forward-route.conf.staged") \
          && chmod 0644 "$d/.forward-route.conf.staged" && mv -f "$d/.forward-route.conf.staged" "$d/forward-route.conf"; then rc=0; fi
        nd_state_unlock "$tok"
        [ "$rc" = 0 ] && printf "result\tapplied\nroute\tcloudflare-onion\ngeneration\t%s\n" "$g"
        exit $rc
      ' _ "$hd/bundles/$b" </dev/null
      exit $?
    else
      # shellcheck disable=SC2016
      ND_PLATFORM="$plat" ND_ROUTES_FILE="$hd/bundles/$b/routes/providers.tsv" bash -c '
        . "$1/lib/recovery.sh" || exit 2
        nd_state_init || exit 2
        tok=$(nd_state_lock) || { echo "the controller state lock is held" >&2; exit 5; }
        g=0
        _nd_route_read_desired "$(nd_platform_route_dir)" 2>/dev/null && [ -n "$_ND_DES_GEN" ] && g=$_ND_DES_GEN
        s=$(nd_state_load 2>/dev/null | awk -F "\t" "\$1 == \"generation\" { print \$2; exit }")
        case "$s" in ""|*[!0-9]*) ;; *) [ "$s" -gt "$g" ] && g=$s ;; esac
        ND_RECOVERY_LOCK_TOKEN="$tok" apply_route "$2" $((g + 1)) </dev/null; rc=$?
        nd_state_unlock "$tok"
        exit $rc
      ' _ "$hd/bundles/$b" "$NICE_DNS_ROUTE" </dev/null
      exit $?
    fi ;;
  arm-prepare|arm-set)
    [ "$plat" = macos ] && homebrew_path
    c="$NICE_DNS_COMPONENT"
    # The stack's image names (what its quadlets and launch paths run) and
    # the arm tags (DEC-012).
    if [ "$plat" = macos ]; then u_ref=unbound:latest p_ref=pi-hole:latest; else u_ref=localhost/unbound:latest p_ref=localhost/pi-hole:latest; fi
    x_ref="docker.io/sureserver/$c:latest"
    arm_ref() { printf 'nd-arm-%s:%s\n' "$1" "$2"; }
    img_id() {
      if [ "$plat" = macos ]; then ctl image inspect "$1" </dev/null 2>/dev/null | tr ',' '\n' | sed -n 's/.*"digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]*\)".*/\1/p' | head -1
      else ctl image inspect --format '{{.Id}}' "$1" </dev/null 2>/dev/null; fi
    }
    # ready [tries]: Pi-hole answers within tries x (up to 10 s); default 60.
    ready() {
      i=0
      while [ "$i" -lt "${1:-60}" ]; do
        dig "@${RESOLVER%#*}" -p "${RESOLVER#*#}" +time=5 +tries=1 +short example.com A 2>/dev/null | grep -Eq '^[0-9.]+$' && return 0
        i=$((i + 1)); sleep 5
      done
      return 1
    }
    restart_stack() {
      if [ "$plat" = macos ]; then
        for x in pi-hole unbound "$c"; do ctl stop "$x" </dev/null >/dev/null 2>&1; ctl rm "$x" </dev/null >/dev/null 2>&1; done
        launchctl kickstart -k "gui/$(id -u)/org.nice-dns.start-container" </dev/null || return 1
      else
        systemctl --user restart nice-dns-pod.service </dev/null || return 1
      fi
    }
    # to_arm <arm>: the stack's three image names point at that arm's images.
    to_arm() {
      ctl image tag "$(arm_ref unbound "$1")" "$u_ref" </dev/null && ctl image tag "$(arm_ref pi-hole "$1")" "$p_ref" </dev/null \
        && ctl image tag "$(arm_ref "$c" "$1")" "$x_ref" </dev/null
    }
    running "$c" || { echo "the stack does not run $c" >&2; exit 2; }
    if [ "$NICE_DNS_OP" = arm-prepare ]; then
      mac_room || exit 2
      w=$(mktemp -d "$HOME/.nice-dns-harness-arm.XXXXXX") || exit 1
      trap 'rm -rf "$w"' EXIT
      [ -s "${ND_SOURCE_TGZ:-}" ] || { echo "arm-prepare without the nice-dns source archive" >&2; exit 2; }
      mkdir "$w/nice-dns" && tar -xzf "$ND_SOURCE_TGZ" -C "$w/nice-dns" || exit 1
      rm -f "$ND_SOURCE_TGZ"
      # candidate: what runs now
      # The candidate is what runs, so never while the stack runs the baseline arm.
      if [ -n "$(img_id "$(arm_ref unbound baseline)")" ] && [ "$(img_id "$(arm_ref unbound baseline)")" = "$(img_id "$u_ref")" ]; then
        echo "the stack runs the baseline arm: arm-set candidate first" >&2; exit 2
      fi
      ctl image tag "$u_ref" "$(arm_ref unbound candidate)" </dev/null && ctl image tag "$p_ref" "$(arm_ref pi-hole candidate)" </dev/null \
        && ctl image tag "$x_ref" "$(arm_ref "$c" candidate)" </dev/null || exit 1
      # baseline proxy, by its published tag
      if [ "$plat" = macos ]; then ctl image pull "docker.io/sureserver/$c:$NICE_DNS_PROXY_TAG" </dev/null >/dev/null || exit 1
      else ctl pull -q "docker.io/sureserver/$c:$NICE_DNS_PROXY_TAG" </dev/null >/dev/null || exit 1; fi
      ctl image tag "docker.io/sureserver/$c:$NICE_DNS_PROXY_TAG" "$(arm_ref "$c" baseline)" </dev/null || exit 1
      # The bases b85bc9b built on when the baseline ran (2026-09-23), pinned
      # on both platforms: hardened-unbound v1.3.4 (:latest from 2026-09-16
      # to v1.4.0 on 2026-09-27, which stopped shipping the remote-control
      # keys b85bc9b's unbound.conf needs) and pihole/pihole 2026.09.0
      # (:latest since 2026-09-19). Pulled while the stack runs (a pull does
      # not wedge dnsnet; a build does) and named locally, so no build step
      # reaches a registry (on macOS host DNS then points at the stopped stack).
      if [ "$plat" = macos ]; then ub_base=nd-arm-unbound-base:baseline ph_base=nd-arm-pihole-base:baseline
      else ub_base=localhost/nd-arm-unbound-base:baseline ph_base=localhost/nd-arm-pihole-base:baseline; fi
      for pair in "docker.io/sureserver/hardened-unbound:v1.3.4 $ub_base" "docker.io/pihole/pihole:2026.09.0 $ph_base"; do
        src="${pair% *}" dst="${pair#* }"
        if [ "$plat" = macos ]; then ctl image pull "$src" </dev/null >/dev/null || exit 1; else ctl pull -q "$src" </dev/null >/dev/null || exit 1; fi
        ctl image tag "$src" "$dst" </dev/null || exit 1
        printf 'base\t%s\t%s\n' "$src" "$(img_id "$src")"
      done
      sed -e "s|^FROM sureserver/hardened-unbound:latest\$|FROM $ub_base|" "$w/nice-dns/unbound/Containerfile" >"$w/uc" && mv "$w/uc" "$w/nice-dns/unbound/Containerfile"
      sed -e "s|^FROM pihole/pihole:latest\$|FROM $ph_base|" "$w/nice-dns/pihole/Containerfile" >"$w/pc" && mv "$w/pc" "$w/nice-dns/pihole/Containerfile"
      grep -qx "FROM $ub_base" "$w/nice-dns/unbound/Containerfile" && grep -qx "FROM $ph_base" "$w/nice-dns/pihole/Containerfile" \
        || { echo "the baseline Containerfiles were not pinned as expected" >&2; exit 1; }
      if [ "$plat" = macos ]; then
        # b85bc9b's own macOS rewrites (its install-mac.sh:221-224).
        sed -i '' -e 's|^    interface: 127\.0\.0\.1$|    interface: 0.0.0.0|' \
          -e 's|^    access-control: 127\.0\.0\.0/8 allow$|    access-control: 127.0.0.0/8 allow\
    access-control: 172.31.240.248/29 allow|' \
          -e 's|^    forward-addr: 127\.0\.0\.1@853#tor\.cloudflare-dns\.com$|    forward-addr: 172.31.240.252@853#tor.cloudflare-dns.com|' \
          "$w/nice-dns/unbound/etc/unbound.conf"
        grep -q '172.31.240.252@853' "$w/nice-dns/unbound/etc/unbound.conf" || { echo "the baseline tree was not rewritten as expected" >&2; exit 1; }
        # A fresh datapath before the stack returns (lib/install.sh
        # nd_install_macos_fresh_datapath), whether or not the build worked.
        mac_back() {
          ctl builder stop </dev/null >/dev/null 2>&1; ctl builder delete </dev/null >/dev/null 2>&1; ctl system stop </dev/null >/dev/null 2>&1; sleep 8
          { yes 2>/dev/null || true; } | ctl system start >/dev/null 2>&1
          i=0; until ctl system status </dev/null >/dev/null 2>&1; do i=$((i + 1)); [ "$i" -lt 10 ] || break; sleep 4; done
          restart_stack >/dev/null 2>&1
        }
        # The window: the stack is stopped and Apple's builder runs. Whatever
        # ends this script inside it (a dropped ssh session: a hang-up, or a
        # write to the closed output) still goes through mac_back.
        window=1
        trap '[ -z "$window" ] || { window=""; mac_back; }; rm -rf "$w"' EXIT
        trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 141' PIPE; trap 'exit 143' TERM
        for x in pi-hole unbound "$c"; do ctl stop "$x" </dev/null >/dev/null 2>&1; done
        ctl builder start </dev/null >/dev/null 2>&1
        rc=0
        ctl build --dns 1.1.1.1 --no-cache -t "$(arm_ref unbound baseline)" "$w/nice-dns/unbound" </dev/null >"$w/build.log" 2>&1 \
          && ctl build --dns 1.1.1.1 --no-cache -t "$(arm_ref pi-hole baseline)" "$w/nice-dns/pihole" </dev/null >>"$w/build.log" 2>&1 || rc=1
        [ "$rc" = 0 ] || tail -n 20 "$w/build.log" >&2
        # 15 min: after a runtime restart the agent waits 300 s for Tor and 150 s
        # for the chain before its one rebuild (live mac 2026-09-28: Tor did not
        # bootstrap on the reused bridges; the rebuild bootstrapped in 52 s, just
        # after a 10-minute wait had given up).
        mac_back; window=''
        ready 90 || { echo "the stack did not answer after the baseline build" >&2; exit 1; }
        [ "$rc" = 0 ] || exit 1
      else
        ctl build -q -t "$(arm_ref unbound baseline)" "$w/nice-dns/unbound" </dev/null >/dev/null 2>"$w/build.log" \
          && ctl build -q -t "$(arm_ref pi-hole baseline)" "$w/nice-dns/pihole" </dev/null >/dev/null 2>>"$w/build.log" \
          || { tail -n 20 "$w/build.log" >&2; exit 1; }
      fi
      for x in unbound pi-hole "$c"; do for a in baseline candidate; do printf 'arm\t%s\t%s\t%s\n' "$a" "$x" "$(img_id "$(arm_ref "$x" "$a")")"; done; done
      exit 0
    fi
    # arm-set
    a="$NICE_DNS_MODE"
    for x in unbound pi-hole "$c"; do [ -n "$(img_id "$(arm_ref "$x" "$a")")" ] || { echo "no $a image for $x: run arm-prepare first" >&2; exit 2; }; done
    # Never leave the host on a dead, wrong or half-tagged baseline arm: the
    # candidate (the deployment the installer made) comes back.
    back_to_candidate() {
      [ "$a" = baseline ] || return 0
      to_arm candidate && restart_stack && ready \
        && echo "back on the candidate arm" >&2 || echo "the candidate arm did not come back either" >&2
    }
    to_arm "$a" || { [ "$a" = candidate ] || to_arm candidate; exit 1; }
    # DEC-014: timed from the restart command, both arms through this path.
    t0=$(perl -MTime::HiRes=time -e 'printf "%.6f", time')
    restart_stack || exit 1
    printf 'resolver\t%s\n' "$RESOLVER"
    fa_rc=0; first_answer "$t0" 600 || fa_rc=1
    # The proxy's own readiness line for this start (Sub-plan 5 Task 1.4, fix B:
    # "bootstrapped after N s, a stream works after M s (exit|onion)"); empty
    # for an image from before it.
    printf 'proxy_ready\t%s\n' "$(ctl logs "$c" </dev/null 2>&1 | grep 'a stream works after' | tail -n 1)"
    if [ "$fa_rc" != 0 ]; then
      echo "the stack did not answer on the $a arm" >&2
      back_to_candidate
      exit 1
    fi
    # A container missing here is the macOS agent rebuilding the stack in its
    # own recovery (live 2026-09-29: first answer after 548 s, one second
    # before the agent's rebuild), from the same image names: wait until it
    # answers again and look again, up to 3 times. A container running
    # another image is the wrong arm and fails at once.
    try=1
    while :; do
      bad=0 gone=0 out=''
      for x in unbound pi-hole "$c"; do
        want=$(img_id "$(arm_ref "$x" "$a")"); got=$(image_of "$x")
        out="$out$(printf 'runs\t%s\t%s\t%s' "$x" "$a" "$got")
"
        [ -n "$got" ] || gone=1
        [ -z "$got" ] || [ "${got#sha256:}" = "${want#sha256:}" ] || { echo "$x runs $got, not the $a image $want" >&2; bad=1; }
      done
      if [ "$bad" = 0 ] && [ "$gone" = 1 ] && [ "$try" -lt 3 ]; then
        echo "a container is missing (the agent rebuilding?); waiting for the stack (try $try)" >&2
        try=$((try + 1)); ready 60 || true; continue
      fi
      printf '%s' "$out"
      [ "$gone" = 0 ] || { echo "a container of the $a arm is not running" >&2; bad=1; }
      [ "$bad" = 0 ] || back_to_candidate
      exit $bad
    done ;;
  lifecycle-report)
    [ "$plat" = macos ] && homebrew_path
    if [ "$plat" = macos ]; then
      sd="$HOME/Library/Application Support/nice-dns-install"; hd="$HOME/Library/Application Support/nice-dns-health"
      base=http://172.31.240.250
    else
      sd="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-install"; hd="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health"
      base=http://127.0.0.1:8880
    fi
    pwf="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/secrets/pihole/pihole_webpassword"
    {
      identity
      printf 'now\t%s\n' "$(date +%s)"
      printf 'section\tdns\n'; dns_owner
      # Through the host's own resolver, the health probes' controlled name.
      printf 'section\tresolution\n'
      if [ "$plat" = macos ]; then
        if dscacheutil -q host -a name cloudflare.com 2>/dev/null | grep -q '^ip_address'; then printf 'resolves\tyes\n'; else printf 'resolves\tno\n'; fi
      elif getent ahostsv4 cloudflare.com >/dev/null 2>&1; then printf 'resolves\tyes\n'; else printf 'resolves\tno\n'; fi
      printf 'section\tgeneration\n'
      g=$(cat "$sd/current" 2>/dev/null)
      printf 'current\t%s\n' "${g:-none}"
      [ -n "$g" ] && awk -F '\t' '$1 ~ /^(generation|entrypoint|pihole|variant|source_commit|previous|rollback|replaces|image|pulled|credential|status)$/' "$sd/generations/$g/prepare.tsv" 2>/dev/null
      printf 'section\trunning\n'
      for c in pi-hole unbound tor-haproxy tor-socat; do
        running "$c" && printf 'running\t%s\t%s\n' "$c" "$(image_of "$c")"
      done
      printf 'section\tcontroller\n'; cat "$hd/install.tsv" 2>/dev/null
      printf 'section\tvolumes\n'
      if [ "$plat" = macos ]; then ctl volume list 2>/dev/null | awk 'NR > 1 && $1 ~ /^nice-dns-/ { print "volume\t" $1 }'
      else ctl volume ls --format '{{.Name}}' 2>/dev/null | awk '/^nice-dns-/ { print "volume\t" $0 }'; fi
      printf 'section\tstate\n'
      for c in tor-haproxy tor-socat; do
        running "$c" || continue
        printf 'tor_marker\t%s\t%s\n' "$c" "$(ctl_exec "$c" cat /app/data/.nd-live-marker 2>/dev/null)"
        printf 'tor_state_file\t%s\t%s\n' "$c" "$(ctl_exec "$c" sh -c 'test -s /app/data/tor/state && echo present || echo absent' 2>/dev/null)"
      done
      if running unbound; then
        printf 'anchor_marker\t%s\n' "$(ctl_exec unbound cat /var/lib/unbound/.nd-live-marker 2>/dev/null)"
        printf 'anchor_file\t%s\n' "$(ctl_exec unbound sh -c 'test -s /var/lib/unbound/root.key && echo present || echo absent' 2>/dev/null)"
      fi
      if running pi-hole; then
        printf 'lists_seed\t%s\t%s\n' "$(ctl_exec pi-hole cat /var/lib/nice-dns-pihole/seed-id 2>/dev/null)" "$(ctl_exec pi-hole cat /usr/share/nice-dns/pihole/seed-id 2>/dev/null)"
        printf 'lists_marker_rules\t%s\n' "$(ctl_exec pi-hole pihole-FTL sqlite3 -ni /var/lib/nice-dns-pihole/gravity.db "SELECT group_concat(domain) FROM domainlist WHERE domain LIKE 'nd-live-%.example'" 2>/dev/null)"
      fi
      printf 'section\tadmin\n'
      printf 'admin_secret_mode\t%s\n' "$(ls -ln "$pwf" 2>/dev/null | cut -c1-10)"
      # An id to compare across a reinstall: salted, cut short, never the password.
      if [ -s "$pwf" ]; then printf 'admin_secret_id\t%s\n' "$({ printf '%s' "$mid"; cat "$pwf"; } | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"; fi
      printf 'anonymous\t%s\n' "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$base/api/stats/summary")"
      printf 'wrong\t%s\n' "$(curl -s -m 10 --data '{"password":"nd-live-wrong"}' "$base/api/auth" | grep -o '"valid":[a-z]*')"
      if [ -s "$pwf" ]; then
        r=$({ printf '{"password":"'; tr -d '\n' <"$pwf"; printf '"}'; } | curl -s -m 10 --data @- "$base/api/auth")
        printf 'right\t%s\n' "$(printf '%s' "$r" | grep -o '"valid":[a-z]*')"
        sid=$(printf '%s' "$r" | sed -n 's/.*"sid":"\([^"]*\)".*/\1/p')
        [ -n "$sid" ] && curl -s -m 5 -o /dev/null -X DELETE -H "X-FTL-SID: $sid" "$base/api/auth"
      else
        printf 'right\tno-secret-file\n'
      fi
      printf 'section\tlisteners\n'
      if [ "$plat" = linux ]; then ss -H -lntu 2>/dev/null | awk '$5 ~ /:53$/ { print "listen\t" $1 "\t" $5 }'; fi
      printf 'section\tprivilege\n'
      if [ "$plat" = macos ]; then sudo -n cat /etc/sudoers.d/start-container 2>/dev/null | grep -v '^[[:space:]]*#' | grep . | sed 's/^/sudoers\t/'
      else for f in /etc/sudoers.d/*; do case "$f" in *nice*|*start-container*) printf 'sudoers\t%s\n' "$f" ;; esac; done; fi
      printf 'section\tschedules\n'
      if [ "$plat" = macos ]; then launchctl list | awk '$3 ~ /^org\.nice-dns\./ { print "agent\t" $3 }'
      else systemctl --user list-unit-files --no-legend 'nice-dns*' 2>/dev/null | awk '{ print "unit\t" $1 "\t" $2 }'; fi
    } | redact ;;
  watch-dns)
    end=$(( $(date +%s) + NICE_DNS_WATCH_SECS ))
    while [ "$(date +%s)" -lt "$end" ]; do
      if [ "$plat" = macos ]; then
        s=$(networksetup -listallnetworkservices | tail -n +2 | { grep -v '^\*' || true; } | while IFS= read -r svc; do
              printf '%s=%s;' "$svc" "$(networksetup -getdnsservers "$svc" | tr '\n' ' ' | sed 's/ $//')"; done)
      else
        s="$(readlink /etc/resolv.conf 2>/dev/null || echo file);$(awk '/^nameserver/ { printf "%s ", $2 }' /etc/resolv.conf 2>/dev/null)"
      fi
      printf '%s\t%s\n' "$(date +%s)" "$s" || exit 0
      sleep 2
    done ;;
  mark-state)
    [ "$plat" = macos ] && homebrew_path
    m="nd-live-$NICE_DNS_RUN_ID"
    rc=0
    for c in tor-haproxy tor-socat; do
      running "$c" || continue
      ctl_exec "$c" sh -c "printf '%s\n' '$m' >/app/data/.nd-live-marker" && printf 'marked\t%s\n' "$c" || rc=1
    done
    if running unbound; then ctl_exec --user unbound unbound sh -c "printf '%s\n' '$m' >/var/lib/unbound/.nd-live-marker" && printf 'marked\tunbound\n' || rc=1; fi
    if [ "$plat" = macos ]; then base=http://172.31.240.250; else base=http://127.0.0.1:8880; fi
    pwf="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/secrets/pihole/pihole_webpassword"
    r=$({ printf '{"password":"'; tr -d '\n' <"$pwf"; printf '"}'; } | curl -s -m 10 --data @- "$base/api/auth")
    sid=$(printf '%s' "$r" | sed -n 's/.*"sid":"\([^"]*\)".*/\1/p')
    if [ -n "$sid" ]; then
      a=$(curl -s -m 10 -H "X-FTL-SID: $sid" --data "{\"domain\":\"$m.example\",\"comment\":\"nice-dns live marker\"}" "$base/api/domains/allow/exact")
      curl -s -m 5 -o /dev/null -X DELETE -H "X-FTL-SID: $sid" "$base/api/auth"
      case "$a" in *'"errors":[]'*) printf 'marked\tpi-hole-lists\n' ;; *) echo "Pi-hole refused the marker rule" >&2; rc=1 ;; esac
    else
      echo "no admin session" >&2; rc=1
    fi
    exit $rc ;;
  quiesce-agents)
    if [ "$plat" = macos ]; then
      for l in org.nice-dns.health org.nice-dns.bridge-eval org.nice-dns.health-bridges org.nice-dns.health-update; do
        if launchctl list "$l" >/dev/null 2>&1; then
          launchctl bootout "gui/$(id -u)/$l"; printf 'quiesced\t%s\trc=%s\n' "$l" "$?"
        else printf 'absent\t%s\n' "$l"; fi
      done
      launchctl list | awk '$3 ~ /^org\.nice-dns\./ { printf "loaded\t%s\n", $3 }'
    else
      for u in nice-dns-health.timer nice-dns-health-bridges.timer nice-dns-health-update.timer; do
        if systemctl --user is-active --quiet "$u"; then
          systemctl --user stop "$u"; printf 'quiesced\t%s\trc=%s\n' "$u" "$?"
        else printf 'absent\t%s\n' "$u"; fi
      done
      systemctl --user list-units --plain --no-legend --all 'nice-dns*' | awk '{ printf "unit\t%s\t%s\n", $1, $4 }'
    fi ;;
  resume-agents)
    if [ "$plat" = macos ]; then
      for l in org.nice-dns.health org.nice-dns.bridge-eval org.nice-dns.health-bridges org.nice-dns.health-update; do
        p="$HOME/Library/LaunchAgents/$l.plist"
        if [ ! -f "$p" ]; then printf 'absent\t%s\n' "$l"
        elif launchctl list "$l" </dev/null >/dev/null 2>&1; then printf 'loaded\t%s\n' "$l"
        else launchctl bootstrap "gui/$(id -u)" "$p" </dev/null; printf 'resumed\t%s\trc=%s\n' "$l" "$?"; fi
      done
    else
      for u in nice-dns-health.timer nice-dns-health-bridges.timer nice-dns-health-update.timer; do
        if ! systemctl --user cat "$u" </dev/null >/dev/null 2>&1; then printf 'absent\t%s\n' "$u"
        elif systemctl --user is-active --quiet "$u" </dev/null; then printf 'active\t%s\n' "$u"
        else systemctl --user start "$u" </dev/null; printf 'resumed\t%s\trc=%s\n' "$u" "$?"; fi
      done
    fi ;;
  build-proxy)
    c="$NICE_DNS_COMPONENT"
    [ "$plat" = macos ] && { homebrew_path; C=$(command -v container); }
    [ -s "${ND_PROXY_TGZ:-}" ] || { echo "build without the proxy source archive" >&2; exit 2; }
    cand="nice-dns-candidate/$c:$(printf '%s' "$NICE_DNS_SOURCE_SHA" | cut -c1-12)"
    [ "$plat" = linux ] && cand="localhost/$cand"
    pub="docker.io/sureserver/$c:latest"
    if [ "$plat" = macos ]; then
      printf 'previous\t%s\t%s\n' "$pub" "$(ctl image inspect "$pub" </dev/null 2>/dev/null | tr ',' '\n' | sed -n 's/.*"digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]*\)".*/\1/p' | head -1)"
      have() { ctl image inspect "$cand" </dev/null >/dev/null 2>&1; }
    else
      printf 'previous\t%s\t%s\n' "$pub" "$(podman image inspect "$pub" --format '{{.Id}}' 2>/dev/null)"
      have() { podman image exists "$cand"; }
    fi
    if have; then
      printf 'build\t%s\tcached\n' "$cand"
    else
      mac_room || exit 2
      w=$(mktemp -d "$HOME/.nice-dns-harness-build.XXXXXX") || exit 1
      trap 'rm -rf "$w"' EXIT
      tar -xzf "$ND_PROXY_TGZ" -C "$w" || exit 1
      rm -f "$ND_PROXY_TGZ"
      if [ "$plat" = macos ]; then
        # Apple's builder runs on the default network, and starting it wedges
        # dnsnet and with it the Mac's DNS (debug-monitor, 2026-09-24 and
        # 2026-09-25). So it gets its own resolver, a declared bootstrap
        # exception (PRIV-BOOTSTRAP-DECLARED: image pulls, never client
        # queries), and is stopped afterwards; recreate-proxy's
        # start-container run repairs the datapath.
        # The host's image service fetches the base images, and the wedge
        # takes the host's DNS too: pull them first, while it answers.
        : >"$w.log"
        for im in $(awk '$1 == "FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; break } }' "$w/Dockerfile" | sort -u); do
          case "$im" in */*) ;; *) im="docker.io/library/$im" ;; esac
          ctl image pull "$im" </dev/null >>"$w.log" 2>&1 || { tail -n 3 "$w.log"; echo "pull of $im failed" >&2; exit 1; }
        done
        ctl builder stop </dev/null >/dev/null 2>&1
        # A build that is cut (a dropped ssh session) still deletes the builder.
        trap 'ctl builder stop </dev/null >/dev/null 2>&1; ctl builder delete </dev/null >/dev/null 2>&1; rm -rf "$w"' EXIT
        trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 141' PIPE; trap 'exit 143' TERM
        ctl builder start --dns 1.1.1.1 </dev/null >>"$w.log" 2>&1
        (cd "$w" && ctl build --progress plain -t "$cand" .) </dev/null >>"$w.log" 2>&1
        rc=$?
        # Stopped and deleted: its cache grew to 4-11 GB per build and the mac
        # ran out of disk twice (2026-09-29, 2026-09-30); the next build
        # starts a fresh one.
        ctl builder stop </dev/null >/dev/null 2>&1; ctl builder delete </dev/null >/dev/null 2>&1
        trap 'rm -rf "$w"' EXIT
        printf 'builder\tstopped\n'
      else
        podman build --format docker -t "$cand" "$w" </dev/null >"$w.log" 2>&1
        rc=$?
      fi
      tail -n 5 "$w.log"; rm -f "$w.log"
      [ "$rc" -eq 0 ] || { echo "build of $cand failed" >&2; exit 1; }
      printf 'build\t%s\tbuilt\n' "$cand"
    fi
    if [ "$plat" = macos ]; then
      ctl image tag "$cand" "$pub" </dev/null || exit 1
      printf 'candidate\t%s\t%s\n' "$cand" "$(ctl image inspect "$pub" </dev/null 2>/dev/null | tr ',' '\n' | sed -n 's/.*"digest"[[:space:]]*:[[:space:]]*"\(sha256:[0-9a-f]*\)".*/\1/p' | head -1)"
    else
      podman tag "$cand" "$pub" || exit 1
      printf 'candidate\t%s\t%s\n' "$cand" "$(podman image inspect "$pub" --format '{{.Id}}')"
    fi ;;
  recreate-proxy)
    c="$NICE_DNS_COMPONENT"
    [ "$plat" = macos ] && homebrew_path
    before=$(started "$c")
    printf 'before\t%s\t%s\n' "$c" "${before:--}"
    if [ "$plat" = macos ]; then
      # Removing the proxy leaves the chain broken, so start-container.sh
      # takes its full recreate path (its fast path needs a healthy chain).
      ctl stop "$c" >/dev/null 2>&1; ctl delete "$c" >/dev/null 2>&1
      launchctl kickstart -k "gui/$(id -u)/org.nice-dns.start-container" || exit 1
    else
      systemctl --user restart "$c.service" || exit 1
    fi
    i=0
    while [ "$i" -lt 120 ]; do
      now=$(started "$c")
      if [ -n "$now" ] && [ "$now" != "$before" ]; then
        printf 'after\t%s\t%s\nimage\t%s\t%s\n' "$c" "$now" "$c" "$(image_of "$c")"
        exit 0
      fi
      sleep 5; i=$((i + 1))
    done
    echo "$c did not start again within 600 s" >&2
    exit 1 ;;
  install-controller)
    [ "$plat" = macos ] && homebrew_path
    [ -s "${ND_SOURCE_TGZ:-}" ] || { echo "install without the nice-dns source archive" >&2; exit 2; }
    w=$(mktemp -d "$HOME/.nice-dns-harness-ctl.XXXXXX") || exit 1
    trap 'rm -rf "$w"' EXIT
    tar -xzf "$ND_SOURCE_TGZ" -C "$w" || exit 1
    rm -f "$ND_SOURCE_TGZ"
    chmod -R go-w "$w"
    if [ "$NICE_DNS_MODE" = shadow ]; then bash "$w/health/nice-dns-health" install --shadow </dev/null 2>&1
    else bash "$w/health/nice-dns-health" install </dev/null 2>&1; fi
    rc=$?
    if [ "$plat" = macos ]; then r="$HOME/Library/Application Support/nice-dns-health/install.tsv"
    else r="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health/install.tsv"; fi
    sed 's/^/receipt	/' "$r" 2>/dev/null
    exit $rc ;;
  fault-route|heal-route)
    case "${NICE_DNS_MODE:-}" in tls-name|tls-control) tls_route; exit $? ;; esac
    c="$NICE_DNS_COMPONENT"
    running "$c" || { echo "$c is not running" >&2; exit 1; }
    case "$NICE_DNS_ROUTE" in
      cloudflare-onion) be=route_cloudflare_onion sv=onion port=18531 ;;
      cloudflare-exit) be=route_cloudflare_exit sv='cf1 cf2' port=18532 ;;
      quad9-exit) be=route_quad9_exit sv='q1 q2' port=18533 ;;
      *) echo "unknown route" >&2; exit 2 ;;
    esac
    if [ "$c" = tor-haproxy ]; then
      if [ "$NICE_DNS_OP" = fault-route ]; then verb=disable; else verb=enable; fi
      # Dead-man heal, started before the fault, whatever happens here.
      # (An if block: a backgrounded and-list runs in a subshell which
      # holds ssh's stdout until the timer ends.)
      if [ "$verb" = disable ]; then
        nohup sh -c 'sleep "$1"; shift; exec "$@"' nice-dns-route-watchdog "$NICE_DNS_FREEZE_MAX" \
          "$C" exec "$c" sh -c "for s in $sv; do printf 'enable server $be/%s\\n' \"\$s\" | socat -t 5 - UNIX-CONNECT:/tmp/haproxy.sock; done" </dev/null >/dev/null 2>&1 &
      else
        pkill -f nice-dns-route-watchdog 2>/dev/null
      fi
      for s in $sv; do
        ctl_exec "$c" sh -c 'printf "%s\n" "$1" | socat -t 5 - UNIX-CONNECT:/tmp/haproxy.sock' sh "$verb server $be/$s" || exit 1
      done
      ctl_exec "$c" sh -c 'printf "%s\n" "$1" | socat -t 5 - UNIX-CONNECT:/tmp/haproxy.sock' sh "show servers state $be" |
        awk -v b="$be" '$2 == b { printf "server\t%s/%s\tadmin=%s\n", b, $4, $7 }'
    else
      # The route's listener: the socat whose argv binds the port and whose
      # parent is not a socat (forked children share the argv).
      pid=$(ctl_exec "$c" sh -c 'for p in $(pgrep -x socat); do
          tr "\000" " " </proc/$p/cmdline | grep -q "TCP4-LISTEN:$1," || continue
          pp=$(awk "{ print \$4 }" /proc/$p/stat); [ "$(cat /proc/$pp/comm 2>/dev/null)" = socat ] || echo $p
        done' sh "$port")
      [ "$(printf '%s\n' "$pid" | grep -c '^[0-9][0-9]*$')" = 1 ] || { echo "expected one $port listener, got: $pid" >&2; exit 1; }
      if [ "$NICE_DNS_OP" = fault-route ]; then
        nohup sh -c 'sleep "$1"; "$2" exec "$3" kill -CONT "$4"' nice-dns-route-watchdog "$NICE_DNS_FREEZE_MAX" "$C" "$c" "$pid" </dev/null >/dev/null 2>&1 &
        ctl_exec "$c" kill -STOP "$pid" || exit 1
      else
        ctl_exec "$c" kill -CONT "$pid"; rc=$?
        pkill -f nice-dns-route-watchdog 2>/dev/null
        [ "$rc" -eq 0 ] || exit 1
      fi
      printf 'listener\t%s\tstate=%s\n' "$port" "$(ctl_exec "$c" awk '{ print $3 }' "/proc/$pid/stat")"
    fi ;;
  transport-report)
    identity
    printf 'section\ttransport\n'
    r=$(route_now); [ -n "$r" ] || r=$(printf 'unknown\t-')
    printf 'route\trunning\t%s\n' "$r"
    # TL-DNSSEC: Pi-hole never passes `ad` on, so validation is read at Unbound.
    for k in signed:cloudflare.com unsigned:neverssl.com bogus:dnssec-failed.org; do
      n=${k#*:}
      printf 'dnssec\tclient\t%s\t%s\t%s\n' "${k%%:*}" "$n" "$(dig "@${RESOLVER%#*}" -p "${RESOLVER#*#}" +time=10 +tries=1 +dnssec "$n" A </dev/null 2>/dev/null | dig_st)"
      printf 'dnssec\tunbound\t%s\t%s\t%s\n' "${k%%:*}" "$n" "$(ub_dig +time=10 +tries=1 +dnssec "$n" A 2>/dev/null | dig_st)"
    done
    # With checking disabled the bogus name's data must arrive, so its SERVFAIL
    # above is validation, not an outage.
    printf 'dnssec\tunbound\tbogus-cd\tdnssec-failed.org\t%s\n' "$(ub_dig +time=10 +tries=1 +cd dnssec-failed.org A 2>/dev/null | dig_st)"
    # TL-CONTROL: a TCP 8953 (0x22F9) listener anywhere in Unbound's network
    # namespace (on Linux, the pod's); unknown when the table cannot be read.
    l=$(ctl_exec unbound cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk '$1 == "sl" { seen = 1 } $4 == "0A" { p = $2; sub(/.*:/, "", p); if (toupper(p) == "22F9") n++ }
      END { print (!seen ? "unknown" : n ? "listening" : "none") }')
    printf 'control\ttcp_8953\t%s\n' "$l"
    ci=$(ctl_exec unbound cat /usr/share/nice-dns/control.conf 2>/dev/null | awk '$1 == "control-interface:" { print $2; exit }')
    printf 'control\tinterface\t%s\n' "${ci:--}"
    if [ -n "$ci" ] && ctl_exec unbound sh -c 'test -S "$1"' sh "$ci"; then s=unix; else s=absent; fi
    printf 'control\tsocket\t%s\n' "$s"
    if tlsu status >/dev/null 2>&1; then s=yes; else s=no; fi
    printf 'control\tanswers\t%s\n' "$s" ;;
  thaw-on-request)
    c="$NICE_DNS_COMPONENT"; i=0
    while [ "$i" -lt "$NICE_DNS_FREEZE_MAX" ]; do
      # The image claims a request (tor-restart-request -> tor-restart-pending)
      # before it sends TERM; a frozen tor holds that TERM until it is thawed.
      if ctl_exec "$c" sh -c 'test -e /app/data/control/tor-restart-pending || test -e /app/data/control/tor-restart-request' 2>/dev/null; then
        ctl_exec "$c" pkill -CONT -x tor
        pkill -f nice-dns-freeze-watchdog 2>/dev/null
        printf 'thawed\t%s\n' "$i"
        exit 0
      fi
      sleep 1; i=$((i + 1))
    done
    ctl_exec "$c" pkill -CONT -x tor
    echo "no restart request in $c within ${NICE_DNS_FREEZE_MAX}s; thawed anyway" >&2
    exit 1 ;;
  wedge-runtime)
    if [ "$plat" = macos ]; then
      homebrew_path
      # Any container on the default network; the image is one the proxy
      # build pulled (alpine), run for at most the freeze maximum.
      ctl run -d --name nice-dns-wedge docker.io/library/alpine:3.23.4 sleep "$NICE_DNS_FREEZE_MAX" </dev/null || exit 1
    else
      systemctl --user stop pi-hole.service || exit 1
    fi
    printf 'wedged\t%s\n' "$(date +%s)" ;;
  heal-runtime)
    if [ "$plat" = macos ]; then
      homebrew_path
      ctl delete --force nice-dns-wedge >/dev/null 2>&1
    fi
    printf 'healed\t%s\n' "$(date +%s)" ;;
  bridges-refresh)
    [ "$plat" = macos ] && homebrew_path
    t=$(health_tool) || { echo "no installed controller" >&2; exit 1; }
    o=$(mktemp "${TMPDIR:-/tmp}/nd-br.XXXXXX") || exit 1
    "$t" bridges-refresh </dev/null >"$o" 2>&1; rc=$?
    redact <"$o"; rm -f "$o"
    exit "$rc" ;;
  capture-dns)
    # Sub-plan 5 Task 2.1 (PRIV-NO-DIRECT, PRIV-BOOTSTRAP-DECLARED): tcpdump on
    # the default-route interface of each address family, ports 53 and 853,
    # while NICE_DNS_COUNT A and AAAA queries for fresh probe names go through
    # the client resolver and the installed controller refreshes the bridge
    # pool once (bridge-eval's own bootstrap lookups are the declared
    # exception). One row per captured packet: interface, direction, peer,
    # port, query name; a name is printed only when it is a probe name or the
    # declared bootstrap name, any other as <other> (no query history).
    [ "$plat" = macos ] && homebrew_path
    if [ "$plat" = macos ]; then
      i4=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2 }')
      i6=$(route -n get -inet6 default 2>/dev/null | awk '/interface:/ { print $2 }')
    else
      i4=$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
      i6=$(ip -6 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
    fi
    printf 'interface\tipv4\t%s\ninterface\tipv6\t%s\n' "${i4:--}" "${i6:--}"
    [ -n "$i4$i6" ] || { echo "no default route" >&2; exit 2; }
    w=$(mktemp -d "${TMPDIR:-/tmp}/nd-cap.XXXXXX") || exit 1
    trap 'for f in $ifs; do sudo -n pkill -INT -f "tcpdump -i $f -nn -U -s 0 -w $w/" 2>/dev/null; done; sleep 1; rm -rf "$w"' EXIT
    ifs=$(printf '%s\n%s\n' "$i4" "$i6" | grep . | sort -u)
    for f in $ifs; do
      # The error file is the user's (its directory is); sudo covers tcpdump only.
      { sudo -n tcpdump -i "$f" -nn -U -s 0 -w "$w/$f.pcap" 'port 53 or port 853' </dev/null; } >"$w/$f.err" 2>&1 &
    done
    sleep 3
    for f in $ifs; do
      pgrep -f "tcpdump -i $f -nn -U -s 0 -w $w/" >/dev/null || { echo "tcpdump on $f did not start: $(cat "$w/$f.err")" >&2; exit 2; }
    done
    # The capture's positive control: one deliberate direct query for a
    # canary name, which the capture must see leave the host.
    q="ndcanary$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n').example.com"
    r=$(dig +time=3 +tries=1 @9.9.9.9 "$q" A </dev/null 2>/dev/null | sed -n 's/.*status: \([A-Z]*\),.*/\1/p' | head -n 1)
    printf 'canary\t%s\t9.9.9.9\t%s\n' "$q" "${r:-timeout}"
    n=0
    while [ "$n" -lt "$NICE_DNS_COUNT" ]; do
      n=$((n + 1))
      for t in A AAAA; do
        q="nd$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n').example.com"
        r=$(dig +time=5 +tries=1 -p "${RESOLVER#*#}" "@${RESOLVER%#*}" "$q" "$t" </dev/null 2>/dev/null |
          sed -n 's/.*status: \([A-Z]*\),.*/\1/p' | head -n 1)
        printf 'query\t%s\t%s\t%s\n' "$t" "$q" "${r:-timeout}"
      done
    done
    if t=$(health_tool); then
      o=$("$t" bridges-refresh </dev/null 2>&1); rc=$?
      printf 'bridges_refresh\t%s\t%s\n' "$rc" "$(printf '%s\n' "$o" | awk -F '\t' '$1 == "result" { print $2; exit }')"
    else
      printf 'bridges_refresh\tno-controller\n'
    fi
    sleep 5
    for f in $ifs; do sudo -n pkill -INT -f "tcpdump -i $f -nn -U -s 0 -w $w/" 2>/dev/null; done
    sleep 2
    for f in $ifs; do
      sudo -n tcpdump -nn -r "$w/$f.pcap" 2>/dev/null | awk -v i="$f" -F ' ' '
        $2 != "IP" && $2 != "IP6" { next }
        {
          src = $3; dst = $5; sub(/:$/, "", dst)
          sp = src; sub(/.*\./, "", sp); dp = dst; sub(/.*\./, "", dp)
          sh = src; sub(/\.[^.]*$/, "", sh); dh = dst; sub(/\.[^.]*$/, "", dh)
          if (dp == 53 || dp == 853) { dir = "out"; peer = dh; port = dp } else { dir = "in"; peer = sh; port = sp }
          name = "-"
          # The question type ends in "?": A?, HTTPS?, or an unknown one as
          # Type65? (letters and digits, either case).
          for (k = 6; k < NF; k++) if ($k ~ /^[A-Za-z0-9]+\?$/) { name = $(k + 1); break }
          sub(/\.$/, "", name)
          if (name != "-" && name != "bridges.torproject.org" && name !~ /^nd(canary)?[0-9a-f]+\.example\.com$/) name = "<other>"
          print "packet\t" i "\t" dir "\t" peer "\t" port "\t" name
        }'
      printf 'captured\t%s\t%s\n' "$f" "$(sudo -n tcpdump -nn -r "$w/$f.pcap" 2>/dev/null | grep -c .)"
    done ;;
  fault-network)
    # Sub-plan 5 Task 2.1 (FQ-NETWORK-LOSS): every outbound packet to a
    # non-private, non-loopback address is dropped (the LAN, and with it this
    # session, stays up); each attempted DNS destination (ports 53 and 853)
    # is recorded. A restore is scheduled before the fault: it lifts it after
    # NICE_DNS_FREEZE_MAX seconds whatever happens to this session.
    if [ "$plat" = linux ]; then
      nft=$(command -v nft) || { echo "nft is missing" >&2; exit 2; }
      sudo -n "$nft" list table inet nd_fault >/dev/null 2>&1 && { echo "a network fault is already in place" >&2; exit 2; }
      sudo -n systemd-run --quiet --unit "nd-fault-restore-$$" --on-active="$NICE_DNS_FREEZE_MAX" "$nft" delete table inet nd_fault \
        </dev/null || { echo "cannot schedule the restore" >&2; exit 2; }
      printf '%s\n' 'table inet nd_fault {' \
        ' set seen4 { type ipv4_addr . inet_service; flags dynamic; }' \
        ' set seen6 { type ipv6_addr . inet_service; flags dynamic; }' \
        ' chain out {' \
        '  type filter hook output priority -10; policy accept;' \
        '  oifname "lo" accept' \
        '  ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 127.0.0.0/8, 169.254.0.0/16 } accept' \
        '  ip6 daddr { ::1, fe80::/10, fc00::/7 } accept' \
        '  meta nfproto ipv4 meta l4proto { tcp, udp } th dport { 53, 853 } add @seen4 { ip daddr . th dport } counter' \
        '  meta nfproto ipv6 meta l4proto { tcp, udp } th dport { 53, 853 } add @seen6 { ip6 daddr . th dport } counter' \
        '  counter drop' \
        ' }' '}' | sudo -n "$nft" -f - || { sudo -n systemctl stop "nd-fault-restore-$$.timer" 2>/dev/null; echo "cannot load the fault" >&2; exit 2; }
      printf 'restore_unit\tnd-fault-restore-%s\n' "$$"
      if timeout 4 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null; then
        sudo -n "$nft" delete table inet nd_fault; sudo -n systemctl stop "nd-fault-restore-$$.timer" 2>/dev/null
        echo "the fault is not effective (1.1.1.1:443 still connects); lifted" >&2; exit 2
      fi
    else
      a=com.apple/250.NiceDnsFault
      tok=$(sudo -n pfctl -E 2>&1 | sed -n 's/^Token : //p')
      [ -n "$tok" ] || { echo "cannot enable pf" >&2; exit 2; }
      printf '%s\n' "$tok" >"$HOME/.nice-dns-netfault-token"
      sudo -n ifconfig pflog0 create 2>/dev/null
      nohup sh -c 'sleep "$1"; sudo -n pfctl -a "$2" -F all; sudo -n pfctl -X "$3"; sudo -n pkill -f "tcpdump -i pflog0 -nn -l -w $4"' \
        nice-dns-netfault-watchdog "$NICE_DNS_FREEZE_MAX" "$a" "$tok" "$HOME/.nice-dns-netfault.pcap" </dev/null >/dev/null 2>&1 &
      sudo -n tcpdump -i pflog0 -nn -l -w "$HOME/.nice-dns-netfault.pcap" </dev/null >/dev/null 2>&1 &
      printf '%s\n' 'table <ndpriv> const { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 127.0.0.0/8, 169.254.0.0/16 }' \
        'table <ndpriv6> const { ::1, fe80::/10, fc00::/7 }' \
        'block drop out log quick inet proto { tcp, udp } to ! <ndpriv> port { 53, 853 }' \
        'block drop out quick inet to ! <ndpriv>' \
        'block drop out log quick inet6 proto { tcp, udp } to ! <ndpriv6> port { 53, 853 }' \
        'block drop out quick inet6 to ! <ndpriv6>' | sudo -n pfctl -a "$a" -f - 2>/dev/null \
        || { sudo -n pfctl -X "$tok"; echo "cannot load the fault" >&2; exit 2; }
      # The containers reach the internet through pf's NAT (Internet
      # Sharing), and a packet that matches an existing state skips the
      # rules: Tor's open circuits outlived the block (mac 2026-10-02). Kill
      # the states the container subnet holds; their next packets meet it.
      sudo -n pfctl -k 172.31.240.248/29 </dev/null >/dev/null 2>&1
      printf 'dnsnet_states_after_kill\t%s\n' "$(sudo -n pfctl -ss 2>/dev/null | grep -c '172\.31\.240\.')"
      if nc -z -G 4 1.1.1.1 443 </dev/null >/dev/null 2>&1; then
        sudo -n pfctl -a "$a" -F all; sudo -n pfctl -X "$tok"; pkill -f nice-dns-netfault-watchdog
        echo "the fault is not effective (1.1.1.1:443 still connects); lifted" >&2; exit 2
      fi
    fi
    # The recording's positive control: one deliberate direct query, which
    # the fault must drop and record (149.112.112.112 is no bootstrap resolver).
    dig +time=2 +tries=1 @149.112.112.112 "ndcanary$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n').example.com" A </dev/null >/dev/null 2>&1
    printf 'canary\t149.112.112.112\t53\n'
    printf 'fault\tin-place\nstarted_utc\t%s\nrestore_after_s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$NICE_DNS_FREEZE_MAX" ;;
  heal-network)
    # Reports each DNS destination the fault dropped, lifts it and cancels
    # the scheduled restore. Safe to call when nothing is in place.
    if [ "$plat" = linux ]; then
      nft=$(command -v nft) || { echo "nft is missing" >&2; exit 2; }
      if sudo -n "$nft" list table inet nd_fault >/dev/null 2>&1; then
        for s in seen4 seen6; do
          sudo -n "$nft" list set inet nd_fault "$s" 2>/dev/null | tr -d '\n' | sed -n 's/.*elements = { \(.*\) }.*/\1/p' |
            tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep . | awk -F ' . ' '{ print "dns_attempt\t" $1 "\t" $2 }'
        done
        sudo -n "$nft" delete table inet nd_fault || exit 1
      fi
      sudo -n systemctl stop 'nd-fault-restore-*.timer' </dev/null 2>/dev/null
    else
      a=com.apple/250.NiceDnsFault
      sudo -n pkill -INT -f "tcpdump -i pflog0 -nn -l -w $HOME/.nice-dns-netfault.pcap" 2>/dev/null; sleep 1
      if [ -f "$HOME/.nice-dns-netfault.pcap" ]; then
        sudo -n tcpdump -nn -r "$HOME/.nice-dns-netfault.pcap" 2>/dev/null | awk '
          { for (k = 1; k < NF; k++) if ($k == ">") { d = $(k + 1); sub(/:$/, "", d); p = d; sub(/.*\./, "", p); sub(/\.[^.]*$/, "", d);
              if (p == 53 || p == 853) print "dns_attempt\t" d "\t" p; break } }' | sort -u
        sudo -n rm -f "$HOME/.nice-dns-netfault.pcap"
      fi
      sudo -n pfctl -a "$a" -F all 2>/dev/null
      [ -f "$HOME/.nice-dns-netfault-token" ] && sudo -n pfctl -X "$(cat "$HOME/.nice-dns-netfault-token")" 2>/dev/null
      rm -f "$HOME/.nice-dns-netfault-token"
      pkill -f nice-dns-netfault-watchdog 2>/dev/null
    fi
    printf 'fault\tlifted\nhealed_utc\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ;;
  set-tunables)
    if [ "$plat" = macos ]; then f="$HOME/Library/Application Support/nice-dns-health/tunables.tsv"
    else f="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health/tunables.tsv"; fi
    [ -d "$(dirname "$f")" ] || { echo "no installed controller at $(dirname "$f")" >&2; exit 1; }
    if [ "$NICE_DNS_MODE" = fast ]; then
      (umask 077 && printf 'ND_POLICY_STARTUP_S\t30\nND_POLICY_GRACE_S\t30\nND_POLICY_COOLDOWN_S\t30\n' >"$f") || exit 1
    else
      rm -f "$f"
    fi
    printf 'tunables\t%s\n' "$NICE_DNS_MODE" ;;
  install-agent)
    if [ "$plat" != macos ]; then echo "install-agent is for macOS targets" >&2; exit 2; fi
    [ -s "${ND_SOURCE_TGZ:-}" ] || { echo "install-agent without the nice-dns source archive" >&2; exit 2; }
    w=$(mktemp -d "$HOME/.nice-dns-harness-agent.XXXXXX") || exit 1
    trap 'rm -rf "$w"' EXIT
    tar -xzf "$ND_SOURCE_TGZ" -C "$w" mac/start-container.sh mac/start-container-root.sh || exit 1
    rm -f "$ND_SOURCE_TGZ"
    sudo -n install -m 755 "$w/mac/start-container.sh" /usr/local/sbin/start-container.sh || exit 1
    sudo -n install -m 755 "$w/mac/start-container-root.sh" /usr/local/sbin/start-container-root.sh || exit 1
    printf 'agent\t%s\n' "$(shasum -a 256 /usr/local/sbin/start-container.sh | cut -d' ' -f1)"
    printf 'root_helper\t%s\n' "$(shasum -a 256 /usr/local/sbin/start-container-root.sh | cut -d' ' -f1)"
    # The pin as the agent makes it (the sudoers rule allows post), so the
    # helper's host-side state (Sub-plan 5 Task 2.1: the scoped-DNS block)
    # is in place now rather than at the next stack rebuild.
    sudo -n /usr/local/sbin/start-container-root.sh post </dev/null >&2 || exit 1
    printf 'post\tdone\n' ;;
  prune-generations)
    # A macOS install keeps every generation's images (and a pre-<gen>
    # rollback tag), and builds leave the builder's cache: the eight-cell
    # dry run of 2026-10-06 stopped at 17 GiB free after one hardened
    # install (BL-024). Keeps the newest generation and its pre-<gen> tags
    # (lib/install.sh:647: the images it replaced, its rollback), every image
    # a container uses, vminit and the candidate proxies; deletes every older
    # generation's tags by name (keeping two still left 18 GiB, live dry run
    # 20261006T074514Z-6a0e481e: each generation carries a pre- copy), then
    # dangling images only (never prune --all: it takes vminit), then the
    # builder and its cache. Linux has room: nothing to do.
    if [ "$plat" != macos ]; then printf 'pruned\t0\nreason\tnot-needed\n'; exit 0; fi
    homebrew_path
    k0=$(df -k "$HOME" | awk 'NR == 2 { print $4 }')
    used=$(ctl list --all 2>/dev/null | awk 'NR > 1 { print $2 }' | LC_ALL=C sort -u)
    gens=$(ctl image ls | awk 'NR > 1 { t = $2; sub(/^pre-/, "", t); if (t ~ /^[0-9]+T[0-9]+Z-[a-z0-9]+$/) print t }' | LC_ALL=C sort -u)
    keep=$(printf '%s\n' "$gens" | tail -n 1)
    n=0
    for ref in $(ctl image ls | awk 'NR > 1 { print $1 ":" $2 }'); do
      t=${ref##*:}; t=${t#pre-}
      printf '%s\n' "$gens" | grep -qxF "$t" || continue
      printf '%s\n' "$keep" | grep -qxF "$t" && continue
      printf '%s\n' "$used" | grep -qE "(^|/)$(printf '%s' "$ref" | sed 's/[.[\*^$/]/\\&/g')\$" && continue
      if ctl image delete "$ref" >/dev/null 2>&1; then n=$((n + 1)); fi
    done
    ctl image prune >/dev/null 2>&1 || true
    ctl builder stop >/dev/null 2>&1 || true
    ctl builder delete >/dev/null 2>&1 || true
    ctl image ls | grep -q '^ghcr.io/apple/containerization/vminit ' || { echo "vminit is gone after the prune" >&2; exit 1; }
    k1=$(df -k "$HOME" | awk 'NR == 2 { print $4 }')
    printf 'pruned\t%s\nkept_generations\t%s\nfree_gib_before\t%s\nfree_gib_after\t%s\n' "$n" "$(printf '%s' "$keep" | tr '\n' ' ')" "$((k0 / 1048576))" "$((k1 / 1048576))" ;;
  hold-bridge-refresh)
    if [ "$plat" = macos ]; then st="$HOME/Library/Application Support/nice-dns/controller"
    else st="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/controller"; fi
    if [ ! -d "$st" ] || [ -L "$st" ]; then echo "no controller state directory at $st" >&2; exit 1; fi
    (umask 077 && date +%s >"$st/bridges.last") || exit 1
    printf 'held\t%s\n' "$(cat "$st/bridges.last")" ;;
  controller-report)
    [ "$plat" = macos ] && homebrew_path
    if [ "$plat" = macos ]; then
      data="$HOME/Library/Application Support/nice-dns-health"; st="$HOME/Library/Application Support/nice-dns/controller"
      lg="$HOME/Library/Logs/nice-dns-health/health.log"
    else
      data="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health"; st="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/controller"
      lg="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/health.log"
    fi
    {
      identity
      printf 'now\t%s\n' "$(date +%s)"
      printf 'section\tinstall\n'; cat "$data/install.tsv" 2>/dev/null
      printf 'section\tticks\n'; grep -E ' (TICK|controller) ' "$lg" 2>/dev/null | tail -n 400
      printf 'section\tstate-active\n'; cat "$st/state.tsv" 2>/dev/null
      printf 'section\tstate-shadow\n'; cat "$st/shadow/state.tsv" 2>/dev/null
      printf 'section\tjournal-active\n'; tail -n 200 "$st/recovery.tsv" 2>/dev/null
      printf 'section\tjournal-shadow\n'; tail -n 200 "$st/shadow/recovery.tsv" 2>/dev/null
      printf 'section\tbridges\n'
      bf="${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns/bridges.env"
      bl=$(grep -E '^BRIDGE[0-9]+=obfs4 [0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{1,5} [0-9A-F]{40} cert=[A-Za-z0-9+/=]+ iat-mode=[0-2]$' "$bf" 2>/dev/null | sed 's/^BRIDGE[0-9]*=//' | LC_ALL=C sort -u)
      if [ -n "$bl" ]; then printf 'set\t%s\t%s\n' "$(printf '%s\n' "$bl" | grep -c .)" "$(printf '%s\n' "$bl" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"
      else printf 'set\t0\tnone\n'; fi
      printf 'section\tproxy\n'
      for c in tor-haproxy tor-socat; do
        running "$c" || continue
        printf 'proxy\t%s\t%s\t%s\n' "$c" "$(started "$c")" "$(image_of "$c")"
        printf 'tor_state\t%s\n' "$(tor_states "$c")"
      done
      printf 'section\tsummary\n'
      if running tor-haproxy; then
        if [ "$plat" = macos ]; then ctl logs tor-haproxy 2>/dev/null; else ctl logs tor-haproxy 2>&1; fi | grep '^backends ' >"${TMPDIR:-/tmp}/nd-sum.$$"
        printf 'count\t%s\n' "$(grep -c . "${TMPDIR:-/tmp}/nd-sum.$$")"
        tail -n 3 "${TMPDIR:-/tmp}/nd-sum.$$" | sed 's/^/line	/'
        rm -f "${TMPDIR:-/tmp}/nd-sum.$$"
      fi
      printf 'section\tpower\n'
      # macOS: Sleep entries of the power log (pmset's "Sleep Count" stayed 0
      # across a logged sleep on the target, 2026-09-26).
      if [ "$plat" = macos ]; then printf 'sleeps\t%s\n' "$(pmset -g log 2>/dev/null | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} [+-][0-9]{4} Sleep ')"
      else printf 'sleeps\t%s\n' "$(cat /sys/power/suspend_stats/success 2>/dev/null)"; fi
      printf 'section\tobserve\n'
      if t=$(health_tool); then "$t" observe </dev/null 2>&1; fi
    } | redact ;;
  freeze-unbound)
    [ "$plat" = macos ] && homebrew_path
    running unbound || { echo "unbound is not running" >&2; exit 1; }
    [ "$(ctl_exec unbound pgrep -x unbound | grep -c .)" = 1 ] || { echo "expected exactly one unbound process" >&2; exit 1; }
    nohup sh -c 'sleep "$1"; "$2" exec unbound pkill -CONT -x unbound' nice-dns-unbound-watchdog \
      "$NICE_DNS_FREEZE_MAX" "$C" </dev/null >/dev/null 2>&1 &
    ctl_exec unbound pkill -STOP -x unbound || exit 1
    s=$(ctl_exec unbound sh -c 'awk "{ print \$3 }" /proc/$(pgrep -x unbound)/stat')
    printf 'unbound_state\t%s\n' "$s"
    [ "$s" = T ] ;;
  thaw-unbound)
    [ "$plat" = macos ] && homebrew_path
    # No container means nothing is frozen. A failed thaw keeps the timer, the
    # only other thing that would ever thaw it.
    if running unbound && ! ctl_exec unbound pkill -CONT -x unbound; then
      echo "could not thaw unbound; its timer stays armed" >&2
      exit 1
    fi
    pkill -f nice-dns-unbound-watchdog 2>/dev/null
    printf 'thawed\n' ;;
  stop-proxy)
    if [ "$plat" = macos ]; then homebrew_path; ctl stop "$NICE_DNS_COMPONENT"
    else systemctl --user stop "$NICE_DNS_COMPONENT.service"; fi ;;
  fresh-name)
    identity
    n="nd-cr-$(date +%s)-$$.example.com"
    st=$(dig "@${RESOLVER%#*}" -p "${RESOLVER#*#}" +time=10 +tries=1 "$n" A 2>/dev/null | awk '/status:/ { sub(/,.*/, "", $6); print $6; exit }')
    printf 'fresh_name\t%s\t%s\n' "$n" "${st:-timeout}" ;;
  command)
    [ "$plat" = macos ] && homebrew_path
    cli="$HOME/.local/bin/nice-dns"
    set -- "$NICE_DNS_MODE"
    case "$NICE_DNS_MODE" in
      install)
        mac_room || exit 2
        [ -s "${ND_SOURCE_TGZ:-}" ] || { echo "install without the nice-dns source archive" >&2; exit 2; }
        w=$(mktemp -d "$HOME/.nice-dns-harness-install.XXXXXX") || exit 1
        trap 'rm -rf "$w"' EXIT
        mkdir "$w/nice-dns" && tar -xzf "$ND_SOURCE_TGZ" -C "$w/nice-dns" || exit 1
        rm -f "$ND_SOURCE_TGZ"
        cli="$w/nice-dns/nice-dns"
        set -- install "$NICE_DNS_PROXY" ;;
      install-git)
        [ -s "${ND_GIT_BUNDLE:-}" ] || { echo "install-git without the nice-dns bundle" >&2; exit 2; }
        trap 'rm -f "$ND_GIT_BUNDLE"' EXIT
        mac_room || exit 2
        w=$(mktemp -d "$HOME/.nice-dns-harness-install.XXXXXX") || exit 1
        trap 'rm -rf "$w"; rm -f "$ND_GIT_BUNDLE"' EXIT
        git clone -q "$ND_GIT_BUNDLE" "$w/nice-dns" </dev/null || exit 1
        rm -f "$ND_GIT_BUNDLE"
        [ "$(git -C "$w/nice-dns" rev-parse HEAD)" = "$NICE_DNS_SOURCE_SHA" ] || { echo "the bundle's HEAD is not $NICE_DNS_SOURCE_SHA" >&2; exit 2; }
        cli="$w/nice-dns/nice-dns"
        set -- install "$NICE_DNS_PROXY" ;;
      reinstall|reinstall-helper) mac_room || exit 2; set -- reinstall --local ;;
      reinstall-cell) mac_room || exit 2; set -- reinstall --local "$NICE_DNS_PROXY" "--$NICE_DNS_PIHOLE" ;;
      switch-proxy-haproxy|switch-proxy-socat|switch-pihole-standard|switch-pihole-hardened)
        mac_room || exit 2
        m="${NICE_DNS_MODE#switch-}"; set -- switch "${m%%-*}" "${m#*-}" ;;
      uninstall-helper) set -- uninstall ;;
      bridges-on|bridges-off) set -- bridges "${NICE_DNS_MODE#bridges-}" ;;
      status) set -- status --tsv ;;
    esac
    # The -helper modes (Sub-plan 5 Task 2.6): the command runs with a sudo
    # first on its PATH that logs its arguments and fails, so it succeeds only
    # if no root step needed sudo, i.e. every one went through nice-dns-helper.
    p="$PATH" sd=""
    case "$NICE_DNS_MODE" in *-helper)
      sd=$(mktemp -d "${TMPDIR:-/tmp}/nd-nosudo.XXXXXX") || exit 1
      printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/calls"\nexit 1\n' "$sd" >"$sd/sudo"; chmod 755 "$sd/sudo"; : >"$sd/calls"
      p="$sd:$PATH" ;;
    esac
    t0=$(date +%s)
    printf 'command\t%s\t%s\nstarted_utc\t%s\n' "$cli" "$*" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [ "$plat" = macos ]; then
      sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" env HOME="$HOME" PATH="$p" bash "$cli" "$@" </dev/null 2>&1
    else
      PATH="$p" bash "$cli" "$@" </dev/null 2>&1
    fi
    rc=$?
    printf 'finished_utc\t%s\ncommand_exit\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc"
    if [ -n "$sd" ]; then
      printf 'sudo_calls\t%s\nsudo_root_ops\t%s\n' "$(grep -c . "$sd/calls")" "$(grep -c root-ops "$sd/calls")"
      sed 's/^/sudo_call\t/' "$sd/calls"
      rm -rf "$sd"
      if [ "$plat" = linux ]; then
        # pkexec's own log of each program it ran (the helper, and its verb).
        journalctl _COMM=pkexec --since "@$t0" -o cat </dev/null 2>/dev/null |
          sed -n 's/.*COMMAND=\(.*\)\]$/pkexec\t\1/p'
      fi
    fi
    exit $rc ;;
  command-report)
    [ "$plat" = macos ] && homebrew_path
    {
      identity
      printf 'now\t%s\n' "$(date +%s)"
      printf 'section\tstarts\n'
      for c in pi-hole unbound tor-haproxy tor-socat; do
        s=$(started "$c")
        [ -n "$s" ] && running "$c" && printf 'start\t%s\t%s\n' "$c" "$s"
      done
      printf 'section\tcommand\n'
      if [ -x "$HOME/.local/bin/nice-dns" ]; then printf 'command\tpresent\n'; else printf 'command\tabsent\n'; fi
      if [ -e "$HOME/.local/share/nice-dns/source" ]; then printf 'source\tpresent\n'; else printf 'source\tabsent\n'; fi
      # listing: each list's exit, so an empty section can be told from one
      # that could not be read.
      printf 'section\timages\n'
      if [ "$plat" = macos ]; then
        l=$(ctl image list 2>/dev/null); lrc=$?
        printf '%s\n' "$l" | awk 'NR > 1 && NF { print "image\t" $1 ":" $2 }'
      else
        l=$(ctl images --format '{{.Repository}}:{{.Tag}} {{.Digest}}' 2>/dev/null); lrc=$?
        printf '%s\n' "$l" | awk 'NF { print "image\t" $1 "\t" $2 }'
      fi
      irc=$lrc
      printf 'section\tquadlets\n'
      if [ "$plat" = linux ]; then
        for f in "$HOME/.config/containers/systemd/"*; do
          [ -e "$f" ] || continue
          printf 'quadlet\t%s\n' "$(basename "$f")"
        done
      fi
      printf 'section\tagents\n'
      if [ "$plat" = macos ]; then
        for f in "$HOME/Library/LaunchAgents/"org.nice-dns.*; do
          [ -e "$f" ] && printf 'agent_file\t%s\n' "$(basename "$f")"
        done
        l=$(launchctl list 2>/dev/null); lrc=$?
        printf '%s\n' "$l" | awk '$3 ~ /^org\.nice-dns\./ { print "agent_loaded\t" $3 }'
      fi
      printf 'section\tunits\n'
      if [ "$plat" = linux ]; then
        l=$(systemctl --user list-units --plain --no-legend --all 'pi-hole*' 'unbound*' 'tor-*' 'nice-dns*' 2>/dev/null); lrc=$?
        printf '%s\n' "$l" | awk 'NF { print "unit\t" $1 "\t" $3 "\t" $4 }'
      fi
      printf 'section\tlisting\nlisting\timages\t%s\nlisting\tschedules\t%s\n' "$irc" "$lrc"
      printf 'section\tsbin\n'
      if [ "$plat" = macos ]; then
        for f in /usr/local/sbin/start-container* /usr/local/sbin/nice-dns-*; do
          [ -e "$f" ] && printf 'sbin\t%s\n' "$(basename "$f")"
        done
      fi
    } | redact ;;
  freeze-service|thaw-service)
    [ "$plat" = macos ] && homebrew_path
    c="$NICE_DNS_COMPONENT"
    case "$c" in pi-hole) p=pihole-FTL ;; unbound) p=unbound ;; *) echo "no service process for $c" >&2; exit 2 ;; esac
    if [ "$NICE_DNS_OP" = thaw-service ]; then
      # No container means nothing is frozen. A failed thaw keeps the timer,
      # the only other thing that would ever thaw it.
      # A container restarted since the freeze may not run $p yet: nothing
      # of it is stopped, so that counts as thawed.
      if running "$c" && ctl_exec "$c" pgrep -x "$p" >/dev/null && ! ctl_exec "$c" pkill -CONT -x "$p"; then
        echo "could not thaw $p in $c; its timer stays armed" >&2
        exit 1
      fi
      pkill -f "nice-dns-service-watchdog $c" 2>/dev/null
      printf 'thawed\t%s\n' "$c"
      exit 0
    fi
    running "$c" || { echo "$c is not running" >&2; exit 1; }
    [ "$(ctl_exec "$c" pgrep -x "$p" | grep -c .)" = 1 ] || { echo "expected exactly one $p in $c" >&2; exit 1; }
    # Dead-man thaw, started before the freeze.
    nohup sh -c 'sleep "$1"; "$2" exec "$3" pkill -CONT -x "$4"' "nice-dns-service-watchdog $c" \
      "$NICE_DNS_FREEZE_MAX" "$C" "$c" "$p" </dev/null >/dev/null 2>&1 &
    ctl_exec "$c" pkill -STOP -x "$p" || exit 1
    s=$(ctl_exec "$c" sh -c "awk '{ print \$3 }' /proc/\$(pgrep -x $p)/stat")
    printf 'service_state\t%s\t%s\n' "$c" "$s"
    [ "$s" = T ] ;;
  pause-container|unpause-container)
    [ "$plat" = linux ] || { echo "Apple container has no pause" >&2; exit 2; }
    c="$NICE_DNS_COMPONENT"
    if [ "$NICE_DNS_OP" = unpause-container ]; then
      st=$(ctl inspect "$c" --format '{{.State.Status}}' 2>/dev/null)
      if [ "$st" = paused ] && ! ctl unpause "$c" >/dev/null; then
        echo "could not unpause $c; its timer stays armed" >&2
        exit 1
      fi
      pkill -f "nice-dns-pause-watchdog $c" 2>/dev/null
      printf 'unpaused\t%s\t%s\n' "$c" "${st:-absent}"
      exit 0
    fi
    running "$c" || { echo "$c is not running" >&2; exit 1; }
    nohup sh -c 'sleep "$1"; "$2" unpause "$3"' "nice-dns-pause-watchdog $c" \
      "$NICE_DNS_FREEZE_MAX" "$C" "$c" </dev/null >/dev/null 2>&1 &
    ctl pause "$c" >/dev/null || exit 1
    st=$(ctl inspect "$c" --format '{{.State.Status}}')
    printf 'container_state\t%s\t%s\n' "$c" "$st"
    [ "$st" = paused ] ;;
  stop-container|start-container)
    v="${NICE_DNS_OP%-container}"
    if [ "$plat" = macos ]; then homebrew_path; ctl "$v" "$NICE_DNS_COMPONENT" </dev/null
    else systemctl --user "$v" "$NICE_DNS_COMPONENT.service"; fi ;;
  crash-container)
    [ "$plat" = linux ] || { echo "crash-container is Linux-only" >&2; exit 2; }
    c="$NICE_DNS_COMPONENT" f="$HOME/.nice-dns-crash.tsv"
    running "$c" || { echo "$c is not running" >&2; exit 1; }
    pgrep -f nice-dns-crash-sequence >/dev/null && { echo "a crash sequence is already running" >&2; exit 1; }
    printf 'started\t%s\ncomponent\t%s\ntimes\t%s\nevery\t%s\nnrestarts_before\t%s\n' "$(date +%s)" "$c" \
      "$NICE_DNS_TIMES" "$NICE_DNS_EVERY" "$(systemctl --user show -p NRestarts --value "$c.service")" >"$f"
    # Each ABRT waits until the container runs again, then --every seconds.
    # The sequence ends by itself at NICE_DNS_FREEZE_MAX whatever happens here.
    nohup sh -c '
      c=$1 n=$2 every=$3 f=$5 end=$(( $(date +%s) + $4 )) i=0 last=-1
      nr() { systemctl --user show -p NRestarts --value "$c.service" 2>/dev/null; }
      while [ "$i" -lt "$n" ]; do
        # A dying container still reads running: after a crash, wait for the
        # unit to count the restart first.
        while [ "$i" -gt 0 ] && [ "$(nr)" -le "$last" ]; do
          [ "$(date +%s)" -lt "$end" ] || break 2
          sleep 2
        done
        while [ "$(podman inspect "$c" --format "{{.State.Status}}" 2>/dev/null)" != running ]; do
          [ "$(date +%s)" -lt "$end" ] || break 2
          sleep 2
        done
        sleep "$every"
        [ "$(date +%s)" -lt "$end" ] || break
        last=$(nr)
        podman exec "$c" pkill -ABRT -P 1 </dev/null >/dev/null 2>&1
        rc=$?
        printf "kill\t%s\t%s\n" "$(date +%s)" "$rc" >>"$f"
        i=$((i + 1))
      done
      printf "done\t%s\t%s\n" "$(date +%s)" "$i" >>"$f"' nice-dns-crash-sequence \
      "$c" "$NICE_DNS_TIMES" "$NICE_DNS_EVERY" "$NICE_DNS_FREEZE_MAX" "$f" </dev/null >/dev/null 2>&1 &
    printf 'crash_sequence\tstarted\t%s\n' "$c" ;;
  stop-crash)
    pkill -f nice-dns-crash-sequence 2>/dev/null
    printf 'crash_sequence\tstopped\n' ;;
  crash-report)
    identity
    f="$HOME/.nice-dns-crash.tsv"
    printf 'now\t%s\nsection\tsequence\n' "$(date +%s)"
    cat "$f" 2>/dev/null
    if pgrep -f nice-dns-crash-sequence >/dev/null; then printf 'running\tyes\n'; else printf 'running\tno\n'; fi
    c=$(awk -F '\t' '$1 == "component" { print $2; exit }' "$f" 2>/dev/null)
    t0=$(awk -F '\t' '$1 == "started" { print $2; exit }' "$f" 2>/dev/null)
    printf 'section\tunit\n'
    if [ "$plat" = linux ] && [ -n "$c" ] && [ -n "$t0" ]; then
      printf 'nrestarts\t%s\nstate\t%s\n' "$(systemctl --user show -p NRestarts --value "$c.service")" "$(systemctl --user is-active "$c.service")"
      # exit<TAB>epoch and restart<TAB>epoch, in order: the unit's own log.
      journalctl --user -u "$c.service" -o short-unix --since "@$t0" --no-pager 2>/dev/null |
        awk '/Main process exited/ { split($1, t, "."); print "exit\t" t[1] }
             /Scheduled restart job/ { split($1, t, "."); print "restart\t" t[1] }'
    fi ;;
  proxy-supervisor-lines)
    [ "$plat" = macos ] && homebrew_path
    identity
    printf 'section\tsupervisor\n'
    for c in tor-haproxy tor-socat; do
      running "$c" || continue
      g0=$(container_gen "$c")
      # Filtered in the pipe: only the spawn lines, cut after their launch
      # words. The log itself is never printed, kept or written to a file.
      ctl logs "$c" </dev/null 2>&1 |
        sed -n -E 's/^.*(tor-supervisor: spawned tor pid=[0-9]+ generation=[0-9]+ (direct \(no bridges\)|with [0-9]+ bridge\(s\))).*$/\1/p' |
        tail -n 20 | while IFS= read -r l; do printf 'supervisor_line\t%s\t%s\n' "$c" "$l"; done
      # The container those lines came from (BL-060): a switch is judged on
      # the spawn of the container it started, not on an older one's line.
      g1=$(container_gen "$c")
      if [ -n "$g1" ] && [ "$g0" = "$g1" ]; then printf 'supervisor_container\t%s\t%s\n' "$c" "$g1"
      else printf 'supervisor_container\t%s\tchanging\n' "$c"; fi
    done | redact ;;
  cut-bridges|restore-bridges)
    [ "$plat" = linux ] || { echo "$NICE_DNS_OP is Linux only (BT-ON-FEW)" >&2; exit 2; }
    bd="${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns"; bf="$bd/bridges.env"; bk="$bd/bridges.env.harness-cut"
    # Only counts are printed: a bridge line is secret.
    if [ "$NICE_DNS_OP" = cut-bridges ]; then
      if [ ! -f "$bf" ] || [ -L "$bf" ]; then echo "no bridges.env file at $bf" >&2; exit 1; fi
      if [ -e "$bk" ] || [ -L "$bk" ]; then echo "a cut copy is already kept ($bk); run restore-bridges first" >&2; exit 1; fi
      n=$(grep -cE '^BRIDGE[0-9]+=' "$bf")
      [ "$n" -gt "$NICE_DNS_KEEP" ] || { echo "bridges.env holds $n bridges, not more than $NICE_DNS_KEEP" >&2; exit 1; }
      (umask 077 && cp -p "$bf" "$bk") || exit 1
      t="$bf.harness-tmp.$$"
      if (umask 077 && awk -v k="$NICE_DNS_KEEP" '/^BRIDGE[0-9]+=/ { if (++i <= k) { sub(/^BRIDGE[0-9]+=/, ""); printf "BRIDGE%d=%s\n", i, $0 }; next } { print }' "$bk" >"$t") && mv -f "$t" "$bf"; then
        printf 'bridges_before\t%s\nbridges_kept\t%s\n' "$n" "$(grep -cE '^BRIDGE[0-9]+=' "$bf")"
      else
        rm -f "$t"; mv -f "$bk" "$bf"; echo "could not write the cut bridges.env; the file is unchanged" >&2; exit 1
      fi
    elif [ -f "$bk" ] && [ ! -L "$bk" ]; then
      mv -f "$bk" "$bf" || exit 1
      printf 'bridges_restored\t%s\n' "$(grep -cE '^BRIDGE[0-9]+=' "$bf")"
    else
      printf 'bridges_restored\tnone\n'
    fi ;;
  helper-report)
    identity
    if [ "$plat" = macos ]; then h=/usr/local/libexec/nice-dns-helper; d=/usr/local/libexec/nice-dns; else h=/usr/libexec/nice-dns-helper; d=/usr/libexec/nice-dns; fi
    printf 'helper_path\t%s\nuser_uid\t%s\n' "$h" "$(id -u)"
    if [ -f "$h" ]; then
      # BSD %Lp drops the setuid digit; %Mp%Lp keeps it (4755).
      if [ "$plat" = macos ]; then om=$(stat -f '%u %Mp%Lp' "$h"); else om=$(stat -c '%u %a' "$h"); fi
      printf 'helper\tpresent\nhelper_owner\t%s\nhelper_mode\t%s\nhelper_version\t%s\n' "${om%% *}" "${om##* }" "$("$h" --version </dev/null 2>/dev/null || echo unknown)"
    else
      printf 'helper\tabsent\n'
    fi
    if [ -f "$d/root-ops" ]; then
      if command -v sha256sum >/dev/null 2>&1; then s=$(sha256sum "$d/root-ops" | cut -d' ' -f1); else s=$(shasum -a 256 "$d/root-ops" | cut -d' ' -f1); fi
      printf 'held_root_ops_sha\t%s\n' "$s"
    else
      printf 'held_root_ops_sha\tabsent\n'
    fi
    if [ -d "$d" ]; then printf 'helper_dir\tpresent\n'; else printf 'helper_dir\tabsent\n'; fi
    if [ "$plat" = macos ]; then
      if [ -f "$d/owner" ]; then printf 'owner_file\t%s\n' "$(head -n 1 "$d/owner")"; else printf 'owner_file\tabsent\n'; fi
    else
      if [ -f /usr/share/polkit-1/actions/org.nice-dns.policy ]; then printf 'policy\tpresent\n'; else printf 'policy\tabsent\n'; fi
      if sudo -n test -f /etc/polkit-1/rules.d/90-nice-dns-test.rules </dev/null; then printf 'polkit_test_rule\tpresent\n'; else printf 'polkit_test_rule\tabsent\n'; fi
    fi ;;
  switch-report)
    [ "$plat" = macos ] && homebrew_path
    identity
    printf 'section\tcheckouts\n'
    for c in "$HOME/.local/share/nice-dns/pi-hole-hardened" "$HOME/pi-hole-hardened" "$HOME/dev/pi-hole-hardened" "$HOME/nice-dns-gui-build/pi-hole-hardened"; do
      if [ -e "$c" ]; then printf 'hardened_checkout\t%s\tpresent\n' "$c"; else printf 'hardened_checkout\t%s\tabsent\n' "$c"; fi
    done
    printf 'section\tsource\n'
    if [ -f "$HOME/.local/share/nice-dns/source/pihole-hardened/base/Dockerfile" ]; then printf 'kept_base\tpresent\n'; else printf 'kept_base\tabsent\n'; fi
    printf 'section\tpihole\n'
    if running pi-hole; then
      printf 'pihole_running\t%s\n' "$(ctl_exec pi-hole sh -c 'test -d /pihole && echo hardened || echo standard' 2>/dev/null)"
    else
      printf 'pihole_running\tnone\n'
    fi ;;
  update-schedule)
    printf 'schedule\tupdate\nstarted_utc\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    t0=$(date +%s)
    if [ "$plat" = macos ]; then
      l="gui/$(id -u)/org.nice-dns.health-update"
      launchctl print "$l" >/dev/null 2>&1 || { printf 'schedule_loaded\tno\n'; exit 1; }
      printf 'schedule_loaded\tyes\n'
      launchctl kickstart "$l" </dev/null; rc=$?
      printf 'kickstart_exit\t%s\n' "$rc"
      [ "$rc" -eq 0 ] || exit 1
      sleep 2
      n=0
      while [ "$n" -lt 120 ] && launchctl print "$l" 2>/dev/null | grep -q 'state = running'; do sleep 1; n=$((n + 1)); done
      if launchctl print "$l" 2>/dev/null | grep -q 'state = running'; then printf 'schedule_done\tno\n'; exit 1; fi
      printf 'schedule_done\tyes\nschedule_last_exit\t%s\n' "$(launchctl print "$l" 2>/dev/null | awk -F '= ' '/last exit code/ { print $2; exit }')"
    else
      systemctl --user cat nice-dns-health-update.timer </dev/null >/dev/null 2>&1 || { printf 'schedule_loaded\tno\n'; exit 1; }
      printf 'schedule_loaded\tyes\n'
      systemctl --user start nice-dns-health-update.service </dev/null; rc=$?
      printf 'start_exit\t%s\nschedule_done\tyes\nschedule_last_exit\t%s\n' "$rc" "$(systemctl --user show -p ExecMainStatus --value nice-dns-health-update.service </dev/null 2>/dev/null)"
      [ "$rc" -eq 0 ] || exit 1
    fi
    printf 'waited_s\t%s\nfinished_utc\t%s\n' "$(( $(date +%s) - t0 ))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ;;
  gui-report)
    # The Linux GUI as an install leaves it (Sub-plan 6 Task 2.3): the
    # program, the launcher, the icon and the files, and its --check (no
    # display needed). On macOS (Sub-plan 7 Task 2.3): ~/Applications/
    # nice-dns.app, its signature, any quarantine left on it, and --check in
    # the gui domain, where the stack's commands see the runtime (DEC-024).
    identity
    if [ "$plat" = macos ]; then
      app="$HOME/Applications/nice-dns.app" b="$HOME/Applications/nice-dns.app/Contents/MacOS/NiceDNSGUI"
      if [ -x "$b" ]; then
        printf 'gui_app\tpresent\ngui_bin_path\t%s\ngui_version\t%s\n' "$b" "$("$b" --version </dev/null 2>/dev/null || echo unknown)"
        printf 'gui_program_sha256\t%s\n' "$(shasum -a 256 "$b" </dev/null | cut -d' ' -f1)"
        # A failing xattr is no answer, not "no quarantine".
        if q=$(xattr -lr "$app" </dev/null 2>&1); then
          printf 'gui_quarantine\t%s\n' "$(printf '%s\n' "$q" | grep -c 'com\.apple\.quarantine')"
        else
          printf 'gui_quarantine\terror\n'
        fi
        codesign --verify --deep "$app" </dev/null >/dev/null 2>&1; printf 'gui_codesign\t%s\n' "$?"
        o=$(sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" env HOME="$HOME" PATH="$PATH" "$b" --check </dev/null 2>&1); r=$?
        printf 'gui_check_exit\t%s\ngui_check\t%s\n' "$r" "$(printf '%s\n' "$o" | head -n 1 | tr '\t' ' ')"
      elif [ -e "$app" ]; then
        printf 'gui_app\tbroken\n'
      else
        printf 'gui_app\tabsent\n'
      fi
      exit 0
    fi
    b=""
    for c in "$HOME/.local/bin/nice-dns-gui" "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/bin/nice-dns-gui"; do
      [ -x "$c" ] && { b="$c"; break; }
    done
    if [ -n "$b" ]; then
      printf 'gui_bin\tpresent\ngui_bin_path\t%s\ngui_version\t%s\n' "$b" "$("$b" --version </dev/null 2>/dev/null || echo unknown)"
      printf 'gui_program_sha256\t%s\n' "$(sha256sum "$b" </dev/null | cut -d' ' -f1)"
      o=$("$b" --check </dev/null 2>&1); r=$?
      printf 'gui_check_exit\t%s\ngui_check\t%s\n' "$r" "$(printf '%s\n' "$o" | head -n 1 | tr '\t' ' ')"
    else
      printf 'gui_bin\tabsent\n'
    fi
    dd="${XDG_DATA_HOME:-$HOME/.local/share}"
    if [ -f "$dd/applications/nice-dns.desktop" ]; then
      printf 'gui_desktop\tpresent\ngui_desktop_exec\t%s\n' "$(sed -n 's/^Exec=//p' "$dd/applications/nice-dns.desktop")"
      if command -v desktop-file-validate >/dev/null 2>&1; then
        desktop-file-validate "$dd/applications/nice-dns.desktop" </dev/null >/dev/null 2>&1; printf 'gui_desktop_valid\t%s\n' "$?"
      else
        printf 'gui_desktop_valid\tno-validator\n'
      fi
    else
      printf 'gui_desktop\tabsent\n'
    fi
    if [ -f "$dd/icons/hicolor/256x256/apps/nice-dns.png" ]; then printf 'gui_icon\tpresent\n'; else printf 'gui_icon\tabsent\n'; fi
    if [ -d "$HOME/.local/share/nice-dns/gui" ]; then printf 'gui_dir\tpresent\n'; else printf 'gui_dir\tabsent\n'; fi
    # The terminal UI, the helper, the session files and GTK, for a machine
    # without a desktop (tests/live/ui-headless.sh).
    printf 'ui\t%s\n' "$("$HOME/.local/bin/nice-dns" status --tsv </dev/null 2>/dev/null | awk -F '\t' '$1 == "install" && $2 == "ui" { print $3 }')"
    b="$HOME/.local/bin/nice-dns-tui"
    if [ -x "$b" ]; then
      printf 'tui_bin\tpresent\ntui_version\t%s\ntui_sha256\t%s\n' "$("$b" --version </dev/null 2>/dev/null || echo unknown)" "$(sha256sum "$b" </dev/null | cut -d' ' -f1)"
      printf 'tui_written\t%s\n' "$(stat -c %Y "$b")"
      o=$("$b" --check </dev/null 2>&1); r=$?
      printf 'tui_check_exit\t%s\ntui_check\t%s\n' "$r" "$(printf '%s\n' "$o" | head -n 1 | tr '\t' ' ')"
    else
      printf 'tui_bin\tabsent\n'
    fi
    if [ -e /usr/libexec/nice-dns-helper ]; then printf 'helper\tpresent\n'; else printf 'helper\tabsent\n'; fi
    n=0; for f in /usr/share/xsessions/*.desktop /usr/share/wayland-sessions/*.desktop; do [ -e "$f" ] && n=$((n + 1)); done
    printf 'session_files\t%s\n' "$n"
    printf 'gtk_packages\t%s\n' "$(dpkg -l 'libgtk-4*' 'libadwaita-1*' 2>/dev/null | grep -c '^ii')"
    printf 'tui_running\t%s\n' "$(pgrep -x -u "$(id -u)" nice-dns-tui | grep -c .)" ;;
  ui-source)
    [ "$plat" = linux ] || { echo "ui-source is Linux only" >&2; exit 2; }
    [ -s "${ND_GIT_BUNDLE:-}" ] || { echo "ui-source without the nice-dns bundle" >&2; exit 2; }
    trap 'rm -f "$ND_GIT_BUNDLE"' EXIT
    w="$HOME/.nice-dns-harness-ui"
    rm -rf "$w"; mkdir "$w" || exit 1
    git -c advice.detachedHead=false clone -q "$ND_GIT_BUNDLE" "$w/nice-dns" </dev/null || exit 1
    [ "$(git -C "$w/nice-dns" rev-parse HEAD)" = "$NICE_DNS_SOURCE_SHA" ] || { echo "the bundle's HEAD is not $NICE_DNS_SOURCE_SHA" >&2; exit 2; }
    printf 'ui_source\t%s\n' "$NICE_DNS_SOURCE_SHA" ;;
  gui-session)
    # A GUI hook in the user's graphical session (Sub-plan 6 Task 2.3):
    # systemd-run --user gives it the user manager's DISPLAY and XAUTHORITY.
    # The hook's own exit is the gui_exit row; a screenshot comes back as
    # one base64 row. The operation exits 0 once the hook ran.
    # On macOS (Sub-plan 7 Task 2.3) the hook runs in the gui domain through
    # launchctl asuser (DEC-024), and `open` launches the app as Finder does
    # (open -a), records that it runs, then quits it (SIGTERM: Apple events
    # to it need an Automation grant ssh does not have).
    if [ "$plat" = macos ]; then
      homebrew_path
      app="$HOME/Applications/nice-dns.app" b="$HOME/Applications/nice-dns.app/Contents/MacOS/NiceDNSGUI"
      [ -x "$b" ] || [ "$NICE_DNS_MODE" = running ] || { echo "nice-dns.app is not installed" >&2; exit 1; }
      asu() { sudo -n launchctl asuser "$(id -u)" sudo -n -u "$(id -un)" env HOME="$HOME" PATH="$PATH" "$@"; }
      printf 'gui_session\t%s\nstarted_utc\t%s\n' "$NICE_DNS_MODE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      if [ "$NICE_DNS_MODE" = running ]; then
        if pgrep -f "$b" >/dev/null 2>&1; then printf 'gui_running\tyes\n'; else printf 'gui_running\tno\n'; fi
        printf 'finished_utc\t%s\ngui_exit\t0\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        exit 0
      fi
      if [ "$NICE_DNS_MODE" = launch ]; then
        asu open -a "$app" </dev/null 2>&1 | sed 's/^/out\t/'
        n=0; while [ "$n" -lt 20 ] && ! pgrep -f "$b" >/dev/null 2>&1; do sleep 1; n=$((n + 1)); done
        if pgrep -f "$b" >/dev/null 2>&1; then printf 'gui_running\tyes\n'; else printf 'gui_running\tno\n'; fi
        printf 'finished_utc\t%s\ngui_exit\t0\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        exit 0
      fi
      if [ "$NICE_DNS_MODE" = open ]; then
        pkill -f "$b" </dev/null 2>/dev/null; sleep 1
        asu open -a "$app" </dev/null 2>&1 | sed 's/^/out\t/'
        n=0 pid=""
        while [ "$n" -lt 20 ]; do pid=$(pgrep -f "$b" | head -n 1); [ -n "$pid" ] && break; sleep 1; n=$((n + 1)); done
        if [ -n "$pid" ]; then
          sleep 3
          if kill -0 "$pid" 2>/dev/null; then printf 'gui_running\tyes\ngui_pid\t%s\n' "$pid"; else printf 'gui_running\texited\n'; fi
          kill -TERM "$pid" 2>/dev/null
          n=0; while [ "$n" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do sleep 1; n=$((n + 1)); done
          if kill -0 "$pid" 2>/dev/null; then printf 'gui_quit\tno\n'; else printf 'gui_quit\tyes\n'; fi
        else
          printf 'gui_running\tno\n'
        fi
        printf 'finished_utc\t%s\ngui_exit\t0\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        exit 0
      fi
      png=""
      case "$NICE_DNS_MODE" in
        screenshot) png=$(mktemp "${TMPDIR:-/tmp}/nd-gui.XXXXXX") || exit 1; set -- --screenshot "$png" ;;
        screenshot-settings) png=$(mktemp "${TMPDIR:-/tmp}/nd-gui.XXXXXX") || exit 1; set -- --screenshot "$png" --view settings ;;
        *) set -- --run-action "$NICE_DNS_MODE" --exit ;;
      esac
      o=$(mktemp "${TMPDIR:-/tmp}/nd-gui-out.XXXXXX") || exit 1
      asu "$b" "$@" </dev/null >"$o" 2>&1
      rc=$?
      sed 's/^/out\t/' "$o"; rm -f "$o"
      printf 'finished_utc\t%s\ngui_exit\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc"
      if [ -n "$png" ]; then
        if [ -s "$png" ]; then
          printf 'png_size\t%s\npng_sha256\t%s\npng_base64\t%s\n' "$(wc -c <"$png" | tr -d ' ')" "$(shasum -a 256 "$png" | cut -d' ' -f1)" "$(base64 <"$png" | tr -d '\n')"
        else
          printf 'png_size\t0\n'
        fi
        rm -f "$png"
      fi
      exit 0
    fi
    case "$NICE_DNS_MODE" in open|launch|running) echo "gui-session --mode $NICE_DNS_MODE is macOS only" >&2; exit 2 ;; esac
    b=""
    for c in "$HOME/.local/bin/nice-dns-gui" "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/bin/nice-dns-gui"; do
      [ -x "$c" ] && { b="$c"; break; }
    done
    [ -n "$b" ] || { echo "nice-dns-gui is not installed" >&2; exit 1; }
    systemctl --user show-environment </dev/null 2>/dev/null | grep -Eq '^(DISPLAY|WAYLAND_DISPLAY)=' || { echo "the user manager has neither DISPLAY nor WAYLAND_DISPLAY: no graphical session" >&2; exit 2; }
    png=""
    case "$NICE_DNS_MODE" in
      screenshot) png=$(mktemp "${TMPDIR:-/tmp}/nd-gui.XXXXXX") || exit 1; set -- --screenshot "$png" ;;
      screenshot-settings) png=$(mktemp "${TMPDIR:-/tmp}/nd-gui.XXXXXX") || exit 1; set -- --screenshot "$png" --view settings ;;
      *) set -- --run-action "$NICE_DNS_MODE" --exit ;;
    esac
    printf 'gui_session\t%s\nstarted_utc\t%s\n' "$NICE_DNS_MODE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    o=$(mktemp "${TMPDIR:-/tmp}/nd-gui-out.XXXXXX") || exit 1
    # --wait: systemd-run exits with the hook's own status.
    # The switch modes draw with GTK's cairo renderer (DEC-027; mint's GM965
    # hangs under GL): set explicitly, so the run does not depend on the
    # user manager's environment.
    ge=""
    # With the screen off a window gets no frame after its first, and Settings
    # is drawn in a later one: no-vsync (BL-079).
    case "$NICE_DNS_MODE" in proxy-*) ge="--setenv=GSK_RENDERER=cairo" ;; screenshot*) ge="--setenv=GDK_DEBUG=no-vsync" ;; esac
    systemd-run --user --wait --pipe --quiet --collect $ge "$b" "$@" </dev/null >"$o" 2>&1
    rc=$?
    sed 's/^/out\t/' "$o"; rm -f "$o"
    printf 'finished_utc\t%s\ngui_exit\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rc"
    if [ -n "$png" ]; then
      if [ -s "$png" ]; then
        printf 'png_size\t%s\npng_sha256\t%s\npng_base64\t%s\n' "$(wc -c <"$png" | tr -d ' ')" "$(sha256sum "$png" | cut -d' ' -f1)" "$(base64 -w0 "$png")"
      else
        printf 'png_size\t0\n'
      fi
      rm -f "$png"
    fi
    exit 0 ;;
  polkit-test-rule)
    [ "$plat" = linux ] || { echo "polkit-test-rule is Linux only" >&2; exit 2; }
    f=/etc/polkit-1/rules.d/90-nice-dns-test.rules
    case "$NICE_DNS_MODE" in
      add)
        printf '// nice-dns live test (tests/live/helper-install.sh): never shipped; polkit-test-rule remove deletes it.\npolkit.addRule(function(action, subject) {\n  if (action.id == "org.nice-dns.helper" && subject.user == "%s") { return polkit.Result.YES; }\n});\n' "$(id -un)" |
          sudo -n tee "$f" >/dev/null && sudo -n chmod 644 "$f" || exit 1 ;;
      remove) sudo -n rm -f "$f" || exit 1 ;;
    esac
    if sudo -n test -f "$f" </dev/null; then printf 'polkit_test_rule\tpresent\n'; else printf 'polkit_test_rule\tabsent\n'; fi ;;
  mac-runtime-ssh)
    [ "$plat" = macos ] || { echo "mac-runtime-ssh is macOS only" >&2; exit 2; }
    homebrew_path
    u=$(id -u)
    for l in $(launchctl print "gui/$u" </dev/null 2>/dev/null | grep -oE 'com\.apple\.container\.[A-Za-z0-9._-]+' | sort -u); do
      launchctl print "gui/$u/$l" </dev/null >/dev/null 2>&1 || continue
      launchctl bootout "gui/$u/$l" </dev/null; printf 'booted_out\tgui/%s/%s\trc=%s\n' "$u" "$l" "$?"
    done
    o=$(mktemp "${TMPDIR:-/tmp}/nd-rt.XXXXXX") || exit 1
    ctl system start </dev/null >"$o" 2>&1; rc=$?
    tail -n 5 "$o" | redact; rm -f "$o"
    ctl system status </dev/null >/dev/null 2>&1; st=$?
    printf 'system_start\trc=%s\nsystem_status\trc=%s\n' "$rc" "$st"
    [ "$st" = 0 ] ;;
  mac-runtime-gui)
    [ "$plat" = macos ] || { echo "mac-runtime-gui is macOS only" >&2; exit 2; }
    homebrew_path
    u=$(id -u)
    ctl system stop </dev/null >/dev/null 2>&1; printf 'system_stop\trc=%s\n' "$?"
    launchctl kickstart "gui/$u/org.nice-dns.start-container" </dev/null; rc=$?
    printf 'kickstarted\tgui/%s/org.nice-dns.start-container\trc=%s\n' "$u" "$rc"
    [ "$rc" = 0 ] || exit 1
    t0=$(date +%s); end=$((t0 + 900))
    while :; do
      n=0
      running pi-hole && n=$((n + 1))
      running unbound && n=$((n + 1))
      if running tor-haproxy || running tor-socat; then n=$((n + 1)); fi
      st=-
      if [ "$n" = 3 ]; then
        st=$(dig "@${RESOLVER%#*}" -p "${RESOLVER#*#}" +time=10 +tries=1 "nd-rt-$(date +%s)-$$.example.com" A 2>/dev/null | awk '/status:/ { sub(/,.*/, "", $6); print $6; exit }')
        case "$st" in NOERROR|NXDOMAIN)
          printf 'stack\trunning\t%s\nfresh_name\t%s\nwaited_s\t%s\n' "$n" "$st" "$(( $(date +%s) - t0 ))"; exit 0 ;;
        esac
      fi
      if [ "$(date +%s)" -ge "$end" ]; then
        printf 'stack\t%s of 3 running\nfresh_name\t%s\nwaited_s\t%s\n' "$n" "${st:-timeout}" "$(( $(date +%s) - t0 ))"; exit 1
      fi
      sleep 10
    done ;;
  sever-upstream) ctl stop "$NICE_DNS_COMPONENT" ;;
  heal-upstream) ctl start "$NICE_DNS_COMPONENT" ;;
  restore)
    rc=0
    for c in $NICE_DNS_COMPONENTS; do ctl start "$c" || rc=1; done
    # A bridges.env cut-bridges left behind (a run killed in BT-ON-FEW).
    bk="${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns/bridges.env.harness-cut"
    if [ "$plat" = linux ] && [ -f "$bk" ] && [ ! -L "$bk" ]; then
      mv -f "$bk" "${bk%.harness-cut}" && echo "restored bridges.env from the cut copy" || rc=1
    fi
    exit $rc ;;
  *) echo "unknown op" >&2; exit 2 ;;
esac
SH
}

kv() { printf '%s\n' "$2" | awk -F '\t' -v k="$1" '$1 == k { print $2; exit }'; }

probe_identity() {
  # Runs the read-only probe/snapshot and checks the identity it reports.
  local out mid plat
  out="$(remote_run "NICE_DNS_OP=$1")" || { printf '%s\n' "$out" >&2; exit 1; }
  mid="$(kv machine_id "$out")"
  plat="$(kv platform "$out")"
  [ -n "$mid" ] || die "target $alias_ reported no machine id"
  [ "$mid" != "$(local_machine_id)" ] || die "target $alias_ reports this machine's identity; the developer/production DNS host is never a test target"
  [ "$plat" = "$T_PLATFORM" ] || die "platform mismatch: targets file says $T_PLATFORM, $alias_ reports '$plat'"
  PROBE_OUT="$out" PROBE_MID="$mid"
}

state_dir() {
  local base="${ARTIFACT_DIR:-}" p
  case "$base" in /*) ;; *) die "ARTIFACT_DIR must be set to the run's absolute artifact dir" ;; esac
  for p in "$base" "$base/targets" "$base/targets/$alias_"; do
    [ -L "$p" ] && die "state path $p is a symlink; refusing"
  done
  mkdir -p "$base/targets/$alias_" || die "cannot create $base/targets/$alias_"
  STATE="$base/targets/$alias_"
  # Every file this script writes here (the full set); none may be a link.
  for p in snapshot.tsv receipt.tsv ops.tsv; do
    [ -L "$STATE/$p" ] && die "state file $STATE/$p is a symlink; refusing"
  done
  return 0
}

log_op() { printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$op" "$1" >>"$STATE/ops.tsv"; }

# ─── operations ──────────────────────────────────────────────────────────────

case "$op" in
  probe)
    preconnect_guards
    probe_identity probe
    printf '%s\n' "$PROBE_OUT" ;;
  snapshot)
    state_dir
    preconnect_guards
    probe_identity snapshot
    (umask 077 && printf '%s\n' "$PROBE_OUT" >"$STATE/snapshot.tsv")
    {
      printf 'alias\t%s\nssh\t%s\nhost_key\t%s\nmachine_id\t%s\nplatform\t%s\n' "$alias_" "$T_SSH" "$T_KEY" "$PROBE_MID" "$T_PLATFORM"
      printf 'designated_on\t%s\ntaken_utc\t%s\nrun_id\t%s\n' "$T_DATE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${RUN_ID:-unknown}"
    } >"$STATE/receipt.tsv"
    log_op 0
    printf 'snapshot %s -> %s\n' "$alias_" "$STATE/snapshot.tsv" ;;
  config|health|controller-report|lifecycle-report|route-report|command-report|fresh-name|crash-report|proxy-supervisor-lines|helper-report|gui-report|switch-report|transport-report)
    # Read-only; the output starts with the identity lines, which are checked.
    preconnect_guards
    RR_LIMIT="$op_limit" probe_identity "$op"
    printf '%s\n' "$PROBE_OUT" ;;
  watch-dns)
    # Read-only and streamed: the identity is checked first, separately.
    preconnect_guards
    probe_identity probe
    remote_run "NICE_DNS_OP=watch-dns NICE_DNS_WATCH_SECS=$watch_secs"
    exit 0 ;;
  collect)
    if [ -n "$c_sleep" ]; then
      # Suspending the target changes it: only under the run's snapshot.
      state_dir
      [ -f "$STATE/snapshot.tsv" ] && [ -f "$STATE/receipt.tsv" ] \
        || die "no restore snapshot for $alias_ in this run; run 'target.sh snapshot $alias_' first"
    fi
    c_limit=''
    if [ -n "$c_sleep" ]; then
      # A client keepalive is a packet to the sleeping target, and a Mac with
      # wake on network (womp 1) wakes for it: on 2026-11-20 the 30 s
      # keepalive ended 60 s sleeps after 26 s and 4 s. This call sends none;
      # its outer limit is the target's own budget (the sleep and its 120 s
      # grace, the route wait twice, the first-answer cap, the queries at
      # their timeout and pause) and 300 s more.
      command -v timeout >/dev/null 2>&1 || die "collect --after-sleep needs timeout(1) on this machine for its outer limit"
      SSH_OPTS=("${SSH_OPTS[@]/#ServerAliveInterval=30/ServerAliveInterval=0}")
      c_limit=$(( c_sleep + 120 + 2 * wake_route + ${c_fa:-0} + (c_count * (c_timeout + c_pause) + 999) / 1000 + 300 ))
    fi
    preconnect_guards
    probe_identity probe
    RR_LIMIT="$c_limit" remote_run "NICE_DNS_OP=collect NICE_DNS_WORKLOAD=$c_workload NICE_DNS_COUNT=$c_count NICE_DNS_TIMEOUT_MS=$c_timeout NICE_DNS_PAUSE_MS=$c_pause NICE_DNS_RUN_ID=$RUN_ID$ID_ENV NICE_DNS_SLEEP_SECS=$c_sleep NICE_DNS_WAKE_ROUTE_S=$wake_route NICE_DNS_FIRST_ANSWER=$c_fa"
    # 1 = collect.sh wrote rows with failed attempts; 2 = refused (nothing sent
    # or nothing written); anything else (ssh 255, ...) = the operation failed.
    case $? in 0) exit 0 ;; 1) exit 3 ;; 2) exit 2 ;; *) exit 1 ;; esac ;;
  sever-upstream|heal-upstream|restore|freeze-upstream|thaw-upstream|install-cell|uninstall-cell|quiesce-agents|resume-agents|build-proxy|recreate-proxy|install-controller|fault-route|heal-route|thaw-on-request|wedge-runtime|heal-runtime|bridges-refresh|hold-bridge-refresh|prune-generations|install-agent|set-tunables|mark-state|route-apply|route-onion|arm-prepare|arm-set|capture-dns|fault-network|heal-network|freeze-unbound|thaw-unbound|stop-proxy|command|freeze-service|thaw-service|pause-container|unpause-container|stop-container|start-container|crash-container|stop-crash|mac-runtime-ssh|mac-runtime-gui|polkit-test-rule|gui-session|update-schedule|cut-bridges|restore-bridges|ui-source)
    state_dir
    [ -f "$STATE/snapshot.tsv" ] && [ -f "$STATE/receipt.tsv" ] \
      || die "no restore snapshot for $alias_ in this run; run 'target.sh snapshot $alias_' first"
    preconnect_guards
    probe_identity probe
    [ "$(kv machine_id "$(cat "$STATE/receipt.tsv")")" = "$PROBE_MID" ] \
      || die "snapshot for $alias_ is of machine $(kv machine_id "$(cat "$STATE/receipt.tsv")"), target now reports $PROBE_MID"
    if [ "$op" = install-cell ] || [ "$op" = uninstall-cell ]; then
      RR_LIMIT="$op_limit" remote_run "NICE_DNS_OP=$op $INSTALL_ENV"; rc=$?
    elif [ "$op" = mark-state ]; then
      remote_run "NICE_DNS_OP=mark-state NICE_DNS_RUN_ID=$RUN_ID"; rc=$?
    elif [ "$op" = command ]; then
      RR_LIMIT="$op_limit" remote_run "NICE_DNS_OP=command NICE_DNS_MODE=$i_mode NICE_DNS_PROXY=${i_cell%/*} NICE_DNS_PIHOLE=${i_cell#*/} NICE_DNS_SOURCE_SHA=$i_sha"; rc=$?
    elif [ "$op" = capture-dns ]; then
      remote_run "NICE_DNS_OP=capture-dns NICE_DNS_COUNT=$c_count"; rc=$?
    elif [ "$op" = cut-bridges ] || [ "$op" = restore-bridges ]; then
      remote_run "NICE_DNS_OP=$op NICE_DNS_KEEP=${i_keep:-0}"; rc=$?
    elif [ "$op" = restore ]; then
      names=''
      # shellcheck disable=SC2013 # container names are single words
      for c in $(awk -F '\t' '$1 == "section" { s = $2; next } s == "containers" && $2 == "running" { print $1 }' "$STATE/snapshot.tsv"); do
        case " $COMPONENTS " in *" $c "*) names="$names $c" ;; esac
      done
      remote_run "NICE_DNS_OP=restore NICE_DNS_COMPONENTS='${names# }'"; rc=$?
    else
      RR_LIMIT="$op_limit" remote_run "NICE_DNS_OP=$op NICE_DNS_COMPONENT=$component NICE_DNS_FREEZE_MAX=$freeze_max NICE_DNS_ROUTE=$i_route NICE_DNS_MODE=$i_mode NICE_DNS_SOURCE_SHA=$i_sha NICE_DNS_PROXY_TAG=$i_ptag NICE_DNS_TIMES=$i_times NICE_DNS_EVERY=$i_every"; rc=$?
    fi
    log_op "$rc"
    [ "$rc" -eq 0 ] || exit 1 ;;
  ui-session)
    # Interactive: this process's own terminal goes to the command. The checks
    # every other mutation makes come first.
    state_dir
    [ -f "$STATE/snapshot.tsv" ] && [ -f "$STATE/receipt.tsv" ] \
      || die "no restore snapshot for $alias_ in this run; run 'target.sh snapshot $alias_' first"
    [ -t 0 ] && [ -t 1 ] || die "ui-session needs a terminal"
    [ "$T_PLATFORM" = linux ] || die "ui-session is Linux only"
    preconnect_guards
    probe_identity probe
    [ "$(kv machine_id "$(cat "$STATE/receipt.tsv")")" = "$PROBE_MID" ] || die "$alias_ is not the machine of the snapshot"
    # shellcheck disable=SC2029 # UI_CMD is one of the fixed commands above
    ssh -tt "${SSH_OPTS[@]}" "$T_SSH" "$UI_CMD"; rc=$?
    log_op "$rc"
    exit "$rc" ;;
  # An operation in OPS with no route here would otherwise do nothing and
  # exit 0 (live 2026-11-11: switch-report and update-schedule).
  *) die "operation '$op' has no local route in target.sh" ;;
esac
exit 0
