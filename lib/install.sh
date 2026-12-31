# shellcheck shell=bash
# lib/install.sh: shared installer preparation for the four public entrypoints
# (install-deb.sh, install-deb-hardened.sh, install-mac.sh,
# install-mac-hardened.sh). Sub-plan 4 Task 1.1; ARCH-01, ARCH-02 (install.sh),
# ARCH-03 (prepare_install), ARCH-08 ("Four drifting destructive installers").
#
# Sourced by an entrypoint after it has staged its source tree (an in-tree
# checkout, or a clone of the requested branch): it sets ND_INST_SRC (that
# tree), ND_INST_ORIGIN (checkout|clone) and, for a clone, ND_INST_CLEANUP.
# Sourcing only defines functions and constants, and on Linux defaults
# XDG_RUNTIME_DIR (below).
#
# The install is split in two:
#   preparation   nd_install_begin, nd_install_<platform>_host_prereqs,
#                 nd_install_config_dir, nd_install_linux_prepare_images /
#                 nd_install_macos_{stage_tree,prepare_images,bridges}.
#                 Dependencies, source staging, image builds and pulls and the
#                 prepare manifest. Preparation never writes /etc/resolv.conf,
#                 runs networksetup, reloads or restarts NetworkManager,
#                 stops/removes/restarts a container, pod, network, image or
#                 stack unit, unloads a launchd agent or runs `podman system
#                 migrate` — with one exception: on a host where the user had
#                 no subordinate id ranges, the ranges just added need a
#                 migrate before the builds; no rootless nice-dns stack can run
#                 there, and any other running container it stops is named
#                 and recorded. One step changes host DNS indirectly: with
#                 Mullvad installed, no nice-dns stack running and Mullvad's
#                 custom DNS at a loopback address nothing answers, the
#                 preparation switches Mullvad to its default DNS, which
#                 Mullvad writes into the host resolver (see "Mullvad's DNS
#                 setting" below). A failure here exits non-zero and leaves
#                 the running deployment, and Mullvad's setting, as they were.
#   interruption  nd_install_<platform>_teardown and everything after it, which
#                 the entrypoint runs only once preparation succeeded. The
#                 macOS local builds belong here (see nd_install_macos_build_images).
#
# Generations: each install gets an id YYYYMMDDTHHMMSSZ-<12 hex of the source
# commit, or nogit0000000> and an owned manifest
#   <state>/generations/<gen>/prepare.tsv      (0600, dir 0700)
# state = ${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-install (Linux) or
#         $HOME/Library/Application Support/nice-dns-install (macOS).
# Images carry a generation tag; :latest is re-pointed at activation. A fully
# successful install writes generations/<gen>/activated and `current`; the
# next install reads `current` as its previous generation, and only images of
# generations older than that previous one are pruned.
#
# Portability: Bash 3.2 (macOS /bin/bash): no associative arrays, ${v,,},
# mapfile or declare -g. State files are data: read with awk/read and checked
# against a strict format, never sourced or evaluated.

# An ssh command has no login session, so XDG_RUNTIME_DIR is unset and
# `systemctl --user` cannot find the user bus that linger keeps at
# /run/user/<uid> ("Failed to connect to bus", close-out evaluator 2026-11-07).
if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
  XDG_RUNTIME_DIR="/run/user/$(id -u)"; export XDG_RUNTIME_DIR
fi

ND_INST_SCHEMA='nice-dns-install-prepare/1'
# One build policy per platform, shared by the standard and hardened
# entrypoints (the flags are explained where the builds run).
ND_INST_LINUX_BUILD_FLAGS=(--pull=newer --no-cache)
# macOS builds run in the interruption window, while host DNS stays pinned to
# the stopped stack, so their bases are pulled in preparation and the builds
# take no --pull (see nd_install_macos_prepare_images).
ND_INST_MACOS_BUILD_FLAGS=(--no-cache --dns 1.1.1.1)
ND_INST_GEN_RE='^[0-9]{8}T[0-9]{6}Z-([0-9a-f]{12}|nogit0000000)$'
ND_INST_TAB="$(printf '\t')"
ND_INST_NL='
'

_nd_inst_err() { printf 'nice-dns install: %s\n' "$*" >&2; }

# ND_INST_LOOKUP_ERE: what a failed name lookup prints: podman (`lookup
# <name>: no such host`, BL-044), curl and git (`Could not resolve host`),
# glibc (`Temporary failure in name resolution`) and Apple's container
# (`failed to resolve either repository hostname`, 2026-11-18). Anchored:
# a bare `failed to resolve` also starts runtimes' messages for a missing
# tag or digest, which a retry cannot mend.
ND_INST_LOOKUP_ERE='no such host|Could not resolve host|Temporary failure in name resolution|failed to resolve either repository hostname'

# _nd_inst_retry_lookup <command...>: runs a pull; when it fails and what it
# printed names a failed name lookup, runs it again, 3 tries in all, 20 s
# apart. Any other failure returns at once with the command's status. An
# upgrade over a legacy stack pulls through the stack it replaces, whose
# first lookup of a new name often fails, and podman does not retry one
# (BL-044). Still preparation: nothing running is touched (DEC-018). The
# command's stderr is shown as it comes and kept to be read.
_nd_inst_retry_lookup() {
  local tries=1 rc err
  err="$(mktemp "${TMPDIR:-/tmp}/nice-dns-pull.XXXXXXXX")" || return 1
  while :; do
    { "$@" 2>&1 1>&3 3>&- | tee "$err" >&2; rc=${PIPESTATUS[0]}; } 3>&1
    [ "$rc" != 0 ] || break
    grep -Eq "$ND_INST_LOOKUP_ERE" "$err" || break
    if [ "$tries" -ge 3 ]; then
      _nd_inst_err "could not pull ${*: -1}: its registry name did not resolve in 3 tries. Nothing was changed; run the install again once DNS answers."
      break
    fi
    tries=$((tries + 1))
    echo "  the name lookup failed; trying again in 20 s ($tries of 3)" >&2
    sleep 20
  done
  rm -f "$err"
  return "$rc"
}

# ─────────────────────────── generation ids and manifests (pure) ─────────────

# nd_install_generation_id <commit|unknown> [YYYYMMDDTHHMMSSZ]: prints the id.
nd_install_generation_id() {
  local c="${1:-}" t="${2:-}" h
  [ -n "$t" ] || t="$(date -u +%Y%m%dT%H%M%SZ)"
  case "$t" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
    *) _nd_inst_err "malformed timestamp '$t'"; return 1 ;;
  esac
  if [ "$c" = unknown ]; then
    h=nogit0000000
  else
    case "$c" in ''|*[!0-9a-f]*) _nd_inst_err "malformed source commit '$c'"; return 1 ;; esac
    [ "${#c}" -ge 12 ] || { _nd_inst_err "source commit '$c' is too short"; return 1; }
    h="${c:0:12}"
  fi
  printf '%s-%s\n' "$t" "$h"
}

# nd_install_valid_generation <id>: 0 when <id> has the generation id format.
nd_install_valid_generation() {
  local re="$ND_INST_GEN_RE"
  [[ "${1:-}" =~ $re ]]
}

# _nd_inst_manifest_init <file>: a new manifest holding only the schema line.
_nd_inst_manifest_init() {
  local f="$1"
  if [ -L "$f" ] || [ -L "$f.tmp" ]; then _nd_inst_err "refusing symlink $f"; return 1; fi
  ( umask 077 && printf 'schema\t%s\n' "$ND_INST_SCHEMA" >"$f.tmp" ) || return 1
  chmod 600 "$f.tmp" && mv -f "$f.tmp" "$f"
}

# _nd_inst_manifest_row <file> <key> <value>...: appends one tab-separated row.
# Values must be non-empty and free of tabs and newlines.
_nd_inst_manifest_row() {
  local f="$1" k="$2" v line
  shift 2
  case "$k" in ''|*[!a-z_-]*) _nd_inst_err "bad manifest key '$k'"; return 1 ;; esac
  line="$k"
  for v in "$@"; do
    case "$v" in ''|*"$ND_INST_TAB"*|*"$ND_INST_NL"*) _nd_inst_err "bad manifest value for $k"; return 1 ;; esac
    line="$line$ND_INST_TAB$v"
  done
  if [ -L "$f" ] || [ ! -f "$f" ]; then _nd_inst_err "manifest $f is missing or a symlink"; return 1; fi
  printf '%s\n' "$line" >>"$f"
}

# _nd_inst_manifest_check <file>: 0 when <file> is a regular manifest of this schema.
_nd_inst_manifest_check() {
  local f="$1" first=""
  if [ -L "$f" ] || [ ! -f "$f" ]; then _nd_inst_err "no manifest at $f"; return 1; fi
  IFS= read -r first <"$f" || true
  [ "$first" = "schema$ND_INST_TAB$ND_INST_SCHEMA" ] || { _nd_inst_err "$f is not a $ND_INST_SCHEMA manifest"; return 1; }
}

# nd_install_manifest_get <file> <key>: the first value of the first <key> row.
nd_install_manifest_get() {
  _nd_inst_manifest_check "$1" || return 1
  awk -F '\t' -v k="$2" 'NR > 1 && $1 == k { print $2; exit }' "$1"
}

# nd_install_manifest_images <file>: one "role<TAB>ref<TAB>id" line per image row.
nd_install_manifest_images() {
  _nd_inst_manifest_check "$1" || return 1
  awk -F '\t' 'NR > 1 && $1 == "image" && NF >= 4 { print $2 "\t" $3 "\t" $4 }' "$1"
}

# nd_install_read_current <state dir>: prints the activated generation named by
# <state>/current, nothing when there is none. A malformed file is refused.
nd_install_read_current() {
  local sd="$1" f="$1/current" line="" n
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then return 0; fi
  if [ -L "$f" ] || [ ! -f "$f" ]; then _nd_inst_err "$f is not a regular file"; return 1; fi
  n="$(awk 'END { print NR }' "$f")"
  [ "$n" -le 1 ] || { _nd_inst_err "$f is malformed"; return 1; }
  IFS= read -r line <"$f" || true
  nd_install_valid_generation "$line" || { _nd_inst_err "$f is malformed; refusing to guess the installed generation"; return 1; }
  [ -f "$sd/generations/$line/prepare.tsv" ] || { _nd_inst_err "$f names $line, which has no manifest"; return 1; }
  printf '%s\n' "$line"
}

# _nd_inst_write_file <path> <line>: replaces <path> atomically, mode 0600.
_nd_inst_write_file() {
  if [ -L "$1" ] || [ -L "$1.tmp" ]; then _nd_inst_err "refusing symlink $1"; return 1; fi
  ( umask 077 && printf '%s\n' "$2" >"$1.tmp" ) || return 1
  chmod 600 "$1.tmp" && mv -f "$1.tmp" "$1"
}

# _nd_inst_owned_dir <dir>: <dir> exists, is not a symlink, is ours, mode 0700.
_nd_inst_owned_dir() {
  local d="$1"
  if [ -L "$d" ]; then _nd_inst_err "refusing $d: it is a symlink"; return 1; fi
  if [ ! -d "$d" ]; then ( umask 077 && mkdir -p "$d" ) || return 1; fi
  if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ]; then
    _nd_inst_err "refusing $d: not a directory owned by $(id -un 2>/dev/null || echo this user) (or a symlink)"; return 1
  fi
  chmod 700 "$d"
}

# ─────────────────────────── runtime images ──────────────────────────────────

_nd_inst_image_exists() {
  case "$ND_INST_PLATFORM" in
    linux) podman image exists "$1" 2>/dev/null ;;
    macos) "${CONTAINER_BIN:-container}" image inspect "$1" >/dev/null 2>&1 ;;
  esac
}

# _nd_inst_image_id <ref>: the local image id (Linux) or index digest (macOS).
_nd_inst_image_id() {
  local id
  case "$ND_INST_PLATFORM" in
    linux) id="$(podman image inspect --format '{{.Id}}' "$1" 2>/dev/null)" || id="" ;;
    macos)
      # `container image inspect` prints JSON; the first digest is the index's.
      # The image must exist; a JSON shape without a readable digest is
      # recorded as unknown rather than failing the install.
      local js
      js="$("${CONTAINER_BIN:-container}" image inspect "$1" 2>/dev/null)" \
        || { _nd_inst_err "image $1 not found"; return 1; }
      id="$(printf '%s\n' "$js" | grep -oE '"digest"[[:space:]]*:[[:space:]]*"sha256:[0-9a-f]+"' | head -n 1 \
        | sed -E 's/.*sha256:([0-9a-f]+)"$/\1/')" || id=""
      if [ -z "$id" ]; then
        _nd_inst_err "warning: no digest in the inspect output of $1; recording its id as unknown"
        echo unknown; return 0
      fi ;;
  esac
  id="${id#sha256:}"
  case "$id" in ''|*[!0-9a-f]*) _nd_inst_err "cannot read the image id of $1"; return 1 ;; esac
  printf '%s\n' "$id"
}

# _nd_inst_record_image <role> <ref>: the image row for a prepared image.
_nd_inst_record_image() {
  local id
  id="$(_nd_inst_image_id "$2")" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" image "$1" "$2" "$id"
}

_nd_inst_image_rm() {
  case "$ND_INST_PLATFORM" in
    linux) podman image rm "$@" >/dev/null 2>&1 || true ;;
    macos) "${CONTAINER_BIN:-container}" image rm "$@" >/dev/null 2>&1 || true ;;
  esac
}

# _nd_inst_rollback_status <previous gen|none>: none, available or missing.
_nd_inst_rollback_status() {
  local prev="$1" m rows ref n=0
  [ "$prev" != none ] || { echo none; return 0; }
  m="$ND_INST_STATE/generations/$prev/prepare.tsv"
  rows="$(nd_install_manifest_images "$m" 2>/dev/null)" || { echo missing; return 0; }
  while IFS="$ND_INST_TAB" read -r _ ref _; do
    [ -n "$ref" ] || continue
    n=$((n + 1))
    _nd_inst_image_exists "$ref" || { echo missing; return 0; }
  done <<EOF
$rows
EOF
  if [ "$n" -gt 0 ]; then echo available; else echo missing; fi
}

# ─────────────────────────── preparation: common ─────────────────────────────

# nd_install_state_dir: the platform's install state directory.
nd_install_state_dir() {
  case "$ND_INST_PLATFORM" in
    linux) printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-install" ;;
    macos) printf '%s\n' "$HOME/Library/Application Support/nice-dns-install" ;;
    *) _nd_inst_err "unknown platform '$ND_INST_PLATFORM'"; return 1 ;;
  esac
}

# _nd_inst_step <1|2|3|4|rollback>: the install's step lines, on stdout, each
# printed when its step starts. The UIs read them (docs/cli-contract.md), so a
# change here is a change to the contract.
_nd_inst_step() {
  case "$1" in
    1) echo "▸ Step 1/4 prepare: Prepare the new images" ;;
    2) echo "▸ Step 2/4 replace: Replace the running stack" ;;
    3) echo "▸ Step 3/4 connect: Wait for Tor to connect" ;;
    4) echo "▸ Step 4/4 confirm: Confirm that DNS answers" ;;
    rollback) echo "▸ Step rollback: Put the earlier stack back" ;;
  esac
}

# Which UI this machine gets (terminal UI plan, ARCH-03): the owner's choice,
# auto|window|terminal|none, is NICE_DNS_UI (`nice-dns ... --ui`, or set on the
# README's line). Without one the running install's record answers, so a
# switch, an update and a reinstall keep it; a record from before it means
# auto. auto looks for a desktop: a session file in /usr/share/xsessions or
# /usr/share/wayland-sessions (Ubuntu Server reports graphical.target with no
# desktop, so the systemd target says nothing). ND_INST_SHARE is /usr/share
# for the fixture tests. macOS has only the window.
_nd_inst_ui_known() {
  case "$ND_INST_PLATFORM:$1" in *:auto|*:window|linux:terminal|linux:none) return 0 ;; esac
  return 1
}

_nd_inst_desktop() {
  local d f
  d="${ND_INST_SHARE:-${ND_INST_ROOT:-}/usr/share}"
  for f in "$d"/xsessions/*.desktop "$d"/wayland-sessions/*.desktop; do
    [ ! -f "$f" ] || return 0
  done
  return 1
}

# _nd_inst_ui_choose: sets ND_INST_UI, the choice as it is recorded, and
# ND_INST_UI_PICK, the UI this install publishes. After ND_INST_PREV is read.
_nd_inst_ui_choose() {
  local m="$ND_INST_STATE/generations/$ND_INST_PREV/prepare.tsv" why
  ND_INST_UI="${NICE_DNS_UI:-}"
  if [ -z "$ND_INST_UI" ] && [ "$ND_INST_PREV" != none ]; then
    ND_INST_UI="$(awk -F '\t' '$1 == "ui" { print $2; exit }' "$m" 2>/dev/null)" || ND_INST_UI=""
  fi
  _nd_inst_ui_known "$ND_INST_UI" || ND_INST_UI=auto
  ND_INST_UI_PICK="$ND_INST_UI" why="chosen with --ui $ND_INST_UI"
  if [ "$ND_INST_UI" = auto ]; then
    if [ "$ND_INST_PLATFORM" != linux ]; then
      ND_INST_UI_PICK=window why="the one macOS has"
    elif _nd_inst_desktop; then
      ND_INST_UI_PICK=window why="this machine has a desktop"
    else
      ND_INST_UI_PICK=terminal why="this machine has no desktop"
    fi
  fi
  case "$ND_INST_UI_PICK" in
    window) echo "  UI: the window ($why)" ;;
    terminal) echo "  UI: the terminal UI ($why)" ;;
    none) echo "  UI: none ($why)" ;;
  esac
}

# _nd_inst_ui_installed: window, terminal or none, the program that is there.
_nd_inst_ui_installed() {
  local d
  if [ "$ND_INST_PLATFORM" != linux ]; then
    if [ -d "$(_nd_inst_gui_app)" ]; then echo window; else echo none; fi
    return 0
  fi
  for d in "$HOME/.local/bin" "$(_nd_inst_command_fallback_dir)"; do
    if [ -x "$d/nice-dns-gui" ]; then echo window; return 0; fi
    if [ -x "$d/nice-dns-tui" ]; then echo terminal; return 0; fi
  done
  echo none
}

# nd_install_begin <linux|macos> <entrypoint> <standard|hardened> <variant> <branch>:
# records the staged source, allocates the generation and writes its manifest.
nd_install_begin() {
  ND_INST_PLATFORM="$1" ND_INST_ENTRY="$2" ND_INST_PIHOLE="$3" ND_INST_VARIANT="$4" ND_INST_BRANCH="$5"
  case "$ND_INST_PLATFORM" in linux|macos) ;; *) _nd_inst_err "unknown platform '$1'"; return 1 ;; esac
  case "$ND_INST_PIHOLE" in standard|hardened) ;; *) _nd_inst_err "unknown pihole '$3'"; return 1 ;; esac
  case "$ND_INST_VARIANT" in haproxy|socat) ;; *) _nd_inst_err "unknown variant '$4'"; return 1 ;; esac
  # A usage error, as the command's --ui: exit 2, nothing changed.
  if [ -n "${NICE_DNS_UI:-}" ] && ! _nd_inst_ui_known "$NICE_DNS_UI"; then
    if [ "$ND_INST_PLATFORM" = linux ]; then _nd_inst_err "NICE_DNS_UI takes auto, window, terminal or none, not '$NICE_DNS_UI'"
    else _nd_inst_err "NICE_DNS_UI takes auto or window on macOS, not '$NICE_DNS_UI'"; fi
    return 2
  fi
  case "${ND_INST_ORIGIN:-}" in checkout|clone) ;; *) _nd_inst_err "the source tree was not staged"; return 1 ;; esac
  [ -d "${ND_INST_SRC:-}" ] || { _nd_inst_err "no source tree at '${ND_INST_SRC:-}'"; return 1; }
  ND_INST_TREE="$ND_INST_SRC"
  _nd_inst_step 1
  # Before anything changes: a late refusal had already updated packages, begun
  # a generation and tagged images (live 2026-10-31).
  if [ "$ND_INST_PIHOLE" = hardened ]; then _nd_inst_hardened_base_dir >/dev/null || return 1; fi

  # Source generation: the staged tree's commit and whether it has local
  # changes to tracked files (untracked files, such as locally built
  # bridge-eval binaries, do not count).
  local c="" gens tries=0 kept
  # The kept source has no git of its own: it carries the commit it was kept
  # from. Read first, so a git repository above it (a dotfiles $HOME) never
  # answers for it.
  kept="$(_nd_inst_kept_commit "$ND_INST_SRC")" || kept=""
  [ -n "$kept" ] || c="$(git -C "$ND_INST_SRC" rev-parse HEAD 2>/dev/null)" || c=""
  case "$c" in ''|*[!0-9a-f]*) c=unknown ;; esac
  [ "${#c}" -ge 12 ] || c=unknown
  ND_INST_COMMIT="$c"
  if [ -n "$kept" ]; then
    ND_INST_COMMIT="${kept%% *}"
    ND_INST_DIRTY="${kept#* }"
  elif [ "$c" = unknown ]; then
    ND_INST_DIRTY=unknown
  elif [ -n "$(git -C "$ND_INST_SRC" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    ND_INST_DIRTY=1
  else
    ND_INST_DIRTY=0
  fi

  ND_INST_STATE="$(nd_install_state_dir)" || return 1
  _nd_inst_owned_dir "$ND_INST_STATE" || return 1
  gens="$ND_INST_STATE/generations"
  _nd_inst_owned_dir "$gens" || return 1
  ND_INST_PREV="$(nd_install_read_current "$ND_INST_STATE")" || return 1
  [ -n "$ND_INST_PREV" ] || ND_INST_PREV=none
  while :; do
    ND_INST_GEN="$(nd_install_generation_id "$ND_INST_COMMIT")" || return 1
    if [ ! -e "$gens/$ND_INST_GEN" ] && [ ! -L "$gens/$ND_INST_GEN" ]; then break; fi
    tries=$((tries + 1))
    [ "$tries" -lt 3 ] || { _nd_inst_err "generation $ND_INST_GEN already exists"; return 1; }
    sleep 1
  done
  _nd_inst_owned_dir "$gens/$ND_INST_GEN" || return 1
  ND_INST_MANIFEST="$gens/$ND_INST_GEN/prepare.tsv"

  local rb
  rb="$(_nd_inst_rollback_status "$ND_INST_PREV")"
  _nd_inst_manifest_init "$ND_INST_MANIFEST" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" generation "$ND_INST_GEN" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" platform "$ND_INST_PLATFORM" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" entrypoint "$ND_INST_ENTRY" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pihole "$ND_INST_PIHOLE" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" variant "$ND_INST_VARIANT" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" branch "$ND_INST_BRANCH" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" source_origin "$ND_INST_ORIGIN" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" source_commit "$ND_INST_COMMIT" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" source_dirty "$ND_INST_DIRTY" &&
  _nd_inst_manifest_row "$ND_INST_MANIFEST" previous "$ND_INST_PREV" || return 1
  if [ "$rb" = none ]; then
    _nd_inst_manifest_row "$ND_INST_MANIFEST" rollback none || return 1
  else
    _nd_inst_manifest_row "$ND_INST_MANIFEST" rollback "$ND_INST_PREV" "$rb" || return 1
  fi
  echo "▸ Preparing generation $ND_INST_GEN (source $ND_INST_ORIGIN, commit $ND_INST_COMMIT; previous $ND_INST_PREV, rollback $rb)"
  _nd_inst_ui_choose
  _nd_inst_manifest_row "$ND_INST_MANIFEST" ui "$ND_INST_UI" || return 1
  if [ "$ND_INST_UI_PICK" != window ]; then
    export ND_ROOT_SUDO_ONLY=1
    return 0
  fi
  # One process runs every pkexec of this install, so polkit asks once
  # (lib/root.sh, OD-11). It is started here, by the entrypoint's own shell.
  [ "$ND_INST_PLATFORM" != linux ] || nd_root_runner_start || true
}

# nd_install_config_dir: ~/.config/nice-dns, where bridges.env lives. Nothing
# else creates it on a fresh host, and the bridge service fails without it.
nd_install_config_dir() {
  local d="${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns"
  mkdir -p "$d" && chmod 700 "$d"
}

# ─────────────────────────── Pi-hole admin credential (Task 2.1) ─────────────
#
# Sub-plan 4 Task 2.1 (ARCH-06). One admin password per deployment, in
# ~/.local/state/nice-dns/secrets/pihole/pihole_webpassword (directory 0700,
# file 0600). An install generates it once and every later install keeps it;
# it is never printed, never a command argument, and a file that is not
# plainly ours (a symlink, another owner, readable by others, empty, more
# than one line) is refused before anything is interrupted rather than
# replaced. Both images read it through WEBPASSWORD_FILE
# (https://docs.pi-hole.net/docker/configuration/): Linux as the podman
# secret nice-dns-pihole-webpassword, macOS by mounting the directory
# read-only at /run/secrets (Apple's container cannot mount one file).

ND_INST_PH_SECRET=nice-dns-pihole-webpassword

# nd_install_pihole_secret_dir: the directory the macOS runs mount.
nd_install_pihole_secret_dir() {
  printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/secrets/pihole"
}

# nd_install_pihole_credential: provisions or keeps the password, hands it to
# podman on Linux and records it (by path) in the manifest.
nd_install_pihole_credential() {
  local base d f how n
  base="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns"
  d="$(nd_install_pihole_secret_dir)" f="$(nd_install_pihole_secret_dir)/pihole_webpassword"
  if [ -L "$base" ]; then _nd_inst_err "refusing $base: it is a symlink"; return 1; fi
  ( umask 077 && mkdir -p "$base" ) || return 1
  _nd_inst_owned_dir "$base/secrets" && _nd_inst_owned_dir "$d" || return 1
  if [ -e "$f" ] || [ -L "$f" ]; then
    if [ -L "$f" ] || [ ! -f "$f" ] || [ ! -O "$f" ]; then
      _nd_inst_err "refusing $f: not a regular file owned by $(id -un 2>/dev/null || echo this user)"; return 1
    fi
    # The mode from `ls`, not stat: stat's flags differ between GNU and macOS.
    # shellcheck disable=SC2012  # one known file name, mode column only
    case "$(ls -ln "$f" 2>/dev/null | cut -c1-10)" in
      -rw-------|-r--------) ;;
      *) _nd_inst_err "refusing $f: others can read it (chmod 600 it, or delete it for a new password)"; return 1 ;;
    esac
    n="$(wc -l <"$f" | tr -d ' ')"
    if [ ! -s "$f" ] || [ "$n" -gt 1 ] || [ -z "$(tr -d '[:space:]' <"$f")" ]; then
      _nd_inst_err "refusing $f: it must hold the admin password on one line (delete it for a new password)"; return 1
    fi
    how=kept
  else
    ( umask 077 && od -An -N24 -tx1 /dev/urandom | tr -d ' \n' >"$f.tmp" ) || return 1
    if [ "$(wc -c <"$f.tmp" | tr -d ' ')" != 48 ]; then rm -f "$f.tmp"; _nd_inst_err "could not generate the Pi-hole admin password"; return 1; fi
    printf '\n' >>"$f.tmp" && chmod 600 "$f.tmp" && mv -f "$f.tmp" "$f" || return 1
    how=created
  fi
  if [ "$ND_INST_PLATFORM" = linux ]; then
    # By path: the password is never an argument. --replace updates it for
    # new containers only; the running stack keeps its copy.
    podman secret create --replace "$ND_INST_PH_SECRET" "$f" >/dev/null || { _nd_inst_err "podman could not store the Pi-hole admin password as a secret"; return 1; }
  fi
  _nd_inst_manifest_row "$ND_INST_MANIFEST" credential pihole-admin "$f" "$how" || return 1
  if [ "$how" = created ]; then
    echo "  • Pi-hole admin password: generated, stored in $f (not shown; read it with: cat '$f')"
  else
    echo "  • Pi-hole admin password: kept from the previous install ($f)"
  fi
}

# _nd_inst_pihole_credential_remove: the uninstall's half.
_nd_inst_pihole_credential_remove() {
  local d
  d="$(nd_install_pihole_secret_dir)"
  if [ "$ND_INST_PLATFORM" = linux ]; then podman secret rm "$ND_INST_PH_SECRET" >/dev/null 2>&1 || true; fi
  if [ -L "$d" ]; then rm -f "$d"; else rm -rf "${d:?}"; fi
  rmdir "$(dirname "$d")" 2>/dev/null || true
}

# ─────────────────────────── instance state (Task 2.2) ───────────────────────
#
# Sub-plan 4 Task 2.2 (ARCH-06, design "Installers and persistence"). The state
# each deployment keeps across repair, reinstall and upgrade, and that only
# uninstall removes:
#   Tor state      Linux: volume nice-dns-tor-<proxy> (/app/data)
#                  macOS: ~/.local/state/nice-dns/tor-<proxy> (/app/data)
#   root anchor    volume nice-dns-unbound-anchor (/var/lib/unbound)
#   Pi-hole lists  volume nice-dns-pihole-lists (/var/lib/nice-dns-pihole)
#   Unbound route  host directory nd_platform_route_dir, mounted read-only at
#                  /etc/unbound/route (Sub-plan 5 Task 1.2, DEC-010); the
#                  controller changes the route in it (apply_route)
# plus the admin password above. Podman seeds a new named volume from the
# image's directory, owner included; Apple's container creates a fresh
# root-owned ext4 volume, so macOS creates them here and hands each to its
# image's user.
#
# The uid of Unbound's user is the image's own and can move with it
# (hardened-unbound v1.4.5: 100 to 101), and Unbound does not start on a
# volume another uid owns. So each install hands the kept volume to the user of
# the image it starts, and a rollback hands it back (BL-070).

ND_INST_STATE_VOLUMES="nice-dns-unbound-anchor nice-dns-pihole-lists"

# nd_install_macos_state_volumes: in the interruption window (nothing runs on
# dnsnet; the builds used the default network just before), after the images
# are activated.
nd_install_macos_state_volumes() {
  ND_INST_ANCHOR_MOVED=1
  _nd_inst_macos_volume nice-dns-unbound-anchor "unbound:$ND_INST_GEN" unbound &&
  _nd_inst_macos_volume nice-dns-pihole-lists "pi-hole:$ND_INST_GEN" pihole &&
  mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/tor-${ND_INST_VARIANT}"
}

# nd_install_linux_state_volumes: in the interruption window, before the new
# stack starts. A volume that does not exist yet is podman's to seed.
nd_install_linux_state_volumes() {
  podman volume exists nice-dns-unbound-anchor || return 0
  ND_INST_ANCHOR_MOVED=1
  _nd_inst_linux_volume nice-dns-unbound-anchor "localhost/unbound:$ND_INST_GEN" unbound
}

# _nd_inst_anchor_back: the rollback, with no container of the new stack left:
# the volume goes back to the user of the image that ran before, when this
# install moved it.
_nd_inst_anchor_back() {
  local saved
  [ "${ND_INST_ANCHOR_MOVED:-0}" = 1 ] || return 0
  saved="$(awk -F '\t' '$1 == "saved" && $2 ~ /(^|\/)unbound:latest$/ { print $3 }' "$ND_INST_MANIFEST")"
  case "$saved" in ''|absent) return 0 ;; esac
  "_nd_inst_${ND_INST_PLATFORM}_volume" nice-dns-unbound-anchor "$saved" unbound ||
    echo "! Unbound of the previous deployment may not start: its volume nice-dns-unbound-anchor was not given back to it. Run 'nice-dns reinstall' to repair it." >&2
}

# _nd_inst_linux_volume <volume> <image> <user>: what the volume holds belongs
# to <user> of <image>.
_nd_inst_linux_volume() {
  podman run --rm --network none --user 0 -v "$1:/mnt" --entrypoint /bin/busybox "$2" \
    sh -c "busybox chown -R $3:$3 /mnt" >/dev/null \
    || { _nd_inst_err "cannot hand the volume $1 to $3"; return 1; }
}

# _nd_inst_macos_volume <volume> <image> <user>: the volume exists, it and
# what it holds belong to <user> of <image>, and its root is mode 0700. The
# images keep busybox but not a chown applet.
_nd_inst_macos_volume() {
  "$CONTAINER_BIN" volume create "$1" >/dev/null 2>&1 || "$CONTAINER_BIN" volume inspect "$1" >/dev/null 2>&1 \
    || { _nd_inst_err "cannot create the volume $1"; return 1; }
  "$CONTAINER_BIN" run --rm --user 0 -v "$1:/mnt" --entrypoint /bin/busybox "$2" \
    sh -c "busybox chown -R $3:$3 /mnt && busybox chmod 700 /mnt" >/dev/null \
    || { _nd_inst_err "cannot hand the volume $1 to $3"; return 1; }
}

# ───────────────────── Unbound's route (Sub-plan 5 Task 1.2) ─────────────────
#
# DEC-010, ARCH-04. The host directory lib/recovery.sh manages (apply_route)
# is mounted into Unbound at /etc/unbound/route: the directory, never the
# single include, so a route change is an atomic rename Unbound sees. The
# install seeds it (seed_default_route) before Unbound first starts; a route
# already there is the controller's and is kept. It is an owned path, so a
# failed install puts it back as it was (or removes one it created).

# _nd_inst_route_dir: the platform adapter's route directory.
_nd_inst_route_dir() {
  # shellcheck disable=SC1090  # the platform adapter of the tree being installed
  ( . "${ND_INST_TREE:-$ND_INST_SRC}/lib/platform/$ND_INST_PLATFORM.sh" && nd_platform_route_dir )
}

# _nd_inst_route_call <function>: a lib/recovery.sh route function, run from
# the source tree for this platform. Exit 90, saying so, when that library
# does not load (BL-054); otherwise the function's status.
_nd_inst_route_call() {
  ND_PLATFORM="$ND_INST_PLATFORM" bash -c '. "$1/lib/recovery.sh" || { printf "nice-dns install: cannot load %s/lib/recovery.sh\n" "$1" >&2; exit 90; }; "$2"' _ "${ND_INST_TREE:-$ND_INST_SRC}" "$1"
}

# nd_install_check_route_dir: preparation, before anything changes. The
# path must be one a quadlet Volume= and a `-v` mount can carry (no space or
# colon), and an existing directory one the controller could use
# (lib/recovery.sh _nd_route_dir_ok): a symlink or a directory others can
# write fails the install, rather than Unbound falling back to its image
# default.
nd_install_check_route_dir() {
  local d out
  d="$(_nd_inst_route_dir)" || { _nd_inst_err "cannot name Unbound's route directory"; exit 1; }
  case "$d" in /*) ;; *) _nd_inst_err "Unbound's route directory '$d' is not an absolute path; nothing was changed."; exit 1 ;; esac
  case "$d" in *[!A-Za-z0-9._/-]*)
    _nd_inst_err "Unbound's route directory '$d' cannot be mounted (only A-Z a-z 0-9 . _ / - are allowed in the path); nothing was changed."
    exit 1 ;;
  esac
  [ -e "$d" ] || [ -L "$d" ] || return 0
  if ! out="$(ND_PLATFORM="$ND_INST_PLATFORM" bash -c '. "$1/lib/recovery.sh" && _nd_route_dir_ok "$2"' _ "${ND_INST_TREE:-$ND_INST_SRC}" "$d" 2>&1)"; then
    _nd_inst_err "Unbound's route directory is unusable: $out; nothing was changed."
    exit 1
  fi
}

# nd_install_seed_route: activation, before Unbound starts.
nd_install_seed_route() {
  local out d
  if ! out="$(_nd_inst_route_call seed_default_route 2>&1)"; then
    # No detail row (the library did not load, BL-054): the output is the reason.
    d="$(printf '%s\n' "$out" | awk -F '\t' '$1 == "detail" { print $2 }')"
    [ -n "$d" ] || d="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | head -n 1)"
    _nd_inst_err "cannot seed Unbound's route: $d"
    return 1
  fi
  case "$(printf '%s\n' "$out" | awk -F '\t' '$1 == "result" { print $2 }')" in
    kept) echo "  • Unbound keeps its route ($(_nd_inst_route_dir))." ;;
    recorded) echo "  • Unbound keeps its route: $(printf '%s\n' "$out" | awk -F '\t' '$1 == "route" { print $2 }') ($(_nd_inst_route_dir))." ;;
    *) echo "  • Unbound's route is seeded: $(printf '%s\n' "$out" | awk -F '\t' '$1 == "route" { print $2 }') ($(_nd_inst_route_dir))." ;;
  esac
  # An include without its record (BL-020): the detail says what was done.
  case "$(printf '%s\n' "$out" | awk -F '\t' '$1 == "detail" { print $2 }')" in
    "the route record was incomplete"*) echo "    $(printf '%s\n' "$out" | awk -F '\t' '$1 == "detail" { print $2 }')" ;;
  esac
}

# _nd_inst_state_remove: the uninstall's half, once the containers are gone.
_nd_inst_state_remove() {
  local v d
  d="$(_nd_inst_route_dir)"
  # Only what nice-dns manages there, then the directory if that emptied it:
  # the path comes from the environment and only the install checked it
  # (Stage 1 gate), so nothing else under it is ever removed.
  if [ -L "$d" ]; then
    rm -f "$d"
  elif [ -d "$d" ]; then
    rm -f "${d:?}/forward-route.conf" "$d/desired.tsv" "$d/.desired.tsv.tmp" \
      "$d/.forward-route.conf.staged" "$d/.forward-route.conf.prev" "$d/.forward-route.conf.prev.tmp" "$d/.forward-route.conf.seed"
    rmdir "$d" 2>/dev/null || echo "  • Unbound's route directory $d is not empty; its other files are left in place."
  fi
  if [ "$ND_INST_PLATFORM" = linux ]; then
    for v in $ND_INST_STATE_VOLUMES nice-dns-tor-haproxy nice-dns-tor-socat; do
      podman volume rm -f "$v" >/dev/null 2>&1 || true
    done
  else
    for v in $ND_INST_STATE_VOLUMES; do
      "${CONTAINER_BIN:-container}" volume rm "$v" >/dev/null 2>&1 || true
    done
    for v in haproxy socat; do
      d="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/tor-$v"
      if [ -L "$d" ]; then rm -f "$d"; else rm -rf "${d:?}"; fi
    done
  fi
}

# nd_install_finish: marks the generation activated, names it current and
# prunes generations older than the previous one. Only after a fully
# successful install.
nd_install_finish() {
  local d="$ND_INST_STATE/generations/$ND_INST_GEN" os
  _nd_inst_write_file "$d/activated" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  _nd_inst_write_file "$ND_INST_STATE/current" "$ND_INST_GEN" || return 1
  _nd_inst_forget_update_check
  _nd_inst_publish_command
  # The helper runs the kept source's root-ops (BL-063): when the source
  # could not be published, the helper from before goes back with it.
  if [ "$ND_INST_PLATFORM" = linux ]; then os=deb; else os=mac; fi
  if [ "$ND_INST_HELPER_REPLACED" = 1 ] && ! ND_INST_TREE="$(_nd_inst_source_dir)" _nd_root_held_is_tree "$os"; then
    _nd_inst_helper_undo || true
  fi
  ND_INST_HELPER_REPLACED=0
  rm -f "$d/previous-helper"
  _nd_inst_publish_ui
  _nd_inst_manifest_row "$ND_INST_MANIFEST" ui_installed "$(_nd_inst_ui_installed)" || true
  _nd_inst_prune
  _nd_inst_sudo_keepalive_stop
  nd_root_runner_stop
  echo "▸ Generation $ND_INST_GEN is active (previous: $ND_INST_PREV)."
}

# _nd_inst_forget_update_check: a cached update check (update-check.tsv,
# nice-dns-update-check/1) made for another commit or branch than this install
# is removed, so `status` says `unknown never-checked` until the next check
# rather than `current` for a commit that is no longer installed (found by the
# 2026-11-18 sweep's Sub-plan 2 demo on mint: `current` against d769e95 with
# a8c1151 installed). A check of this very commit and branch is kept.
_nd_inst_forget_update_check() {
  local f
  f="$( . "${ND_INST_TREE:-$ND_INST_SRC}/lib/status.sh" >/dev/null 2>&1 && _nd_st_paths "$ND_INST_PLATFORM" && printf '%s\n' "$ND_ST_STATE_DIR/update-check.tsv")" || return 0
  [ -f "$f" ] || return 0
  if [ "$(awk -F '\t' '$1 == "local_commit" { print $2; exit }' "$f")" = "$ND_INST_COMMIT" ] \
     && [ "$(awk -F '\t' '$1 == "branch" { print $2; exit }' "$f")" = "${ND_INST_BRANCH:-}" ]; then return 0; fi
  rm -f "$f"
}

# The `nice-dns` command and the source it uses when it runs off a checkout
# (WF-DNS-003). Published after a fully successful install, so a failed install
# leaves the earlier copies; each arrives by rename, so a reader sees a whole
# copy. Removed last by an uninstall that gave host DNS back: one that did not
# is retried with this same command. The command's directory follows the
# controller's rule (health/nice-dns-health pick_installed_bin).
ND_INST_SOURCE_ITEMS="deb mac lib health routes release pihole pihole-hardened unbound scripts install-deb.sh install-deb-hardened.sh install-mac.sh install-mac-hardened.sh nice-dns"

_nd_inst_source_dir() { printf '%s\n' "$HOME/.local/share/nice-dns/source"; }

# _nd_inst_tree_hash <dir>: one sha256 over the source items in <dir>: each
# regular file's sha256 and path, and each symlink's path and target, in
# byte order. Changes when any kept file is edited, added or removed (not
# on a mode change). Prints nothing when any step fails, which the reader
# takes as a changed tree: a failed tool must never hash every tree alike.
_nd_inst_tree_hash() {
  (
    set -o pipefail
    cd "$1" || exit 1
    # Each file as sha256sum lists it ("<hash>  <path>"), so recorded trees
    # still match; a file whose hash cannot be taken fails the tree (BL-021).
    # shellcheck disable=SC2086 # the item list is words
    files="$(find $ND_INST_SOURCE_ITEMS -type f -print0 | LC_ALL=C sort -z \
      | while IFS= read -r -d '' p; do h="$(_nd_sha_checked 64 "$p")" || exit 1; printf '%s  %s\n' "$h" "$p"; done)" || exit 1
    # shellcheck disable=SC2086 # the item list is words
    links="$(find $ND_INST_SOURCE_ITEMS -type l -print | LC_ALL=C sort)" || exit 1
    [ -n "$files" ] || exit 1
    {
      printf '%s\n' "$files"
      printf '%s\n' "$links" | while IFS= read -r l; do [ -z "$l" ] || printf 'link %s %s\n' "$l" "$(readlink "$l")"; done
    } | _nd_inst_sha_stdin
  ) 2>/dev/null
}

# _nd_sha_checked <64|16> [file]: the SHA-256 of <file> (of stdin without one)
# in hex, cut to that many characters; exit 1, nothing printed, unless the
# tool gave that many hex characters: no sha256 tool, or one that failed, is
# an unknown hash, never the hash of nothing (BL-021). The same function is in
# lib/health.sh, health/nice-dns-health and lib/install.sh.
_nd_sha_checked() { local n="$1" h; shift; if command -v sha256sum >/dev/null 2>&1; then h="$(sha256sum "$@" 2>/dev/null)"; else h="$(shasum -a 256 "$@" 2>/dev/null)"; fi || return 1; h="${h%%[![:xdigit:]]*}"; [ "${#h}" -ge "$n" ] || return 1; printf '%s\n' "${h:0:$n}"; }

# _nd_inst_sha_stdin: the sha256 of stdin, hex; exit 1 when it cannot be taken.
_nd_inst_sha_stdin() { _nd_sha_checked 64; }

# _nd_inst_kept_commit <dir>: "<commit> <dirty>" when <dir> is the kept
# source (physically) and its .source-commit, read as data (DEC-001), names a
# 40-hex commit; dirty is 1 once the kept files no longer hash as recorded.
# Prints nothing and returns 1 otherwise: any other tree stays unknown.
_nd_inst_kept_commit() {
  local d k f c dirty tree
  d="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
  k="$(cd "$(_nd_inst_source_dir)" 2>/dev/null && pwd -P)" || return 1
  [ "$d" = "$k" ] || return 1
  f="$d/.source-commit"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  [ "$(head -n 1 "$f")" = "$(printf 'schema\tnice-dns-source-commit/1')" ] || return 1
  c="$(awk -F '\t' '$1 == "commit" && NF == 2 { print $2; exit }' "$f")"
  dirty="$(awk -F '\t' '$1 == "dirty" && NF == 2 { print $2; exit }' "$f")"
  tree="$(awk -F '\t' '$1 == "tree" && NF == 2 { print $2; exit }' "$f")"
  case "$c" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#c}" -eq 40 ] || return 1
  case "$dirty" in 0|1) ;; *) dirty=1 ;; esac
  [ -n "$tree" ] && [ "$tree" = "$(_nd_inst_tree_hash "$d")" ] || dirty=1
  printf '%s %s\n' "$c" "$dirty"
}

_nd_inst_command_fallback_dir() {
  if [ "$ND_INST_PLATFORM" = linux ]; then
    printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/bin"
  else
    printf '%s\n' "$HOME/Library/Logs/nice-dns-health/bin"
  fi
}

_nd_inst_command_dir() {
  local d="$HOME/.local/bin"
  if { [ -d "$d" ] && [ -w "$d" ]; } || { [ ! -e "$d" ] && mkdir -p "$d" 2>/dev/null; }; then
    printf '%s\n' "$d"
    return 0
  fi
  d="$(_nd_inst_command_fallback_dir)"
  mkdir -p "$d" && printf '%s\n' "$d"
}

# _nd_inst_publish_source: 1 with the earlier copy still in place.
_nd_inst_publish_source() {
  local dst base new old item
  dst="$(_nd_inst_source_dir)"
  base="$(dirname "$dst")"
  mkdir -p "$base" || return 1
  # An earlier publish cut off between its two renames left the kept copy aside.
  if [ ! -e "$dst" ]; then
    for old in "$base"/.source.*.old; do
      [ -d "$old" ] && mv "$old" "$dst" && break
    done
  fi
  # A set-aside copy that could not go back is the only one: keep it.
  if [ ! -d "$dst" ]; then
    for old in "$base"/.source.*.old; do
      [ -d "$old" ] || continue
      echo "! The earlier nice-dns source set aside at $old could not be put back at $dst; it is kept there." >&2
      return 1
    done
  fi
  rm -rf "$base"/.source.*
  new="$(mktemp -d "$base/.source.XXXXXXXX")" || return 1
  old="$new.old"
  for item in $ND_INST_SOURCE_ITEMS; do
    cp -Rp "$ND_INST_SRC/$item" "$new/" || { rm -rf "${new:?}"; return 1; }
  done
  # The copy has no git: it records the commit it came from, its state and a
  # hash of its files (_nd_inst_kept_commit reads them back).
  printf 'schema\tnice-dns-source-commit/1\ncommit\t%s\ndirty\t%s\ntree\t%s\n' \
    "$ND_INST_COMMIT" "$ND_INST_DIRTY" "$(_nd_inst_tree_hash "$new")" >"$new/.source-commit" || { rm -rf "${new:?}"; return 1; }
  # nice-dns-helper refuses a tree that its group or others can write (a clone
  # under umask 002), and a reinstall --local runs from this copy.
  chmod -R go-w "$new" || { rm -rf "${new:?}"; return 1; }
  chmod 755 "$new"
  if [ -e "$dst" ]; then
    mv "$dst" "$old" || { rm -rf "${new:?}"; return 1; }
  fi
  if ! mv "$new" "$dst"; then
    [ ! -e "$old" ] || mv "$old" "$dst"
    rm -rf "${new:?}"
    return 1
  fi
  rm -rf "${old:?}"
}

_nd_inst_publish_command_file() {
  local d new
  d="$(_nd_inst_command_dir)" || return 1
  new="$d/.nice-dns.new.$$"
  cp "$ND_INST_SRC/nice-dns" "$new" && chmod 755 "$new" && mv -f "$new" "$d/nice-dns" && return 0
  rm -f "$new"
  return 1
}

# _nd_inst_publish_command: the stack is already running and pinned here, so a
# failure says so and leaves the install standing.
_nd_inst_publish_command() {
  if ! _nd_inst_publish_source; then
    echo "! Could not keep the source under $(_nd_inst_source_dir); the earlier copy stays." >&2
    return 0
  fi
  _nd_inst_publish_command_file \
    || echo "! Could not install the nice-dns command; the earlier copy stays." >&2
  return 0
}

# nd_install_command_notice: an install's last output. When the command's
# directory is not on the installer's PATH it gives the full path and the exact
# line to add; no shell profile is edited.
nd_install_command_notice() {
  local d
  # An install that went on without the helper or the GUI says so again, last.
  [ -z "${ND_INST_HELPER_NOTE:-}" ] || echo "$ND_INST_HELPER_NOTE"
  if [ -n "${ND_INST_GUI_NOTE:-}" ]; then
    echo "$ND_INST_GUI_NOTE"
  elif [ -n "${ND_INST_GUI_BIN:-}" ] && [ "$ND_INST_PLATFORM" != linux ]; then
    echo "The nice-dns menu-bar app: open $ND_INST_GUI_BIN"
  elif [ -n "${ND_INST_GUI_BIN:-}" ]; then
    echo "The nice-dns window: open nice-dns from the applications menu, or run $ND_INST_GUI_BIN"
  fi
  d="$(_nd_inst_command_dir)" || return 0
  [ -x "$d/nice-dns" ] || return 0
  if [ -n "${ND_INST_TUI_BIN:-}" ]; then
    case ":$PATH:" in
      *":$d:"*) echo "The nice-dns terminal UI is installed. Open it with: nice-dns ui" ;;
      *) echo "The nice-dns terminal UI is installed. Open it with: $d/nice-dns ui" ;;
    esac
  fi
  # shellcheck disable=SC2016  # $PATH is text for the reader's profile
  case ":$PATH:" in
    *":$d:"*) echo "Manage the stack with: nice-dns install|uninstall|reinstall|restart" ;;
    *) printf 'Manage the stack with %s/nice-dns; to run it as nice-dns, add this line to your shell profile: export PATH="%s:$PATH"\n' "$d" "$d" ;;
  esac
}

_nd_inst_command_remove() {
  local dst
  # The GUI first: its files sit beside the kept source.
  _nd_inst_gui_remove
  _nd_inst_tui_remove
  rm -f "$HOME/.local/bin/nice-dns" "$(_nd_inst_command_fallback_dir)/nice-dns"
  dst="$(_nd_inst_source_dir)"
  rm -rf "${dst:?}" "$(dirname "$dst")"/.source.*
  rmdir "$(dirname "$dst")" 2>/dev/null || true
}

# _nd_inst_prune: removes the generation-tagged images of every generation
# except the current and the previous one (ARCH-08: prior generations are kept
# for rollback), and marks them pruned. Of the pruned ones the 5 newest
# records stay; older directories go (BL-061: mint held 191). A symlink, or a
# name that is not a generation id, is not ours and is left alone.
_nd_inst_prune() {
  local d g keep="" rows ref old
  for g in "$ND_INST_GEN" "$ND_INST_PREV"; do
    [ "$g" != none ] || continue
    rows="$(nd_install_manifest_images "$ND_INST_STATE/generations/$g/prepare.tsv" 2>/dev/null)" || continue
    keep="$keep$ND_INST_NL$(printf '%s\n' "$rows" | awk -F '\t' '{ print $2 }')"
  done
  for d in "$ND_INST_STATE/generations"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    g="${d##*/}"
    nd_install_valid_generation "$g" || continue
    [ "$g" != "$ND_INST_GEN" ] && [ "$g" != "$ND_INST_PREV" ] || continue
    [ ! -e "$d/pruned" ] || continue
    rows="$(nd_install_manifest_images "$d/prepare.tsv" 2>/dev/null)" || continue
    while IFS="$ND_INST_TAB" read -r _ ref _; do
      [ -n "$ref" ] || continue
      if printf '%s\n' "$keep" | grep -qxF -- "$ref"; then continue; fi
      _nd_inst_image_rm "$ref"
    done <<EOF
$rows
EOF
    _nd_inst_write_file "$d/pruned" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || true
  done
  # Generation ids sort in install order (YYYYMMDDTHHMMSSZ-...).
  old="$(for d in "$ND_INST_STATE/generations"/*; do
      [ -d "$d" ] && [ ! -L "$d" ] && [ -e "$d/pruned" ] || continue
      g="${d##*/}"
      nd_install_valid_generation "$g" || continue
      [ "$g" != "$ND_INST_GEN" ] && [ "$g" != "$ND_INST_PREV" ] || continue
      printf '%s\n' "$g"
    done | LC_ALL=C sort -r | sed 1,5d)"
  for g in $old; do
    rm -rf "${ND_INST_STATE:?}/generations/${g:?}"
  done
}

# _nd_inst_generation_refs: every image ref any recorded generation tagged or
# pulled (uninstall removes them; a base a build pulled implicitly is not
# recorded and stays).
_nd_inst_generation_refs() {
  local sd d
  sd="$(nd_install_state_dir)" || return 0
  [ -d "$sd/generations" ] && [ ! -L "$sd" ] && [ ! -L "$sd/generations" ] || return 0
  for d in "$sd/generations"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    nd_install_manifest_images "$d/prepare.tsv" 2>/dev/null | awk -F '\t' '{ print $2 }'
    _nd_inst_manifest_check "$d/prepare.tsv" 2>/dev/null \
      && awk -F '\t' 'NR > 1 && $1 == "pulled" && NF >= 3 { print $3 }' "$d/prepare.tsv"
  done
}

# ─────────────────────────── transaction (Task 1.2) ──────────────────────────
#
# Sub-plan 4 Task 1.2 (ARCH-03 activate_install/rollback_install, ARCH-06,
# WF-DNS-003). Host DNS belongs to its owner until nice-dns pins it, and only
# the DNS helpers (deb/custom-dns-deb, mac/start-container-root.sh) ever
# write it: the pin, or the state recorded before nice-dns. So:
#   1. nd_install_check_owned: before any work, refuse when another owner
#      changed the host DNS after nice-dns pinned it.
#   2. nd_install_save_previous: before any pull, keep the deployment the
#      install replaces: its :latest images under pre-<gen> tags, and a copy of
#      its owned files (quadlets or agents, helpers, controller).
#   3. preparation (Task 1.1).
#   4. nd_install_<platform>_activate: record the owned DNS state (first
#      install only), hold the controller, interrupt, bring the new stack up,
#      wait until it answers, install the controller and check it, and only
#      then pin the host resolver and verify the pin.
# A failure at any point of step 4 (including an interrupt) rolls back: the
# new stack goes, the saved files and image tags come back, the previous
# stack and the controller restart, and a first install gives back the DNS
# state it recorded. No step points the host at a public resolver: during the
# outage the host keeps its pin, so it fails closed. The one exception is a
# first install on a Mullvad host whose loopback-only custom DNS answers
# nothing: there is no pin yet, and Mullvad's default DNS (its tunnel
# resolver) serves the host until the pin (BL-048).

# ND_INST_ROOT prefixes the root-owned paths for the fixture tests; empty on a
# host. ND_INST_READY_TRIES bounds the readiness wait (5 s apart): Tor's first
# bootstrap through obfs4 bridges takes 1-4 minutes, and more on a poor link.
ND_INST_ROOT="${ND_INST_ROOT:-}"
# shellcheck source=lib/root.sh
. "$(dirname "${BASH_SOURCE[0]}")/root.sh"
ND_INST_READY_TRIES="${ND_INST_READY_TRIES:-120}"
ND_INST_PROBE_NAME=cloudflare.com

# _nd_inst_dns_helper <verb>: the staged tree's DNS helper, as root.
_nd_inst_dns_helper() {
  case "$ND_INST_PLATFORM" in
    linux) nd_root_deb dns "$1" ;;
    macos) nd_root_mac agent "$1" ;;
  esac
}

# nd_install_check_owned: exits 3 when another owner changed the host DNS
# after nice-dns pinned it (nothing has been changed yet).
nd_install_check_owned() {
  local rc=0
  _nd_inst_dns_helper check || rc=$?
  [ "$rc" = 0 ] && _nd_inst_sudo_keepalive
  case "$rc" in
    0) return 0 ;;
    3) _nd_inst_err "another owner changed the host DNS after nice-dns pinned it; nothing was changed."
       if [ "$ND_INST_PLATFORM" = linux ] && command -v mullvad >/dev/null 2>&1; then
         # Connected, Mullvad rewrites the pin unless its DNS is custom 127.0.0.1.
         _nd_inst_err "Mullvad is installed: if its DNS setting was changed, 'mullvad dns set custom 127.0.0.1' gives the pin back; then install again."
       fi
       _nd_inst_err "Run '$ND_INST_ENTRY uninstall' to restore the recorded state, then install again."
       exit 3 ;;
    *) _nd_inst_err "the DNS ownership check failed (exit $rc); nothing was changed."; exit 1 ;;
  esac
}

# _nd_inst_sudo_keepalive: refreshes the sudo credential (never prompts) every
# ND_INST_SUDO_KEEPALIVE seconds (default 50; 0 disables) while this install
# runs, so a rollback many minutes after the first prompt (bridge selection,
# Tor bootstrap) can still use sudo. The loop ends with the install.
_nd_inst_sudo_keepalive() {
  local every="${ND_INST_SUDO_KEEPALIVE:-50}" parent=$$
  [ "$every" != 0 ] || return 0
  [ -z "${ND_INST_KEEPALIVE_PID:-}" ] || return 0
  # Root steps through the helper hold no sudo ticket: a refresh would only
  # log a failed sudo (a password is required; COMMAND=validate). On macOS
  # outside the login session (ssh) root-ops' `runtime` runs through sudo
  # even then, so the ticket nd_install_macos_check_session took is kept
  # (Stage 2 gate review I1).
  case "$ND_INST_PLATFORM" in
    linux) ! _nd_root_helper_deb >/dev/null 2>&1 || return 0 ;;
    macos) [ "$(launchctl managername 2>/dev/null)" != Aqua ] || ! _nd_root_helper_mac >/dev/null 2>&1 || return 0 ;;
  esac
  ( while sleep "$every"; do
      kill -0 "$parent" 2>/dev/null || exit 0
      sudo -n -v 2>/dev/null || exit 0
    done ) >/dev/null 2>&1 &
  ND_INST_KEEPALIVE_PID=$!
}

_nd_inst_sudo_keepalive_stop() {
  [ -n "${ND_INST_KEEPALIVE_PID:-}" ] || return 0
  kill "$ND_INST_KEEPALIVE_PID" 2>/dev/null || true
  ND_INST_KEEPALIVE_PID=""
}

_nd_inst_dns_addr() { if [ "$ND_INST_PLATFORM" = linux ]; then echo 127.0.0.1; else echo 172.31.240.250; fi; }

# _nd_inst_latest_refs: the :latest references a deployment runs.
_nd_inst_latest_refs() {
  case "$ND_INST_PLATFORM" in
    linux) printf '%s\n' localhost/unbound:latest localhost/pi-hole:latest localhost/pi-hole-hardened-base:latest \
             docker.io/sureserver/tor-haproxy:latest docker.io/sureserver/tor-socat:latest ;;
    macos) printf '%s\n' unbound:latest pi-hole:latest pi-hole-hardened-base:latest \
             docker.io/sureserver/tor-haproxy:latest docker.io/sureserver/tor-socat:latest ;;
  esac
}

# _nd_inst_saved_ref <ref>: where <ref> is kept for this generation's rollback.
_nd_inst_saved_ref() {
  local n="${1%:latest}"
  n="${n##*/}"
  case "$ND_INST_PLATFORM" in
    linux) printf 'localhost/%s:pre-%s\n' "$n" "$ND_INST_GEN" ;;
    macos) printf '%s:pre-%s\n' "$n" "$ND_INST_GEN" ;;
  esac
}

_nd_inst_image_tag() {
  case "$ND_INST_PLATFORM" in
    linux) podman tag "$1" "$2" ;;
    macos) "${CONTAINER_BIN:-container}" image tag "$1" "$2" ;;
  esac
}

# _nd_inst_owned_paths: the files the deployment owns, one
# "kind<TAB>path<TAB>mode<TAB>user|root" line each (kind f or d).
_nd_inst_owned_paths() {
  local R="$ND_INST_ROOT" q u c f
  if [ "$ND_INST_PLATFORM" = linux ]; then
    q="${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd"
    u="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    for f in nice-dns.network nice-dns.pod unbound.container pi-hole.container tor-haproxy.container tor-socat.container \
             pi-hole.container.d/50-nice-dns-caps.conf; do
      printf 'f\t%s\t644\tuser\n' "$q/$f"
    done
    for f in nice-dns-fetch-bridges.service nice-dns-health.service nice-dns-health.timer \
             nice-dns-health-bridges.service nice-dns-health-bridges.timer \
             nice-dns-health-update.service nice-dns-health-update.timer; do
      printf 'f\t%s\t644\tuser\n' "$u/$f"
    done
    printf 'f\t%s\t644\tuser\n' "${XDG_CONFIG_HOME:-$HOME/.config}/containers/containers.conf.d/90-nice-dns-firewall.conf"
    printf 'f\t%s\t755\tuser\n' "$HOME/.local/bin/nice-dns-fetch-bridges" "$HOME/.local/bin/nice-dns-health" \
      "${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns-health/bin/nice-dns-health"
    printf 'd\t%s\t755\tuser\n' "${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health"
    printf 'd\t%s\t755\tuser\n' "$(_nd_inst_route_dir)"
    printf 'f\t%s\t755\troot\n' "$R/usr/bin/custom-dns-deb" "$R/etc/NetworkManager/dispatcher.d/90-nice-dns-pin" \
      "$R/etc/NetworkManager/dispatcher.d/91-nice-dns-ipv6" "$R/etc/NetworkManager/dispatcher.d/pre-up.d/91-nice-dns-ipv6"
    printf 'f\t%s\t644\troot\n' "$R/etc/systemd/system/custom-dns-deb.service" "$R/etc/NetworkManager/conf.d/90-nice-dns.conf" \
      "$R/etc/sysctl.d/99-nice-dns-disable-ipv6.conf" \
      "$R/etc/sysctl.d/99-podman-privileged-ports.conf" \
      "$R/etc/systemd/system/NetworkManager-wait-online.service.d/10-wait-for-connectivity.conf"
  else
    for f in start-container health health-bridges health-update bridge-eval; do
      printf 'f\t%s\t644\tuser\n' "$HOME/Library/LaunchAgents/org.nice-dns.$f.plist"
    done
    printf 'f\t%s\t755\tuser\n' "$HOME/.local/bin/nice-dns-health" "$HOME/Library/Logs/nice-dns-health/bin/nice-dns-health"
    printf 'd\t%s\t755\tuser\n' "$HOME/Library/Application Support/nice-dns-health"
    printf 'd\t%s\t755\tuser\n' "$(_nd_inst_route_dir)"
    for f in start-container.sh start-container-root.sh nice-dns-fetch-bridges.sh nice-dns-bridge-eval.sh; do
      printf 'f\t%s\t755\troot\n' "$R/usr/local/sbin/$f"
    done
    printf 'f\t%s\t440\troot\n' "$R/etc/sudoers.d/start-container"
  fi
}

# nd_install_save_previous: keeps the deployment this install replaces, before
# any pull can move a :latest tag. Sets ND_INST_HAD_DEPLOY and ND_INST_RB.
nd_install_save_previous() {
  local ref saved kind p mode who n=0 rows rc
  ND_INST_RB="$ND_INST_STATE/generations/$ND_INST_GEN/rollback"
  _nd_inst_owned_dir "$ND_INST_RB" || return 1
  if [ "$ND_INST_PLATFORM" = linux ]; then
    [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd/pi-hole.container" ] && ND_INST_HAD_DEPLOY=1 || ND_INST_HAD_DEPLOY=0
  else
    [ -f "$HOME/Library/LaunchAgents/org.nice-dns.start-container.plist" ] && ND_INST_HAD_DEPLOY=1 || ND_INST_HAD_DEPLOY=0
  fi
  _nd_inst_manifest_row "$ND_INST_MANIFEST" replaces "$( [ "$ND_INST_HAD_DEPLOY" = 1 ] && echo deployment || echo nothing)" || return 1
  if [ "$ND_INST_PLATFORM" = macos ] && ! command -v "${CONTAINER_BIN:-container}" >/dev/null 2>&1; then
    rows=""   # no runtime yet: nothing to keep
  else
    rows="$(_nd_inst_latest_refs)"
  fi
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    if _nd_inst_image_exists "$ref"; then
      saved="$(_nd_inst_saved_ref "$ref")"
      _nd_inst_image_tag "$ref" "$saved" || return 1
      _nd_inst_manifest_row "$ND_INST_MANIFEST" saved "$ref" "$saved" || return 1
      _nd_inst_record_image saved "$saved" || return 1
    else
      _nd_inst_manifest_row "$ND_INST_MANIFEST" saved "$ref" absent || return 1
    fi
  done <<EOF
$rows
EOF
  if [ "$ND_INST_HAD_DEPLOY" = 1 ] && ! awk -F '\t' '$1 == "saved" && $2 ~ /(^|\/)(unbound|pi-hole):latest$/ && $3 != "absent" { f = 1 } END { exit !f }' "$ND_INST_MANIFEST"; then
    _nd_inst_err "a deployment is installed, but its images were not found (is the container runtime running?); refusing: it could not be rolled back to"
    return 1
  fi
  : >"$ND_INST_RB/files.tsv" && chmod 600 "$ND_INST_RB/files.tsv" || return 1
  while IFS="$ND_INST_TAB" read -r kind p mode who; do
    [ -n "$kind" ] || continue
    n=$((n + 1))
    if [ "$kind" = d ]; then
      if [ -d "$p" ] && [ ! -L "$p" ]; then
        cp -Rp "$p" "$ND_INST_RB/s$n" || return 1
        printf 'd\t%s\ts%s\t%s\t%s\n' "$p" "$n" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
      else
        printf 'd\t%s\tabsent\t%s\t%s\n' "$p" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
      fi
    elif [ "$who" = root ]; then
      # root-ops prints the file (exit 4: absent); the copy lands in our 0700 state dir.
      rc=0
      if [ "$ND_INST_PLATFORM" = linux ]; then
        ( umask 077 && nd_root_deb save-previous "$p" >"$ND_INST_RB/s$n" ) || rc=$?
      else
        ( umask 077 && nd_root_mac save-previous "$p" >"$ND_INST_RB/s$n" ) || rc=$?
      fi
      if [ "$rc" = 0 ]; then
        printf 'f\t%s\ts%s\t%s\t%s\n' "$p" "$n" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
      elif [ "$rc" = 4 ]; then
        rm -f "$ND_INST_RB/s$n"
        printf 'f\t%s\tabsent\t%s\t%s\n' "$p" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
      else
        return 1
      fi
    elif [ -f "$p" ] && [ ! -L "$p" ]; then
      cp -p "$p" "$ND_INST_RB/s$n" || return 1
      printf 'f\t%s\ts%s\t%s\t%s\n' "$p" "$n" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
    else
      printf 'f\t%s\tabsent\t%s\t%s\n' "$p" "$mode" "$who" >>"$ND_INST_RB/files.tsv"
    fi
  done <<EOF
$(_nd_inst_owned_paths)
EOF
}

# _nd_inst_restore_files: puts every saved owned file back, and removes the
# ones that did not exist before.
_nd_inst_restore_files() {
  local kind p s mode who rc
  [ -f "${ND_INST_RB:-}/files.tsv" ] || return 0
  while IFS="$ND_INST_TAB" read -r kind p s mode who; do
    [ -n "$kind" ] || continue
    if [ "$kind" = d ]; then
      rm -rf "${p:?}"
      [ "$s" = absent ] || cp -Rp "$ND_INST_RB/$s" "$p"
    elif [ "$who" = root ] && [ "$ND_INST_PLATFORM" = linux ]; then
      # root-ops takes the bytes on stdin; the path and mode are its own list's.
      rc=0
      if [ "$s" = absent ]; then
        nd_root_deb restore "$p" absent || rc=$?
      else
        nd_root_deb restore "$p" - <"$ND_INST_RB/$s" || rc=$?
      fi
      [ "$rc" = 0 ] || echo "! $p was not restored (root-ops exit $rc); the next install or uninstall puts it right." >&2
    elif [ "$who" = root ]; then
      # A sudoers rule that does not pass visudo is not restored (exit 5).
      rc=0
      if [ "$s" = absent ]; then
        nd_root_mac restore "$p" absent || rc=$?
      else
        nd_root_mac restore "$p" - <"$ND_INST_RB/$s" || rc=$?
      fi
      if [ "$rc" = 5 ]; then
        echo "! The saved $p does not pass visudo; not restoring it. The start-container agent cannot run its root helper until the next install." >&2
      elif [ "$rc" != 0 ]; then
        echo "! $p was not restored (root-ops exit $rc); the next install or uninstall puts it right." >&2
      fi
    elif [ "$s" = absent ]; then
      rm -f "$p"
    else
      mkdir -p "$(dirname "$p")" && cp -p "$ND_INST_RB/$s" "$p" && chmod "$mode" "$p"
    fi
  done <"$ND_INST_RB/files.tsv"
}

# _nd_inst_restore_tags: :latest back on the images the replaced deployment ran;
# a :latest this install added goes.
_nd_inst_restore_tags() {
  local ref saved
  while IFS="$ND_INST_TAB" read -r ref saved; do
    [ -n "$ref" ] || continue
    if [ "$saved" = absent ]; then
      _nd_inst_image_exists "$ref" && _nd_inst_image_rm "$ref"
    else
      _nd_inst_image_tag "$saved" "$ref"
    fi
  done <<EOF
$(awk -F '\t' 'NR > 1 && $1 == "saved" { print $2 "\t" $3 }' "$ND_INST_MANIFEST")
EOF
}

# nd_install_hold_controller: stops the controller's schedules for the
# transaction, so its recovery never acts on a stack the install is replacing.
# It leaves a note, `<pid> <epoch>`, in the install's state directory:
# lib/status.sh prints it as `controller held` while that process lives.
nd_install_hold_controller() {
  local u p sd
  ND_INST_HELD=""
  if sd="$(nd_install_state_dir)" && [ -d "$sd" ]; then
    { printf '%s %s\n' "$$" "$(date +%s)" >"$sd/held"; } 2>/dev/null || true
  fi
  if [ "$ND_INST_PLATFORM" = linux ]; then
    for u in nice-dns-health.timer nice-dns-health-bridges.timer nice-dns-health-update.timer; do
      if systemctl --user is-active --quiet "$u" 2>/dev/null; then
        systemctl --user stop "$u"
        ND_INST_HELD="$ND_INST_HELD $u"
      fi
    done
  else
    for p in "$HOME/Library/LaunchAgents/org.nice-dns.health.plist" "$HOME/Library/LaunchAgents/org.nice-dns.health-bridges.plist" \
             "$HOME/Library/LaunchAgents/org.nice-dns.health-update.plist"; do
      # `nice-dns-health stop` unloads every schedule and keeps the plists; a
      # stopped one is not held, so the release does not load it. It is still
      # unloaded here: a stop from before the update check left the bridge
      # refresh loaded, and nothing may act during the transaction.
      if [ -e "$HOME/Library/Application Support/nice-dns-health/schedule-stopped" ]; then
        [ -f "$p" ] && { launchctl unload "$p" 2>/dev/null || true; }
        continue
      fi
      if [ -f "$p" ]; then
        launchctl unload "$p" 2>/dev/null || true
        ND_INST_HELD="$ND_INST_HELD $p"
      fi
    done
  fi
}

# _nd_inst_release_controller: restarts the schedules held (rollback only; a
# successful install's controller install starts its own).
_nd_inst_release_controller() {
  local x
  for x in $ND_INST_HELD; do
    if [ "$ND_INST_PLATFORM" = linux ]; then
      systemctl --user start "$x"
    else
      [ -f "$x" ] && launchctl load "$x"
    fi
  done
}

# nd_install_wait_ready: the new chain answers an ordinary query at the
# address the host will be pinned to, within ND_INST_READY_TRIES x 5 s. That is
# a limit on the clock too: the probes take time on top of each pause, and 120
# tries took 935 s (mint, 2026-10-31) while `restart` held the controller.
nd_install_wait_ready() {
  local i=0 addr limit=$((ND_INST_READY_TRIES * 5)) t0="$SECONDS"
  addr="$(_nd_inst_dns_addr)"
  echo "Waiting for the DNS chain to come up at $addr (Tor bootstrap takes 1-4 min)..."
  while [ "$i" -lt "$ND_INST_READY_TRIES" ] && [ $((SECONDS - t0)) -lt "$limit" ]; do
    if dig "@$addr" +time=3 +tries=1 +short "$ND_INST_PROBE_NAME" 2>/dev/null | grep -Eq '^[0-9.]+$'; then
      _nd_inst_route_probe && { echo "Chain is resolving, and Unbound resolves over its authenticated route."; return 0; }
      # A library that does not load will not load on the next try (BL-054).
      [ "$?" -ne 90 ] || return 1
    fi
    i=$((i + 1))
    sleep 5
  done
  _nd_inst_err "the new stack did not answer at $addr within $((ND_INST_READY_TRIES * 5)) s; not pinning the host resolver"
  return 1
}

# _nd_inst_route_probe: Unbound resolves over its own route in a fresh TLS
# session (nice-dns-unbound-start probe-route), so a Pi-hole answer from
# cache alone cannot pass the readiness wait (DEC-006). The image is built
# from this tree, so the probe must exist.
_nd_inst_route_probe() {
  local rc=0
  local err
  err="$(_nd_inst_route_call _nd_route_resolves 2>&1 >/dev/null)" || rc=$?
  # A library that did not load is said, never read as a route (BL-054).
  if [ "$rc" = 90 ]; then printf '%s\n' "$err" | grep 'cannot load ' >&2; return "$rc"; fi
  # A rolled-back generation may predate probe-route (exit 126/127): its Pi-hole
  # answer is then all there is to go on.
  if [ "${ND_INST_PROBE_OPTIONAL:-0}" = 1 ] && { [ "$rc" = 126 ] || [ "$rc" = 127 ]; }; then rc=0; fi
  return "$rc"
}

# _nd_inst_controller_entry: the installed controller's entrypoint.
_nd_inst_controller_entry() {
  local rec
  if [ "$ND_INST_PLATFORM" = linux ]; then
    rec="${XDG_DATA_HOME:-$HOME/.local/share}/nice-dns-health/install.tsv"
  else
    rec="$HOME/Library/Application Support/nice-dns-health/install.tsv"
  fi
  if [ -f "$rec" ] && [ ! -L "$rec" ]; then
    awk -F '\t' 'NR == 1 && $0 != "schema\tnice-dns-health-install/1" { exit } $1 == "entrypoint" { print $2; exit }' "$rec"
  else
    printf '%s\n' "$HOME/.local/bin/nice-dns-health"
  fi
}

# nd_install_controller_self_check: the installed controller loads its bundle.
nd_install_controller_self_check() {
  local ep
  ep="$(_nd_inst_controller_entry)"
  if [ -z "$ep" ] || [ ! -f "$ep" ]; then _nd_inst_err "the controller is not installed; not pinning the host resolver"; return 1; fi
  if ! bash "$ep" self-check >/dev/null; then _nd_inst_err "the installed controller fails its self-check; not pinning the host resolver"; return 1; fi
  echo "  • The controller is installed and passes its self-check."
}

# nd_install_verify_pin: the host resolver is pinned and the stack answers.
# With Mullvad, its own write after `mullvad dns set` lands within ~20 ms
# (measured 2026-10-12); the check is then made up to ND_INST_PIN_SETTLE_TRIES
# (5) times, 1 s apart (about 4 s in all).
nd_install_verify_pin() {
  local i=1 tries=1
  [ "${ND_INST_MULLVAD:-0}" = 1 ] && tries="${ND_INST_PIN_SETTLE_TRIES:-5}"
  until [ "$(_nd_inst_dns_helper status)" = pinned ]; do
    [ "$i" -lt "$tries" ] || { _nd_inst_err "the host resolver is not pinned after the pin"; return 1; }
    i=$((i + 1)); sleep 1
  done
  ND_INST_READY_TRIES=10 nd_install_wait_ready >/dev/null || return 1
}

# _nd_inst_begin_interruption: from here a failure rolls back.
_nd_inst_begin_interruption() {
  _nd_inst_step 2
  ND_INST_PHASE=interrupted ND_INST_PINNED=0
  trap '_nd_inst_exit_trap' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  # A reader that left ends this shell like the signals above, and must not
  # look like a success: without this, the EXIT trap sees status 0.
  trap 'exit 141' PIPE
}

_nd_inst_end_interruption() {
  ND_INST_PHASE="done"
  trap - INT TERM HUP PIPE
}

# _nd_inst_exit_trap: the entrypoint's EXIT trap once the interruption began:
# a failure rolls back; the staged copies are removed either way.
_nd_inst_exit_trap() {
  local rc=$?
  trap - EXIT
  # Nobody may read stdout or stderr any more. That must not end the rollback:
  # its first lines try both, and what cannot be read goes nowhere.
  trap '' PIPE
  set +e
  if [ "$rc" -ne 0 ] && [ "${ND_INST_PHASE:-}" = interrupted ]; then
    _nd_inst_step rollback 2>/dev/null || exec >/dev/null
    echo "✗ The install failed after the stack was interrupted (exit $rc); rolling back." >&2 || exec 2>/dev/null
    _nd_inst_rollback
  elif [ "$rc" -ne 0 ]; then
    # After the interruption ended (the rollback does this inside it).
    _nd_inst_helper_undo
  fi
  _nd_inst_sudo_keepalive_stop
  nd_root_runner_stop
  [ -z "${ND_INST_CLEANUP:-}" ] || rm -rf "${ND_INST_CLEANUP:?}"
  [ -z "${ND_INST_WORK:-}" ] || rm -rf "${ND_INST_WORK:?}"
  exit "$rc"
}

_nd_inst_rollback() {
  local back=1 dns_ok=1
  # A second Ctrl-C must not cut the recovery short.
  trap '' INT TERM HUP
  _nd_inst_manifest_row "$ND_INST_MANIFEST" status rolling-back
  if [ "$ND_INST_PLATFORM" = linux ]; then _nd_inst_linux_stop_new; else _nd_inst_macos_stop_new; fi
  _nd_inst_anchor_back
  # macOS: the builds and the volume hand-over may have wedged dnsnet before
  # the failure, and only a runtime restart heals it. The start-container
  # agent that brings a previous stack back cannot see a wedge with no
  # containers left to probe, so the rollback restarts the runtime itself,
  # as the forward path does before its stack (Tier-1, 2026-09-28).
  if [ "$ND_INST_PLATFORM" = macos ]; then nd_install_macos_fresh_datapath || true; fi
  # The runtime may be down (a failed restart in nd_install_macos_fresh_datapath).
  if [ "$ND_INST_PLATFORM" = macos ] && ! _nd_inst_mac_runtime status >/dev/null 2>&1; then
    _nd_inst_mac_runtime start >/dev/null 2>&1 || true
    local up=0 i=0
    while [ "$i" -lt 10 ]; do
      if _nd_inst_mac_runtime status >/dev/null 2>&1; then up=1; break; fi
      i=$((i + 1)); sleep 4
    done
    [ "$up" = 1 ] || echo "! The container runtime did not start again; run 'nice-dns restart' (the start agent starts it in your login session)." >&2
  fi
  if [ "$ND_INST_HAD_DEPLOY" = 0 ]; then
    # A first install: give back the DNS state recorded before it, or drop
    # the unused record when nothing was pinned.
    if [ "$ND_INST_PINNED" = 1 ]; then _nd_inst_dns_helper restore || dns_ok=0; else _nd_inst_dns_helper discard || dns_ok=0; fi
  fi
  # A reinstall that reached the profile step gives back what that step
  # changed (a first install's restore above already did; DEC-020).
  if [ "$ND_INST_HAD_DEPLOY" = 1 ] && [ "${ND_INST_V6_PROFILES:-0}" = 1 ]; then
    nd_root_deb profiles-undo ||
      echo "! A NetworkManager profile's IPv6 method was not given back (see above); run 'custom-dns-deb ipv6-profiles-undo' as root once NetworkManager answers." >&2
  fi
  # Mullvad's DNS setting as this install found it (Linux, BL-048).
  if [ "${ND_INST_MULLVAD_CHANGED:-0}" = 1 ]; then
    _nd_inst_mullvad_restore "$ND_INST_STATE/generations/$ND_INST_GEN/mullvad-dns.tsv" before_install || dns_ok=0
  fi
  _nd_inst_restore_files
  _nd_inst_restore_tags
  if [ "$ND_INST_PLATFORM" = linux ] && systemctl is-active --quiet NetworkManager 2>/dev/null; then
    nd_root_deb nm-reload
  fi
  # The helper last of the root steps: each one above ran through it.
  _nd_inst_helper_undo || true
  if [ "$ND_INST_HAD_DEPLOY" = 1 ]; then
    if [ "$ND_INST_PLATFORM" = linux ]; then
      systemctl --user daemon-reload
      systemctl --user start nice-dns-pod.service
    else
      launchctl load "$HOME/Library/LaunchAgents/org.nice-dns.start-container.plist"
    fi
  elif [ "$ND_INST_PLATFORM" = linux ]; then
    systemctl --user daemon-reload
  fi
  _nd_inst_release_controller
  if [ "$ND_INST_HAD_DEPLOY" = 1 ]; then
    # The previous stack must answer again; the rollback does not claim it.
    ND_INST_PROBE_OPTIONAL=1 nd_install_wait_ready >&2 || back=0
  fi
  if [ "$dns_ok" = 0 ]; then
    _nd_inst_manifest_row "$ND_INST_MANIFEST" status rolled-back-dns-not-restored
  else
    _nd_inst_manifest_row "$ND_INST_MANIFEST" status "$( [ "$back" = 1 ] && echo rolled-back || echo rolled-back-not-answering)"
  fi
  if [ "$ND_INST_HAD_DEPLOY" = 1 ] && [ "$back" = 1 ]; then
    echo "Rolled back to the previous deployment ($ND_INST_PREV), which answers again; host DNS stays pinned to it." >&2
  elif [ "$ND_INST_HAD_DEPLOY" = 1 ]; then
    echo "Rolled back to the previous deployment ($ND_INST_PREV), but it does not answer: host DNS stays pinned to it, so the host has no DNS (it fails closed, never public)." >&2
    echo "Check the stack (podman ps / container list) and its logs, or run the uninstall to restore the DNS recorded before nice-dns." >&2
  elif [ "$dns_ok" = 1 ]; then
    echo "Rolled back: nothing is installed and host DNS is as it was before the install." >&2
  else
    echo "Rolled back the stack, but host DNS was NOT given back (see the helper's message above): it may still point at nice-dns, which is not running." >&2
    echo "Fix the cause, then run '$ND_INST_ENTRY uninstall' to retry the restore; the record of the state before nice-dns is kept." >&2
  fi
}

# ─────────────────────────── release inputs (Task 1.3) ───────────────────────
#
# Sub-plan 4 Task 1.3 (ARCH-05, ARCH-08). Every image an install pulls or
# builds on is pinned in release/images.lock (reviewed; refreshed with
# scripts/update-images-lock.sh, docs/release-inputs.md): the proxy and the
# two build bases by multi-platform index digest, with their platforms,
# source commit and signer. Before anything is interrupted, an install checks
# the lock's shape, that this host's platform is supported, that the chosen
# proxy provides every interface this tree requires, and each signed image's
# signature when cosign is installed (ND_INST_REQUIRE_SIGNATURES=1 makes a
# missing cosign fatal). An unsigned upstream input is recorded as unsigned;
# no check is invented for it.

ND_INST_LOCK_SCHEMA='nice-dns-images-lock/1'

# _nd_inst_lock_image <role> <column>: one field of the lock's image row.
_nd_inst_lock_image() {
  awk -F '\t' -v r="$1" -v c="$2" '$1 == "image" && $2 == r { print $c; exit }' "$ND_INST_LOCK"
}

# _nd_inst_host_platform: this host as an OCI platform (containers are Linux;
# a Mac runs linux/arm64 guests).
_nd_inst_host_platform() {
  case "$(uname -m)" in
    x86_64|amd64) echo linux/amd64 ;;
    aarch64|arm64) echo linux/arm64 ;;
    armv7l|armv7*) echo linux/arm/v7 ;;
    riscv64) echo linux/riscv64 ;;
    *) echo "linux/$(uname -m)" ;;
  esac
}

# _nd_inst_lock_roles: the image roles this install uses.
_nd_inst_lock_roles() {
  printf 'proxy-%s\nunbound-base\n' "$ND_INST_VARIANT"
  if [ "$ND_INST_PIHOLE" = standard ]; then printf 'pihole-base\n'; else printf 'hardened-os\n'; fi
}

# nd_install_read_lock: validates the lock and this install's choices from it.
# Sets ND_INST_LOCK and ND_INST_PINNED_<role> (repository@digest); records the
# lock and the locked references in the manifest. Refuses (returns 1) on any
# problem; nothing has been interrupted yet.
nd_install_read_lock() {
  local lock="$ND_INST_TREE/release/images.lock" bad role plat sup ifc sha from
  ND_INST_LOCK="$lock"
  if [ -L "$lock" ] || [ ! -f "$lock" ]; then _nd_inst_err "no release/images.lock in the source tree"; return 1; fi
  [ "$(head -n 1 "$lock")" = "schema$ND_INST_TAB$ND_INST_LOCK_SCHEMA" ] \
    || { _nd_inst_err "$lock is not a $ND_INST_LOCK_SCHEMA lock"; return 1; }
  bad="$(awk -F '\t' '
    NR == 1 || /^#/ || NF == 0 { next }
    $1 == "supported" && NF == 2 && $2 ~ /^[a-z0-9]+\/[a-z0-9]+(\/v[0-9]+)?(,[a-z0-9]+\/[a-z0-9]+(\/v[0-9]+)?)*$/ { next }
    $1 == "issuer" && NF == 2 && $2 ~ /^https:\/\/[^[:space:]]+$/ { next }
    $1 == "image" && NF == 9 && $2 ~ /^[a-z0-9-]+$/ && $3 ~ /^docker\.io\/[a-z0-9._\/-]+$/ && $4 ~ /^[A-Za-z0-9._-]+$/ \
      && $5 ~ /^sha256:[0-9a-f]{64}$/ && $6 ~ /^[a-z0-9]+\/[a-z0-9]+(\/v[0-9]+)?(,[a-z0-9]+\/[a-z0-9]+(\/v[0-9]+)?)*$/ \
      && $7 != "" && $8 != "" && ($9 == "none" || $9 ~ /^https:\/\/[^[:space:]]+$/) { next }
    $1 == "unpublished" && NF == 4 { next }
    ($1 == "provides" || $1 == "requires") && NF == 3 && $2 ~ /^[a-z0-9-]+$/ && $3 ~ /^[a-z0-9-]+\/[0-9]+$/ { next }
    { print NR ": " $0; exit }' "$lock")"
  [ -z "$bad" ] || { _nd_inst_err "malformed row in $lock, line $bad"; return 1; }

  plat="$(_nd_inst_host_platform)"
  sup="$(awk -F '\t' '$1 == "supported" { print $2; exit }' "$lock")"
  case ",$sup," in *",$plat,"*) ;; *)
    _nd_inst_err "this host is $plat; nice-dns supports $sup (release/images.lock)"; return 1 ;;
  esac
  for role in $(_nd_inst_lock_roles); do
    [ -n "$(_nd_inst_lock_image "$role" 5)" ] || { _nd_inst_err "release/images.lock has no image for $role"; return 1; }
    case ",$(_nd_inst_lock_image "$role" 6)," in *",$plat,"*) ;; *)
      _nd_inst_err "the locked $role image has no $plat build"; return 1 ;;
    esac
  done
  # The interfaces this tree's controller, quadlets and routes need from the
  # proxy image must be provided by the one this install runs.
  # (Interface names are validated tokens, one per row.)
  while IFS= read -r ifc; do
    [ -n "$ifc" ] || continue
    awk -F '\t' -v r="proxy-$ND_INST_VARIANT" -v i="$ifc" '$1 == "provides" && $2 == r && $3 == i { f = 1 } END { exit !f }' "$lock" \
      || { _nd_inst_err "the locked tor-$ND_INST_VARIANT image does not provide $ifc, which this nice-dns needs; refusing before any change"; return 1; }
  done <<EOF
$(awk -F '\t' '$1 == "requires" && $2 == "proxy" { print $3 }' "$lock")
EOF

  ND_INST_PINNED_PROXY="$(_nd_inst_lock_image "proxy-$ND_INST_VARIANT" 3)@$(_nd_inst_lock_image "proxy-$ND_INST_VARIANT" 5)"
  ND_INST_PINNED_UNBOUND="$(_nd_inst_lock_image unbound-base 3)@$(_nd_inst_lock_image unbound-base 5)"
  ND_INST_PINNED_PIHOLE="$(_nd_inst_lock_image pihole-base 3)@$(_nd_inst_lock_image pihole-base 5)"
  ND_INST_PINNED_HARDENED_OS="" ND_INST_HARDENED_OS_NAME=""
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    # The base's Dockerfile builds FROM a floating tag (it is a verbatim copy
    # of pi-hole-hardened's); the install builds it on the locked digest
    # instead, so the tag and the locked row must name the same image.
    ND_INST_PINNED_HARDENED_OS="$(_nd_inst_lock_image hardened-os 3)@$(_nd_inst_lock_image hardened-os 5)"
    ND_INST_HARDENED_OS_NAME="$(_nd_inst_lock_image hardened-os 3)"
    ND_INST_HARDENED_OS_NAME="${ND_INST_HARDENED_OS_NAME#docker.io/}"
    ND_INST_HARDENED_OS_NAME="${ND_INST_HARDENED_OS_NAME#library/}:$(_nd_inst_lock_image hardened-os 4)"
    from="$(_nd_inst_containerfile_base "$ND_INST_TREE/pihole-hardened/base/Dockerfile" 2>/dev/null)"
    if [ "$from" != "$ND_INST_HARDENED_OS_NAME" ]; then
      _nd_inst_err "pihole-hardened/base/Dockerfile builds FROM '${from:-nothing}', but release/images.lock pins hardened-os as $ND_INST_HARDENED_OS_NAME; refresh the row (scripts/update-images-lock.sh, docs/release-inputs.md)"
      return 1
    fi
  fi
  sha="$(health_sha_file "$lock")" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" lock "sha256:$sha" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" platform-host "$plat" || return 1
  for role in $(_nd_inst_lock_roles); do
    _nd_inst_manifest_row "$ND_INST_MANIFEST" locked "$role" \
      "$(_nd_inst_lock_image "$role" 3)@$(_nd_inst_lock_image "$role" 5)" \
      "$(_nd_inst_lock_image "$role" 7)" "$(_nd_inst_lock_image "$role" 8)" || return 1
  done
}

# health_sha_file <file>: its sha256, hex; exit 1, saying so, when it cannot
# be taken (no sha256 tool answered, BL-021): the caller stops that step.
health_sha_file() {
  _nd_sha_checked 64 "$1" && return 0
  _nd_inst_err "cannot take the sha256 of $1 (no sha256 tool answered)"
  return 1
}

# nd_install_verify_signatures: each signed image this install uses, checked
# on its locked digest against the lock's signer and issuer.
nd_install_verify_signatures() {
  local role signer issuer ref unverified=0
  issuer="$(awk -F '\t' '$1 == "issuer" { print $2; exit }' "$ND_INST_LOCK")"
  for role in $(_nd_inst_lock_roles); do
    signer="$(_nd_inst_lock_image "$role" 9)"
    ref="$(_nd_inst_lock_image "$role" 3)@$(_nd_inst_lock_image "$role" 5)"
    if [ "$signer" = none ]; then
      _nd_inst_manifest_row "$ND_INST_MANIFEST" signature "$role" unsigned || return 1
      continue
    fi
    if command -v cosign >/dev/null 2>&1; then
      if ! cosign verify --certificate-identity-regexp "^$(printf '%s' "$signer" | sed 's/\./\\./g')" \
            --certificate-oidc-issuer "$issuer" "$ref" >/dev/null 2>&1; then
        _nd_inst_err "the signature of $ref does not verify for $signer; refusing before any change"
        return 1
      fi
      _nd_inst_manifest_row "$ND_INST_MANIFEST" signature "$role" verified "$signer" || return 1
    elif [ "${ND_INST_REQUIRE_SIGNATURES:-}" = 1 ]; then
      _nd_inst_err "ND_INST_REQUIRE_SIGNATURES=1 but cosign is not installed; refusing before any change"
      return 1
    else
      _nd_inst_manifest_row "$ND_INST_MANIFEST" signature "$role" unverified-no-cosign || return 1
      unverified=1
    fi
  done
  if [ "$unverified" = 1 ]; then
    echo "  ! Image signatures were not verified (cosign is not installed); the images are pinned by digest from the reviewed release/images.lock."
  fi
}

# _nd_inst_record_blocklist: the gravity sources the Pi-hole build bakes in.
_nd_inst_record_blocklist() {
  local sha
  sha="$(health_sha_file "$ND_INST_TREE/pihole/adlists-default.txt")" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" blocklist adlists "sha256:$sha" || return 1
  sha="$(health_sha_file "$ND_INST_TREE/pihole/custom-allowlist.txt")" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" blocklist allowlist "sha256:$sha"
}

# _nd_inst_hardened_base_dir: the tree's own copy of the pi-hole-hardened
# build inputs, pihole-hardened/base (OD-6). The hardened base is not
# published (release/images.lock), so every hardened install builds it from
# this copy, which a clone and the kept source carry like any other file;
# UPSTREAM names the pi-hole-hardened commit it was copied from
# (scripts/sync-hardened-base.sh). Refuses a tree without it.
_nd_inst_hardened_base_dir() {
  local d="$ND_INST_TREE/pihole-hardened/base" f files
  if [ -L "$d" ] || [ ! -f "$d/UPSTREAM" ] || [ -L "$d/UPSTREAM" ]; then
    _nd_inst_err "this nice-dns tree cannot build the hardened Pi-hole: $d/UPSTREAM is missing"
    return 1
  fi
  # Every file the copy holds, as UPSTREAM lists them (the FTL checksums the
  # Dockerfile COPYs among them): a missing one would fail the macOS build
  # only after the stack has stopped.
  files="$(awk -F '\t' '$1 == "files" { print $2; exit }' "$d/UPSTREAM")"
  for f in Dockerfile start.sh post-install.sh $files; do
    case "$f" in /*|*..*) _nd_inst_err "$d/UPSTREAM names a path outside the copy: $f"; return 1 ;; esac
    if [ -L "$d/$f" ] || [ ! -f "$d/$f" ] || [ -L "$(dirname "$d/$f")" ]; then
      _nd_inst_err "this nice-dns tree cannot build the hardened Pi-hole: $d/$f is missing"
      return 1
    fi
  done
  case " $files " in *" checksums/FTL-"*".sha256 "*) ;; *)
    _nd_inst_err "$d/UPSTREAM lists no FTL checksum file"; return 1 ;;
  esac
  printf '%s\n' "$d"
}

# _nd_inst_hardened_base: that directory, relative to the tree (the builds
# run in it), with the tree's commit and the upstream one recorded.
_nd_inst_hardened_base() {
  local d up
  d="$(_nd_inst_hardened_base_dir)" || return 1
  up="$(awk -F '\t' '$1 == "commit" && $2 ~ /^[0-9a-f]+$/ && length($2) == 40 { print $2; exit }' "$d/UPSTREAM")"
  [ -n "$up" ] || { _nd_inst_err "$d/UPSTREAM names no pi-hole-hardened commit"; return 1; }
  _nd_inst_manifest_row "$ND_INST_MANIFEST" source hardened-base "pihole-hardened/base@$ND_INST_COMMIT" "upstream=$up" || return 1
  printf '%s\n' pihole-hardened/base
}

# ─────────────────────────── Linux ───────────────────────────────────────────

# nd_install_linux_host_prereqs: packages, Podman/crun versions, registries,
# AppArmor, sysctl, subuid/subgid, cgroup delegation and linger. None of it
# interrupts the running stack or host DNS.
nd_install_linux_host_prereqs() {
  # The UI's release asset, published only when the whole install succeeds:
  # the window's (Sub-plan 6 Task 2.1) with the helper it needs, or the
  # terminal UI's, which takes its root steps through sudo and needs none
  # (DEC-036).
  if [ "$ND_INST_UI_PICK" = window ]; then
    # The helper first, so a run without a terminal takes every later root
    # step through the version this tree expects.
    nd_install_helper deb || return 1
    _nd_inst_stage_gui || return 1
  else
    _nd_inst_stage_tui || return 1
    _nd_inst_manifest_row "$ND_INST_MANIFEST" helper absent || return 1
  fi
  # The podman PPA's priority pin, a half-configured PPA repaired, and the
  # base packages (deb/root-ops host-packages says why each one).
  nd_root_deb host-packages

  # Ensure user-level registries.conf knows about docker.io
  local CONFIG
  CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/containers/registries.conf"
  mkdir -p "$(dirname "$CONFIG")"
  if [[ ! -f "$CONFIG" ]]; then
    cat > "$CONFIG" <<'EOF'
# registries.conf for Podman

unqualified-search-registries = ["docker.io"]

[[registry]]
prefix = "docker.io"
location = "registry-1.docker.io"
EOF
  fi
  if grep -q '^[[:space:]]*unqualified-search-registries' "$CONFIG"; then
    if ! grep -q '^[[:space:]]*unqualified-search-registries.*docker.io' "$CONFIG"; then
      sed -i 's|^[[:space:]]*unqualified-search-registries.*|unqualified-search-registries = ["docker.io"]|' "$CONFIG"
    fi
  else
    echo 'unqualified-search-registries = ["docker.io"]' >> "$CONFIG"
  fi
  if ! grep -q '^[[:space:]]*prefix[[:space:]]*=[[:space:]]*"docker.io"' "$CONFIG"; then
    cat >> "$CONFIG" <<'EOF'

[[registry]]
prefix = "docker.io"
location = "registry-1.docker.io"
EOF
  fi

  # Ensure Podman >= 5.3.0. The .pod quadlet type itself only exists in Podman
  # 5.0+, so a stale 4.x binary will silently ignore deb/quadlet/nice-dns.pod
  # and `systemctl --user restart nice-dns-pod.service` fails with
  # "Unit nice-dns-pod.service not found." Re-check after the upgrade so we
  # fail fast with a clear message instead of bombing out later in
  # persistent-podman.sh.
  local MIN_PODMAN="5.3.0" CUR_PODMAN MIN_CRUN="1.14.3" CUR_CRUN pkg
  CUR_PODMAN=$(podman --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' || echo "0.0.0")
  if ! printf '%s\n%s\n' "$MIN_PODMAN" "$CUR_PODMAN" | sort -V -C; then
    echo "Podman $CUR_PODMAN < $MIN_PODMAN — upgrading via ppa:sejug/podman..."
    # The PPA, the packages it replaces and the diverted man page, then
    # podman and crun from it (deb/root-ops podman-upgrade).
    nd_root_deb podman-upgrade
    # Re-check that the upgrade actually moved us to >= 5.3.0. The PPA does not
    # ship every Ubuntu release / arch combo, and apt-get can return success
    # without changing the binary version (no candidate, version held, etc.).
    CUR_PODMAN=$(podman --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' || echo "0.0.0")
    if ! printf '%s\n%s\n' "$MIN_PODMAN" "$CUR_PODMAN" | sort -V -C; then
      echo "ERROR: Podman is still at $CUR_PODMAN after the upgrade attempt." >&2
      echo "       nice-dns requires Podman >= $MIN_PODMAN (the .pod quadlet" >&2
      echo "       type was added in Podman 5.0). Check whether ppa:sejug/podman" >&2
      echo "       has a build for $(lsb_release -cs 2>/dev/null || uname -m):" >&2
      echo "         apt-cache policy podman" >&2
      echo "       If no PPA candidate is available for your Ubuntu release/arch," >&2
      echo "       upgrade to a release that ships Podman 5.x natively (Ubuntu 25.04+)." >&2
      exit 1
    fi
  fi

  # Ensure crun >= 1.14.3 (older versions reject OCI runtime-spec 1.2.x from Podman 5)
  CUR_CRUN=$(crun --version 2>/dev/null | grep -oP 'crun version \K\d+\.\d+(\.\d+)?' || echo "0.0.0")
  if ! printf '%s\n%s\n' "$MIN_CRUN" "$CUR_CRUN" | sort -V -C; then
    echo "crun $CUR_CRUN < $MIN_CRUN — upgrading via ppa:sejug/podman..."
    nd_root_deb crun-upgrade
  fi

  # The passt AppArmor profile and the low-port sysctl, then the
  # subordinate id ranges below (deb/root-ops host-setup).

  # Add UID/GID mappings for current user if missing. Accept any pre-existing
  # range — usermod --add-sub{u,g}ids fails if the user already has an entry
  # and we have no reason to force our specific range over whatever is there.
  # ND_INST_ETC is where the id files are read (the fixture tests).
  local subids_added=0
  grep -q "^$USER:" "${ND_INST_ETC:-/etc}/subuid" 2>/dev/null || subids_added=1
  grep -q "^$USER:" "${ND_INST_ETC:-/etc}/subgid" 2>/dev/null || subids_added=1
  nd_root_deb host-setup
  # Ranges added just now reach podman only through `podman system migrate`,
  # and the image builds below need them. It stops the user's running
  # containers (podman-system-migrate(1)), but a user who had no ranges runs
  # no rootless nice-dns stack to interrupt. Otherwise it waits for the
  # interruption window (nd_install_linux_interrupt_prereqs).
  if [ "$subids_added" = 1 ]; then
    local others
    others="$(podman ps --format '{{.Names}}' 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" || others=""
    if [ -n "$others" ]; then
      echo "  ! New subordinate id ranges: 'podman system migrate' stops this user's running containers now: $others" >&2
      _nd_inst_manifest_row "$ND_INST_MANIFEST" migrate-stopped "$others"
    fi
    podman system migrate
  fi

  # cgroups v2 delegation for systemd services, and lingering for the
  # user's services (deb/root-ops host-linger).
  nd_root_deb host-linger

  # Re-exec the user's systemd manager so it picks up the new cgroup
  # delegation config. daemon-reload only affects PID 1 (system level);
  # the user instance keeps the old settings until re-exec or reboot.
  systemctl --user daemon-reexec
}

# The helper a program without a terminal runs (Sub-plan 5 Stage 2): the
# release asset this install staged (Task 2.4 downloads it to
# ND_INST_HELPER_STAGED, by default <generation>/nice-dns-helper).
# ND_INST_HELPER_STAGED (a file already there) is for the fixture tests only:
# it is honoured only with their root prefix, ND_INST_ROOT, set.
_nd_inst_helper_staged() {
  if [ -n "${ND_INST_ROOT:-}" ] && [ -n "${ND_INST_HELPER_STAGED:-}" ]; then
    printf '%s\n' "$ND_INST_HELPER_STAGED"
  else
    printf '%s\n' "$ND_INST_STATE/generations/$ND_INST_GEN/nice-dns-helper"
  fi
}

# _nd_inst_helper_current <deb|mac>: 0 when the installed helper is the
# version this tree expects and runs this tree's root-ops (wherever the tree
# is).
_nd_inst_helper_current() {
  "_nd_root_helper_version_ok_$1" && _nd_root_held_is_tree "$1" || return 1
  # A macOS helper serves only the user its owner file names.
  [ "$1" = deb ] || _nd_root_helper_mine_mac
}

# The release assets (release/assets.lock, Sub-plan 5 Task 2.4).
ND_INST_ASSETS_SCHEMA=nice-dns-assets-lock/1
ND_INST_HELPER_MISSING="GUI actions needing root will not work until a reinstall with network"
# Set by _nd_inst_helper_keep_previous once install-helper is about to run:
# what a failed install gives back (_nd_inst_helper_undo, BL-063).
ND_INST_HELPER_REPLACED=0 ND_INST_HELPER_PREV="" ND_INST_HELPER_PREV_SHA=""

# _nd_inst_assets_check <lock>: 0 when every row has the lock's grammar
# (lengths are counted, not matched with {n}: mawk 1.3.4 has no intervals).
_nd_inst_assets_check() {
  local bad
  if [ -L "$1" ] || [ ! -f "$1" ]; then _nd_inst_err "no release/assets.lock in the source tree"; return 1; fi
  [ "$(head -n 1 "$1")" = "schema$ND_INST_TAB$ND_INST_ASSETS_SCHEMA" ] \
    || { _nd_inst_err "$1 is not a $ND_INST_ASSETS_SCHEMA lock"; return 1; }
  bad="$(awk -F '\t' '
    NR == 1 || /^#/ || NF == 0 { next }
    $1 == "release" && NF == 2 && ($2 == "none" || $2 ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/) { rel++; next }
    $1 == "asset" && NF == 6 && ($2 == "helper" || $2 == "gui" || ($2 == "tui" && $3 == "linux")) && ($3 == "linux" || $3 == "macos") && ($4 == "amd64" || $4 == "arm64") \
      && index($5, "https://github.com/sureserverman/nice-dns/releases/download/v") == 1 && $5 !~ /[^A-Za-z0-9._\/:-]/ && $5 !~ /\.\./ \
      && length($6) == 64 && $6 !~ /[^0-9a-f]/ { k = $2 " " $3 "/" $4; if (k in seen) { print FNR ": a second " $2 " asset for " $3 "/" $4; next } seen[k] = 1; next }
    { print FNR ": " $0 }
    END { if (rel != 1) print "the lock needs exactly one release row" }' "$1")"
  [ -z "$bad" ] || { _nd_inst_err "malformed $1: $bad"; return 1; }
}

# _nd_inst_asset_arch: this host's asset arch (amd64 | arm64), or nothing.
_nd_inst_asset_arch() {
  case "$(uname -m)" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; esac
}

# _nd_inst_fetch_asset <url> <dest>: one release asset, https only and
# bounded. A failed name lookup (curl exit 6) or a failed connect (exit 7)
# is tried again, 3 tries in all, 20 s apart: twice on mint a connect to
# github.com failed once and worked a minute later (BL-067). Any other
# failure is not retried. On failure it returns curl's exit status and sets
# ND_INST_FETCH_WHY to curl's own error line (after a failed connect it names
# the host, port and connect time; curl 8.5 leaves %{remote_ip} empty then),
# the address curl reached when it reached one, and the try's time.
_nd_inst_fetch_asset() {
  local url="$1" dst="$2" tries=1 rc err out line
  ND_INST_FETCH_WHY=""
  err="$(mktemp "${TMPDIR:-/tmp}/nice-dns-fetch.XXXXXXXX")" || return 1
  while :; do
    rc=0
    out="$(curl -fsSL "$url" -o "$dst" --proto =https --proto-redir =https --connect-timeout 30 --max-time 600 -w '%{remote_ip} %{time_total}' 2>"$err")" || rc=$?
    [ "$rc" != 0 ] || break
    rm -f "$dst"
    cat "$err" >&2
    if { [ "$rc" = 6 ] || [ "$rc" = 7 ]; } && [ "$tries" -lt 3 ]; then
      tries=$((tries + 1))
      if [ "$rc" = 6 ]; then
        echo "  the name lookup failed; trying again in 20 s ($tries of 3)" >&2
      else
        echo "  the connect failed; trying again in 20 s ($tries of 3)" >&2
      fi
      sleep 20
      continue
    fi
    line="$(sed -n 's/^curl: ([0-9]*) //p' "$err" | tail -n 1)"
    ND_INST_FETCH_WHY="${line:-curl printed no error}; address ${out%% *}, ${out##* } s"
    case "$out" in " "*|"") ND_INST_FETCH_WHY="${line:-curl printed no error}; no address reached, ${out##* } s" ;; esac
    rm -f "$err"
    return "$rc"
  done
  rm -f "$err"
  return 0
}

# _nd_inst_stage_helper: downloads this host's helper asset into the
# generation (preparation; release/bootstrap.tsv `assets`) and keeps it only
# when its sha256 is the lock's. A name lookup or a connect that fails (cold
# DNS, BL-044; BL-067) is tried three times, 20 s apart
# (_nd_inst_fetch_asset). Without an asset, a download or a
# matching file, the install goes on without the helper and says so, now and
# in its last lines (ND_INST_HELPER_NOTE). A malformed lock fails the
# install. With ND_INST_HELPER_STAGED set (the fixture tests), nothing is
# fetched.
_nd_inst_stage_helper() {
  local lock="$ND_INST_TREE/release/assets.lock" plat arch row url sha dst rc got os
  if [ -n "${ND_INST_ROOT:-}" ] && [ -n "${ND_INST_HELPER_STAGED:-}" ]; then return 0; fi
  _nd_inst_assets_check "$lock" || return 1
  if [ "$ND_INST_PLATFORM" = linux ]; then plat=linux os=deb; else plat=macos os=mac; fi
  # The helper already installed is the one this tree wants: nothing to fetch.
  if _nd_inst_helper_current "$os"; then return 0; fi
  arch="$(_nd_inst_asset_arch)"
  row="$(awk -F '\t' -v p="$plat" -v a="$arch" '$1 == "asset" && $2 == "helper" && $3 == p && $4 == a { print $5 "\t" $6; exit }' "$lock")"
  if [ -z "$row" ]; then
    ND_INST_HELPER_NOTE="! No nice-dns-helper release asset for $plat/${arch:-$(uname -m)} in release/assets.lock: $ND_INST_HELPER_MISSING."
    echo "$ND_INST_HELPER_NOTE" >&2
    return 0
  fi
  url="${row%%"$ND_INST_TAB"*}" sha="${row#*"$ND_INST_TAB"}"
  dst="$(_nd_inst_helper_staged)"
  rm -f "$dst" "$dst.part"
  echo "▸ Fetching nice-dns-helper ($plat/$arch)"
  rc=0
  _nd_inst_fetch_asset "$url" "$dst.part" || rc=$?
  if [ "$rc" != 0 ]; then
    ND_INST_HELPER_NOTE="! The nice-dns-helper download failed (curl exit $rc): $ND_INST_HELPER_MISSING.${ND_INST_FETCH_WHY:+ Last try: $ND_INST_FETCH_WHY.}"
    echo "$ND_INST_HELPER_NOTE" >&2
    return 0
  fi
  got="$(health_sha_file "$dst.part")" || got=""
  if [ "$got" != "$sha" ]; then
    rm -f "$dst.part"
    ND_INST_HELPER_NOTE="! The nice-dns-helper download's sha256 is not the one release/assets.lock pins; it was not installed: $ND_INST_HELPER_MISSING."
    echo "$ND_INST_HELPER_NOTE" >&2
    return 0
  fi
  chmod 755 "$dst.part" && mv -f "$dst.part" "$dst"
}

# _nd_inst_helper_keep_previous <deb|mac>: before install-helper replaces the
# helper and its root-held root-ops, a copy of the helper installed now goes
# into this generation (OD-7), or none is kept when there is none; and from
# here a failure in the preparation gives them back (the preparation's EXIT
# trap; inside the interruption, the rollback). Its sha256 is checked again
# before root installs it. BL-063.
_nd_inst_helper_keep_previous() {
  local h keep="$ND_INST_STATE/generations/$ND_INST_GEN/previous-helper"
  if [ "$1" = deb ]; then h="${ND_INST_ROOT:-}$ND_ROOT_HELPER_DEB"; else h="${ND_INST_ROOT:-}$ND_ROOT_HELPER_MAC"; fi
  ND_INST_HELPER_PREV=""
  rm -f "$keep"
  if [ -f "$h" ] && [ ! -L "$h" ]; then
    if ! { cp "$h" "$keep" && chmod 600 "$keep" && ND_INST_HELPER_PREV_SHA="$(health_sha_file "$keep")" && [ -n "$ND_INST_HELPER_PREV_SHA" ]; }; then
      _nd_inst_err "could not keep a copy of the installed nice-dns-helper ($h); it was not replaced"
      return 1
    fi
    ND_INST_HELPER_PREV="$keep"
  fi
  ND_INST_HELPER_REPLACED=1
  trap '_nd_inst_linux_prep_exit' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
}

# _nd_inst_helper_undo: after a failed install that ran install-helper, the
# helper the host had before: the kept copy installed again with the kept
# source's root-ops (the tree the deployment that stays runs), so the helper
# path works again (_nd_root_held_is_tree); or, when there was none, the
# helper removed. Nothing when the host already has exactly that. 1 when it
# could not be given back, which the install's message says.
_nd_inst_helper_undo() {
  local os src h
  [ "${ND_INST_HELPER_REPLACED:-0}" = 1 ] || return 0
  ND_INST_HELPER_REPLACED=0
  if [ "$ND_INST_PLATFORM" = linux ]; then os=deb h="${ND_INST_ROOT:-}$ND_ROOT_HELPER_DEB"; else os=mac h="${ND_INST_ROOT:-}$ND_ROOT_HELPER_MAC"; fi
  src="$(_nd_inst_source_dir)"
  if [ -z "$ND_INST_HELPER_PREV" ]; then
    if "nd_root_$os" remove-helper; then
      echo "  • nice-dns-helper, which this install added, is removed again." >&2
      return 0
    fi
    echo "! nice-dns-helper, which this install added, could not be removed (see above); 'nice-dns uninstall' removes it." >&2
    return 1
  fi
  if [ -f "$src/$os/root-ops" ] && cmp -s "$ND_INST_HELPER_PREV" "$h" && ND_INST_TREE="$src" _nd_root_held_is_tree "$os"; then
    return 0
  fi
  if [ "$(health_sha_file "$ND_INST_HELPER_PREV" 2>/dev/null)" != "$ND_INST_HELPER_PREV_SHA" ]; then
    echo "! The copy of the earlier nice-dns-helper ($ND_INST_HELPER_PREV) changed after this install kept it; it was not installed: GUI actions needing root use sudo until the next install." >&2
    return 1
  fi
  if [ -f "$src/$os/root-ops" ]; then
    if [ "$os" = deb ]; then
      ND_INST_TREE="$src" nd_root_deb install-helper "$ND_INST_HELPER_PREV" "$src/deb/org.nice-dns.policy"
    else
      ND_INST_TREE="$src" nd_root_mac install-helper "$ND_INST_HELPER_PREV"
    fi && ND_INST_TREE="$src" _nd_root_held_is_tree "$os" && {
      echo "  • nice-dns-helper is the one from before this install again." >&2
      return 0
    }
  fi
  echo "! nice-dns-helper could not be given back with the kept source's root-ops ($src): GUI actions needing root use sudo until the next install." >&2
  return 1
}

# nd_install_helper <deb|mac>: installs or replaces the helper through
# root-ops install-helper when this install staged one and the installed one
# is missing, another version or runs another root-ops (Linux: with the
# tree's polkit policy; macOS: setuid, for this user, OD-10). The generation
# records the helper the host has afterwards: `helper <version>`, or
# `helper absent`.
nd_install_helper() {
  local os="$1" s h v=absent
  # Without polkit's pkexec the Linux helper cannot run: nothing is fetched
  # or installed, and the install says so (now and in its last lines).
  if [ "$os" = deb ] && ! command -v pkexec >/dev/null 2>&1; then
    ND_INST_HELPER_NOTE="! pkexec (polkit) is not installed here, so nice-dns-helper is not: GUI actions needing root will not work until pkexec is installed and nice-dns reinstalled."
    echo "$ND_INST_HELPER_NOTE" >&2
    _nd_inst_manifest_row "$ND_INST_MANIFEST" helper absent
    return
  fi
  _nd_inst_stage_helper || return 1
  s="$(_nd_inst_helper_staged)"
  if [ -f "$s" ] && ! _nd_inst_helper_current "$os"; then
    echo "▸ Installing nice-dns-helper (for actions without a terminal)"
    _nd_inst_helper_keep_previous "$os" || return 1
    if [ "$os" = deb ]; then
      nd_root_deb install-helper "$s" "$ND_INST_TREE/deb/org.nice-dns.policy" || return 1
    else
      nd_root_mac install-helper "$s" || return 1
    fi
    if ! _nd_inst_helper_current "$os"; then
      _nd_inst_err "the nice-dns-helper just installed is not the version this tree's root-ops expects, or does not run it"
      return 1
    fi
    echo "  nice-dns-helper is installed at $("_nd_root_helper_file_$os"); a failed install puts back the one from before (or removes it, when there was none), and an uninstall removes it."
    # Then the helper path end to end before anything relies on it: its
    # root-held root-ops answers with the version this tree expects. A tree
    # the helper does not take (a clone in /tmp) keeps to sudo; the next
    # install from the kept source uses the helper.
    if _nd_root_tree_ok; then
      if [ "$os" = deb ]; then v="$(nd_root_deb version)" || return 1; else v="$(nd_root_mac version)" || return 1; fi
      if [ "$v" != "$(sed -n 's/^ND_HELPER_VERSION=//p' "$ND_INST_TREE/$os/root-ops")" ]; then
        _nd_inst_err "the root-ops nice-dns-helper runs answers version '$v', not this tree's"
        return 1
      fi
    fi
    v=absent
  fi
  if h="$("_nd_root_helper_file_$os")"; then
    v="$("$h" --version 2>/dev/null)" || v=""
    case "$v" in ''|*[!0-9A-Za-z.+-]*) v=unknown ;; esac
  fi
  _nd_inst_manifest_row "$ND_INST_MANIFEST" helper "$v"
}

# ─────────── the Linux GUI (Sub-plan 6 Task 2.1) ───────────
# The release asset nice-dns-gui-linux-<arch>.tar.gz (release/assets.lock row
# `asset gui linux <arch> <url> <sha256>`) holds three files: nice-dns-gui,
# nice-dns.desktop and nice-dns-256.png. Preparation downloads it into the
# generation and keeps it only when its sha256 is the lock's; a fully
# successful install publishes it for this user, each file by rename:
#   ~/.local/share/nice-dns/gui/            the three files as shipped, and
#                                           published.tsv: where the next
#                                           three went
#   <command dir>/nice-dns-gui              the program (the command's rule)
#   $XDG_DATA_HOME/applications/nice-dns.desktop   Exec names that program
#   $XDG_DATA_HOME/icons/hicolor/256x256/apps/nice-dns.png
# ($XDG_DATA_HOME, where desktops look for launchers, defaults to
# ~/.local/share; the GUI's own files sit beside the kept source.) Without the
# asset, a download or a matching file, the install goes on without the GUI
# and says so, now and in its last lines (ND_INST_GUI_NOTE); also without a
# program that starts (`--version`) or with an asset holding anything else.
# An uninstall removes all of it, wherever published.tsv says it went.
#
# On macOS (Sub-plan 7 Task 2.1) the asset is nice-dns-gui-macos-arm64.zip
# (row `asset gui macos arm64 <url> <sha256>`, made by the release job with
# `ditto -c -k --keepParent`), holding nice-dns.app and nothing else. A fully
# successful install unpacks it with `ditto -x -k` beside the kept source,
# strips com.apple.quarantine from the whole bundle, checks that its program
# answers --version, and renames it to ~/Applications/nice-dns.app, as the
# user (no root). The same notes say when it was not; an uninstall removes the
# app.
ND_INST_GUI_MISSING="GUI not installed; reinstall with network to add it"

_nd_inst_gui_staged() {
  if [ "$ND_INST_PLATFORM" = linux ]; then
    printf '%s\n' "$ND_INST_STATE/generations/$ND_INST_GEN/nice-dns-gui.tar.gz"
  else
    printf '%s\n' "$ND_INST_STATE/generations/$ND_INST_GEN/nice-dns-gui.zip"
  fi
}
_nd_inst_gui_app() { printf '%s\n' "$HOME/Applications/nice-dns.app"; }
_nd_inst_gui_dir() { printf '%s\n' "$(dirname "$(_nd_inst_source_dir)")/gui"; }
_nd_inst_gui_desktop() { printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/applications/nice-dns.desktop"; }
_nd_inst_gui_icon() { printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps/nice-dns.png"; }
# _nd_inst_gui_icon_cache <hicolor dir>: another program may have left an
# icon-theme.cache there. GTK trusts it while the theme dir is no newer, so
# an icon added later is never found and the launcher shows a blank icon.
# The cache is rebuilt; without the tool, the dir is touched so GTK drops it.
_nd_inst_gui_icon_cache() {
  local h="$1" t
  [ -f "$h/icon-theme.cache" ] || return 0
  for t in gtk-update-icon-cache gtk4-update-icon-cache; do
    if command -v "$t" >/dev/null 2>&1; then "$t" -q -f -t "$h" >/dev/null 2>&1 && return 0; fi
  done
  touch "$h" 2>/dev/null || true
}

# _nd_inst_gui_note <reason> [tail]: the GUI was not installed; the tail is
# what to do (default: reinstall with network, for a download that failed or
# did not match).
_nd_inst_gui_note() {
  ND_INST_GUI_NOTE="! $1: ${2:-$ND_INST_GUI_MISSING}."
  echo "$ND_INST_GUI_NOTE" >&2
}

# _nd_inst_stage_gui: preparation (release/bootstrap.tsv `gui-asset`,
# `gui-asset-macos`), on both platforms.
_nd_inst_stage_gui() {
  local lock="$ND_INST_TREE/release/assets.lock" plat arch row url sha dst rc got
  if [ "$ND_INST_PLATFORM" = linux ]; then plat=linux; else plat=macos; fi
  ND_INST_GUI_NOTE=""
  _nd_inst_assets_check "$lock" || return 1
  arch="$(_nd_inst_asset_arch)"
  row="$(awk -F '\t' -v p="$plat" -v a="$arch" '$1 == "asset" && $2 == "gui" && $3 == p && $4 == a { print $5 "\t" $6; exit }' "$lock")"
  if [ -z "$row" ]; then
    _nd_inst_gui_note "No nice-dns-gui release asset for $plat/${arch:-$(uname -m)} in release/assets.lock"
    return 0
  fi
  url="${row%%"$ND_INST_TAB"*}" sha="${row#*"$ND_INST_TAB"}"
  dst="$(_nd_inst_gui_staged)"
  rm -f "$dst" "$dst.part"
  echo "▸ Fetching nice-dns-gui ($plat/$arch)"
  rc=0
  _nd_inst_fetch_asset "$url" "$dst.part" || rc=$?
  if [ "$rc" != 0 ]; then
    _nd_inst_gui_note "The nice-dns-gui download failed (curl exit $rc)" "$ND_INST_GUI_MISSING${ND_INST_FETCH_WHY:+. Last try: $ND_INST_FETCH_WHY}"
    return 0
  fi
  got="$(health_sha_file "$dst.part")" || got=""
  if [ "$got" != "$sha" ]; then
    rm -f "$dst.part"
    _nd_inst_gui_note "The nice-dns-gui download's sha256 is not the one release/assets.lock pins; it was not installed"
    return 0
  fi
  mv -f "$dst.part" "$dst"
}

# _nd_inst_publish_gui: after a fully successful install (nd_install_finish),
# the staged GUI for this user. Every failure leaves the earlier copies and
# says so; it never fails the install, whose stack is already running.
_nd_inst_publish_gui() {
  local tgz dir base new old v rc d bin desk icon to=""
  [ "$ND_INST_PLATFORM" = linux ] || { _nd_inst_publish_gui_mac; return 0; }
  ND_INST_GUI_BIN=""
  dir="$(_nd_inst_gui_dir)" base="$(dirname "$(_nd_inst_gui_dir)")"
  # A publish cut off between its two renames left the earlier copy aside:
  # put it back, then clear what any earlier publish left.
  if [ ! -e "$dir" ]; then
    for old in "$base"/.gui.old.*; do
      [ -d "$old" ] && mv "$old" "$dir" && break
    done
  fi
  # A set-aside copy that could not go back is the only one: keep it.
  if [ ! -d "$dir" ]; then
    for old in "$base"/.gui.old.*; do
      [ -d "$old" ] || continue
      _nd_inst_gui_note "The earlier nice-dns-gui set aside at $old could not be put back at $dir; it is kept there" "GUI not updated"
      return 0
    done
  fi
  rm -rf "$base"/.gui.new.* "$base"/.gui.old.*
  tgz="$(_nd_inst_gui_staged)"
  [ -f "$tgz" ] || return 0
  # Exactly the three files: plain files with plain names, no link, no
  # directory, nothing else.
  if [ "$(tar -tvzf "$tgz" 2>/dev/null | cut -c1 | LC_ALL=C sort -u)" != "-" ] \
    || [ "$(tar -tzf "$tgz" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')" != "nice-dns-256.png nice-dns-gui nice-dns.desktop " ]; then
    _nd_inst_gui_note "The nice-dns-gui asset does not hold just its three files" "GUI not installed"
    return 0
  fi
  new="$base/.gui.new.$$" old="$base/.gui.old.$$"
  if ! { mkdir -p "$base" && rm -rf "${new:?}" && mkdir "$new" \
    && tar -xzf "$tgz" -C "$new" --no-same-owner \
    && chmod 755 "$new/nice-dns-gui" && chmod 644 "$new/nice-dns.desktop" "$new/nice-dns-256.png"; }; then
    rm -rf "${new:?}"
    _nd_inst_gui_note "Could not unpack nice-dns-gui under $base" "GUI not installed"
    return 0
  fi
  # The program must start here (its GTK and libadwaita libraries).
  # Its exit status and its first line are kept apart: the loader's message
  # is the reason to show when it does not start.
  # A program that hangs is cut off after 20 s where timeout exists.
  command -v timeout >/dev/null 2>&1 && to="timeout 20"
  rc=0; v="$($to "$new/nice-dns-gui" --version 2>&1)" || rc=$?
  v="${v%%"$ND_INST_NL"*}"
  case "$rc:$v" in
    "0:nice-dns-gui "*) ;;
    *)
      rm -rf "${new:?}"
      _nd_inst_gui_note "nice-dns-gui does not start on this host (${v:-no output}; exit $rc)" \
        "GUI not installed; it needs GTK 4.14 and libadwaita 1.5 (Ubuntu 24.04 or later)"
      return 0 ;;
  esac
  d="$(_nd_inst_command_dir)" || { rm -rf "${new:?}"; _nd_inst_gui_note "No directory for the nice-dns-gui program" "GUI not installed"; return 0; }
  bin="$d/nice-dns-gui"
  # The launcher's Exec names the program, written as is: only a path of
  # these characters needs no quoting or escaping there (nor in the sed
  # replacement below).
  case "$bin" in
    *[!A-Za-z0-9._/+@:,=-]*)
      rm -rf "${new:?}"
      _nd_inst_gui_note "The program's path $bin cannot go in a desktop entry as it is" "GUI not installed"
      return 0 ;;
  esac
  # The earlier publish's record: a launcher or icon it put elsewhere (another
  # XDG_DATA_HOME) goes once this one is in place.
  [ ! -f "$dir/published.tsv" ] || cp "$dir/published.tsv" "$new/.published.prev"
  if [ -e "$dir" ]; then mv "$dir" "$old" || { rm -rf "${new:?}"; _nd_inst_gui_note "Could not replace $dir"; return 0; }; fi
  mv "$new" "$dir" || { [ ! -e "$old" ] || mv "$old" "$dir"; rm -rf "${new:?}"; _nd_inst_gui_note "Could not replace $dir"; return 0; }
  rm -rf "${old:?}"
  desk="$(_nd_inst_gui_desktop)" icon="$(_nd_inst_gui_icon)"
  if ! { mkdir -p "$(dirname "$desk")" "$(dirname "$icon")" \
    && cp "$dir/nice-dns-gui" "$d/.nice-dns-gui.new.$$" && chmod 755 "$d/.nice-dns-gui.new.$$" && mv -f "$d/.nice-dns-gui.new.$$" "$bin" \
    && sed "s|^Exec=.*|Exec=$bin|" "$dir/nice-dns.desktop" >"$desk.new.$$" && mv -f "$desk.new.$$" "$desk" \
    && cp "$dir/nice-dns-256.png" "$icon.new.$$" && mv -f "$icon.new.$$" "$icon"; }; then
    rm -f "$d/.nice-dns-gui.new.$$" "$desk.new.$$" "$icon.new.$$"
    _nd_inst_gui_note "Could not publish nice-dns-gui" "GUI not installed"
    return 0
  fi
  # Where the three went, for the uninstall (which may run with another
  # XDG_DATA_HOME, e.g. from the desktop session).
  printf 'program\t%s\nlauncher\t%s\nicon\t%s\n' "$bin" "$desk" "$icon" >"$dir/published.tsv" || true
  _nd_inst_gui_forget "$dir/.published.prev" "$bin" "$desk" "$icon"
  rm -f "$dir/.published.prev"
  if command -v update-desktop-database >/dev/null 2>&1; then update-desktop-database "$(dirname "$desk")" >/dev/null 2>&1 || true; fi
  _nd_inst_gui_icon_cache "$(dirname "$(dirname "$(dirname "$icon")")")"
  # Published: the generation need not keep the tarball.
  rm -f "$tgz"
  ND_INST_GUI_BIN="$bin"
}

# _nd_inst_publish_gui_mac: the staged zip into ~/Applications/nice-dns.app
# (macOS). Like the Linux publish, every failure leaves the earlier app and
# says so, and never fails the install.
_nd_inst_publish_gui_mac() {
  local zip base app apps new old top v rc to=""
  ND_INST_GUI_BIN=""
  base="$(dirname "$(_nd_inst_gui_dir)")" app="$(_nd_inst_gui_app)"
  apps="$(dirname "$app")"
  # A publish cut off between its two renames left the earlier app aside: put
  # it back, then clear what any earlier publish left.
  if [ ! -e "$app" ]; then
    for old in "$base"/.gui.old.*; do
      [ -d "$old/Contents" ] && mkdir -p "$apps" && mv "$old" "$app" && break
    done
  fi
  # A set-aside app that could not go back is the only one: keep it.
  if [ ! -d "$app" ]; then
    for old in "$base"/.gui.old.*; do
      [ -d "$old/Contents" ] || continue
      _nd_inst_gui_note "The earlier nice-dns.app set aside at $old could not be put back at $app; it is kept there" "GUI not updated"
      return 0
    done
  fi
  rm -rf "$base"/.gui.new.* "$base"/.gui.old.*
  zip="$(_nd_inst_gui_staged)"
  [ -f "$zip" ] || return 0
  new="$base/.gui.new.$$" old="$base/.gui.old.$$"
  if ! { mkdir -p "$base" && mkdir "$new" && ditto -x -k "$zip" "$new"; }; then
    rm -rf "${new:?}"
    _nd_inst_gui_note "Could not unpack nice-dns-gui under $base" "GUI not installed"
    return 0
  fi
  # Exactly nice-dns.app: a directory of plain files and directories (no
  # link, nothing else) holding its program and Info.plist.
  top="$(cd "$new" && find . -mindepth 1 -maxdepth 1 | LC_ALL=C sort | tr '\n' ' ')"
  if [ "$top" != "./nice-dns.app " ] || [ -L "$new/nice-dns.app" ] || [ ! -d "$new/nice-dns.app" ] \
    || [ -n "$(find "$new/nice-dns.app" ! -type f ! -type d | head -n 1)" ] \
    || [ ! -f "$new/nice-dns.app/Contents/MacOS/NiceDNSGUI" ] || [ ! -f "$new/nice-dns.app/Contents/Info.plist" ]; then
    rm -rf "${new:?}"
    _nd_inst_gui_note "The nice-dns-gui asset does not hold just nice-dns.app" "GUI not installed"
    return 0
  fi
  # curl sets no quarantine, but whatever else touched the file might have:
  # an ad-hoc signed app launches only without it.
  if ! xattr -dr com.apple.quarantine "$new/nice-dns.app"; then
    rm -rf "${new:?}"
    _nd_inst_gui_note "Could not clear the quarantine of nice-dns.app" "GUI not installed"
    return 0
  fi
  # The program must start here. A program that hangs is cut off after 20 s
  # where timeout exists.
  command -v timeout >/dev/null 2>&1 && to="timeout 20"
  rc=0; v="$($to "$new/nice-dns.app/Contents/MacOS/NiceDNSGUI" --version 2>&1)" || rc=$?
  v="${v%%"$ND_INST_NL"*}"
  case "$rc:$v" in
    "0:nice-dns-gui "*) ;;
    *)
      rm -rf "${new:?}"
      _nd_inst_gui_note "nice-dns-gui does not start on this host (${v:-no output}; exit $rc)" "GUI not installed"
      return 0 ;;
  esac
  mkdir -p "$apps" || { rm -rf "${new:?}"; _nd_inst_gui_note "Could not make $apps" "GUI not installed"; return 0; }
  if [ -e "$app" ] || [ -L "$app" ]; then mv "$app" "$old" || { rm -rf "${new:?}"; _nd_inst_gui_note "Could not replace $app"; return 0; }; fi
  mv "$new/nice-dns.app" "$app" || { [ ! -e "$old" ] || mv "$old" "$app"; rm -rf "${new:?}"; _nd_inst_gui_note "Could not replace $app"; return 0; }
  rm -rf "${new:?}" "${old:?}"
  # Published: the generation need not keep the zip.
  rm -f "$zip"
  ND_INST_GUI_BIN="$app"
}

# _nd_inst_gui_forget <published.tsv> [keep...]: removes the program,
# launcher and icon a publish recorded, but not the paths named in keep. A
# recorded path counts only when it is absolute and has its own file name.
_nd_inst_gui_forget() {
  local rec="$1" k f x
  shift
  [ -f "$rec" ] || return 0
  while IFS="$ND_INST_TAB" read -r k f; do
    case "$k:$f" in
      program:/*/nice-dns-gui|launcher:/*/applications/nice-dns.desktop|icon:/*/apps/nice-dns.png) ;;
      *) continue ;;
    esac
    for x in "$@"; do [ "$x" != "$f" ] || continue 2; done
    rm -f "$f"
  done <"$rec"
}

# _nd_inst_gui_remove: the program, the launcher, the icon and the files.
_nd_inst_gui_remove() {
  local dir desk
  if [ "$ND_INST_PLATFORM" != linux ]; then
    rm -rf "$(_nd_inst_gui_app)" "$(dirname "$(_nd_inst_gui_dir)")"/.gui.*
    return 0
  fi
  dir="$(_nd_inst_gui_dir)" desk="$(_nd_inst_gui_desktop)"
  # Where the install published them, then where they go by default.
  _nd_inst_gui_forget "$dir/published.tsv"
  rm -f "$HOME/.local/bin/nice-dns-gui" "$(_nd_inst_command_fallback_dir)/nice-dns-gui" "$desk" "$(_nd_inst_gui_icon)" \
    "$HOME/.local/share/applications/nice-dns.desktop" "$HOME/.local/share/icons/hicolor/256x256/apps/nice-dns.png"
  rm -rf "${dir:?}" "$(dirname "$dir")"/.gui.*
  if command -v update-desktop-database >/dev/null 2>&1; then update-desktop-database "$(dirname "$desk")" >/dev/null 2>&1 || true; fi
  _nd_inst_gui_icon_cache "$(dirname "$(dirname "$(dirname "$(_nd_inst_gui_icon)")")")"
}

# ─────────── the terminal UI (terminal UI plan, Stage 2) ───────────
# The release asset nice-dns-tui-linux-<arch> (release/assets.lock row
# `asset tui linux <arch> <url> <sha256>`) is one static program. Preparation
# downloads it into the generation and keeps it only when its sha256 is the
# lock's; a fully successful install puts it beside the command. As with the
# GUI, an install without it goes on and says so, now and in its last lines.
ND_INST_TUI_MISSING="the terminal UI is not installed; nice-dns reinstall with network adds it"

_nd_inst_tui_staged() { printf '%s\n' "$ND_INST_STATE/generations/$ND_INST_GEN/nice-dns-tui"; }

# _nd_inst_stage_tui: preparation (release/bootstrap.tsv `tui-asset`); with
# the UI `none` it only checks the lock.
_nd_inst_stage_tui() {
  local lock="$ND_INST_TREE/release/assets.lock" arch row url sha dst rc got
  ND_INST_GUI_NOTE=""
  _nd_inst_assets_check "$lock" || return 1
  [ "$ND_INST_UI_PICK" = terminal ] || return 0
  arch="$(_nd_inst_asset_arch)"
  row="$(awk -F '\t' -v a="$arch" '$1 == "asset" && $2 == "tui" && $3 == "linux" && $4 == a { print $5 "\t" $6; exit }' "$lock")"
  if [ -z "$row" ]; then
    _nd_inst_gui_note "No nice-dns-tui release asset for linux/${arch:-$(uname -m)} in release/assets.lock" "the terminal UI is not installed"
    return 0
  fi
  url="${row%%"$ND_INST_TAB"*}" sha="${row#*"$ND_INST_TAB"}"
  dst="$(_nd_inst_tui_staged)"
  rm -f "$dst" "$dst.part"
  echo "▸ Fetching nice-dns-tui (linux/$arch)"
  rc=0
  _nd_inst_fetch_asset "$url" "$dst.part" || rc=$?
  if [ "$rc" != 0 ]; then
    _nd_inst_gui_note "The nice-dns-tui download failed (curl exit $rc)" "$ND_INST_TUI_MISSING${ND_INST_FETCH_WHY:+. Last try: $ND_INST_FETCH_WHY}"
    return 0
  fi
  got="$(health_sha_file "$dst.part")" || got=""
  if [ "$got" != "$sha" ]; then
    rm -f "$dst.part"
    _nd_inst_gui_note "The nice-dns-tui download's sha256 is not the one release/assets.lock pins; it was not installed" "$ND_INST_TUI_MISSING"
    return 0
  fi
  mv -f "$dst.part" "$dst"
}

# _nd_inst_publish_tui: the staged program beside the command, by rename, once
# it has answered --version here. Sets ND_INST_TUI_BIN; every failure leaves
# what was there and says so.
_nd_inst_publish_tui() {
  local src d new v rc to=""
  ND_INST_TUI_BIN=""
  src="$(_nd_inst_tui_staged)"
  [ -f "$src" ] || return 0
  d="$(_nd_inst_command_dir)" || { _nd_inst_gui_note "No directory for the nice-dns-tui program" "the terminal UI is not installed"; return 0; }
  new="$d/.nice-dns-tui.new.$$"
  if ! { cp "$src" "$new" && chmod 755 "$new"; }; then
    rm -f "$new"
    _nd_inst_gui_note "Could not write nice-dns-tui under $d" "the terminal UI is not installed"
    return 0
  fi
  command -v timeout >/dev/null 2>&1 && to="timeout 20"
  rc=0; v="$($to "$new" --version 2>&1)" || rc=$?
  v="${v%%"$ND_INST_NL"*}"
  case "$rc:$v" in
    "0:nice-dns-tui "*) ;;
    *)
      rm -f "$new"
      _nd_inst_gui_note "nice-dns-tui does not start on this host (${v:-no output}; exit $rc)" "the terminal UI is not installed"
      return 0 ;;
  esac
  if ! mv -f "$new" "$d/nice-dns-tui"; then
    rm -f "$new"
    _nd_inst_gui_note "Could not replace $d/nice-dns-tui" "the terminal UI is not installed"
    return 0
  fi
  rm -f "$src"
  ND_INST_TUI_BIN="$d/nice-dns-tui"
}

_nd_inst_tui_remove() {
  [ "$ND_INST_PLATFORM" = linux ] || return 0
  rm -f "$HOME/.local/bin/nice-dns-tui" "$(_nd_inst_command_fallback_dir)/nice-dns-tui"
}

# _nd_inst_publish_ui: the UI this machine gets, then the other one goes. A UI
# that could not be published leaves the earlier one, so a machine that had a
# UI keeps one. The helper is there for the window alone (DEC-036) and goes
# with it, last.
_nd_inst_publish_ui() {
  local h="${ND_INST_ROOT:-}$ND_ROOT_HELPER_DEB"
  case "$ND_INST_UI_PICK" in
    window)
      _nd_inst_publish_gui
      [ -z "${ND_INST_GUI_BIN:-}" ] || _nd_inst_tui_remove
      return 0 ;;
    terminal)
      _nd_inst_publish_tui
      [ -n "$ND_INST_TUI_BIN" ] || return 0 ;;
    none) _nd_inst_tui_remove ;;
  esac
  if [ -e "$(_nd_inst_gui_dir)" ] || [ "$(_nd_inst_ui_installed)" = window ]; then _nd_inst_gui_remove; fi
  if [ -e "$h" ] && ! nd_root_deb remove-helper; then
    ND_INST_HELPER_NOTE="! nice-dns-helper could not be removed (see above); the next install or nice-dns uninstall removes it."
    echo "$ND_INST_HELPER_NOTE" >&2
  fi
}

# nd_install_linux_prepare_images: builds unbound and pi-hole (and the hardened
# base) under generation tags and pulls the proxy, all while the running stack
# keeps serving from its own images.
nd_install_linux_prepare_images() {
  local gen="$ND_INST_GEN"
  cd "$ND_INST_TREE" || return 1
  # No --dns: the builds resolve through podman's default resolver, i.e. the
  # host's resolver as it stands in preparation (the running stack, the
  # owner's on a first install, or Mullvad's default DNS when the Mullvad
  # step switched to it). A VPN that confines DNS, such as Mullvad
  # custom DNS, refuses a hard-coded public resolver: the pi-hole build's
  # `apk -U upgrade` failed that way (BL-047, measured 2026-10-11).
  #
  # The bases are the locked digests (release/images.lock), pulled here and
  # passed as BASE_IMAGE, so a build never floats to whatever :latest is today
  # (Task 1.3); the hardened base's Alpine is its locked digest too, put in
  # place of its Dockerfile's FROM with --from. A base that exists only
  # locally, such as the hardened base, still builds: with --pull=newer
  # podman suppresses pull errors when a local image exists.
  #
  # --no-cache because --pull only governs the FROM base, not the RUN layers.
  # Our RUN steps fetch from the network — pihole/Containerfile runs `pihole -g`
  # for the gravity blocklists and `apk -U upgrade` for security updates,
  # unbound/Containerfile runs post-install.sh — so a replayed layer means an
  # image whose blocklists and package updates are as old as the build that
  # first populated the cache.
  #
  # Before Sub-plan 4 the teardown removed the unbound and pi-hole images
  # first, and on podman that also invalidates their cached layers, so this was
  # mostly covered already. "Mostly" is the problem: it made freshness a side
  # effect of teardown ordering and of podman's cache-invalidation behaviour
  # rather than something this build actually asks for. Measured on podman
  # 5.8.1 with a probe image whose RUN step records a timestamp: rebuilding
  # while the image still exists replays the cached layer (identical stamp),
  # --no-cache does not. The builds now run before the teardown, next to the
  # running stack's images, so --no-cache is what keeps them fresh.
  #
  # The standard and hardened entrypoints build with the same flags.
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    _nd_inst_linux_hardened_base || return 1
  else
    _nd_inst_retry_lookup podman pull "$ND_INST_PINNED_PIHOLE" || return 1
    _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled base "$ND_INST_PINNED_PIHOLE" || return 1
  fi
  _nd_inst_retry_lookup podman pull "$ND_INST_PINNED_UNBOUND" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled base "$ND_INST_PINNED_UNBOUND" || return 1
  _nd_inst_record_blocklist || return 1
  podman build "${ND_INST_LINUX_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=$ND_INST_PINNED_UNBOUND" \
    -t "localhost/unbound:$gen" unbound/ || return 1
  _nd_inst_record_image unbound "localhost/unbound:$gen" || return 1
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    # Hardened-base Pi-hole: pihole-hardened/Containerfile `FROM`s the hardened
    # base and layers on the gravity DB, allowlist seeds, and post-install.sh
    # lockdown. The build context is the repo root.
    podman build "${ND_INST_LINUX_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=localhost/pi-hole-hardened-base:$gen" \
      -t "localhost/pi-hole:$gen" -f pihole-hardened/Containerfile . || return 1
  else
    podman build "${ND_INST_LINUX_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=$ND_INST_PINNED_PIHOLE" \
      -t "localhost/pi-hole:$gen" pihole/ || return 1
  fi
  _nd_inst_record_image pi-hole "localhost/pi-hole:$gen" || return 1
  # The proxy is pulled by its locked digest, not built. Its generation tag
  # keeps the image this generation ran for rollback; :latest (the name the
  # quadlet runs) moves to it only at activation.
  _nd_inst_retry_lookup podman pull "$ND_INST_PINNED_PROXY" || return 1
  podman tag "$ND_INST_PINNED_PROXY" "localhost/tor-${ND_INST_VARIANT}:$gen" || return 1
  _nd_inst_record_image proxy "localhost/tor-${ND_INST_VARIANT}:$gen" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled proxy "$ND_INST_PINNED_PROXY"
}

# Build the hardened Pi-hole base under its generation tag from the tree's
# pihole-hardened/base, on the locked Alpine, before the downstream
# pihole-hardened/Containerfile build.
_nd_inst_linux_hardened_base() {
  local base_img="localhost/pi-hole-hardened-base:$ND_INST_GEN" dir
  echo "▸ Building the hardened base from the nice-dns tree…"
  dir="$(_nd_inst_hardened_base)" || return 1
  _nd_inst_retry_lookup podman pull "$ND_INST_PINNED_HARDENED_OS" || return 1
  _nd_inst_record_image hardened-os "$ND_INST_PINNED_HARDENED_OS" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled base "$ND_INST_PINNED_HARDENED_OS" || return 1
  podman build "${ND_INST_LINUX_BUILD_FLAGS[@]}" --from "$ND_INST_PINNED_HARDENED_OS" -t "$base_img" "$dir" || return 1
  _nd_inst_record_image hardened-base "$base_img"
}

# nd_install_linux_stop_stack: the interruption. It stops the stack and removes
# its quadlets (a variant switch must not leave the other proxy's), but keeps
# every image (the previous generation is the rollback target, ARCH-08) and
# never touches host DNS: the resolver keeps its pin, so it fails closed until
# the new stack answers. The files it removes were saved by
# nd_install_save_previous.
nd_install_linux_stop_stack() {
  local svc name
  # Stop and disable user-mode quadlet services, then remove quadlet files.
  # nice-dns-warmup is here only to clean up after older installs that
  # shipped the (since-removed) cache pre-seed unit; current installs
  # never lay it down. Safe to drop from this list once enough cycles
  # of `uninstall` have run in the wild.
  for svc in pi-hole unbound tor-haproxy tor-socat nice-dns-pod nice-dns-network nice-dns-warmup; do
    systemctl --user disable --now "${svc}.service" 2>/dev/null || true
  done
  rm -f "$HOME/.config/containers/systemd/"{pi-hole,unbound,tor-haproxy,tor-socat}.container \
        "$HOME/.config/containers/systemd/pi-hole.container.d/50-nice-dns-caps.conf" \
        "$HOME/.config/containers/systemd/nice-dns.pod" \
        "$HOME/.config/containers/systemd/nice-dns.network" \
        "$HOME/.config/systemd/user/nice-dns-warmup.service" \
        "$HOME/.local/bin/nice-dns-warmup" \
        "$HOME/.config/nice-dns/warmup-domains.txt" \
        "$HOME/.config/containers/containers.conf.d/90-nice-dns-firewall.conf"
  # rmdir, not rm -r: a drop-in the operator added there stays.
  rmdir "$HOME/.config/containers/systemd/pi-hole.container.d" 2>/dev/null || true
  systemctl --user daemon-reload 2>/dev/null || true

  # Containers, network (images stay)
  podman pod rm -f nice-dns 2>/dev/null || true
  for name in tor-socat tor-haproxy unbound pi-hole; do
    podman rm -f "$name" 2>/dev/null || true
  done
  podman network rm dnsnet 2>/dev/null || true
}

# _nd_inst_linux_stop_new: the rollback's first step, the new stack goes.
_nd_inst_linux_stop_new() {
  local svc name
  for svc in pi-hole unbound tor-haproxy tor-socat nice-dns-pod; do
    systemctl --user stop "${svc}.service" 2>/dev/null || true
  done
  podman pod rm -f nice-dns 2>/dev/null || true
  for name in tor-socat tor-haproxy unbound pi-hole; do
    podman rm -f "$name" 2>/dev/null || true
  done
}

# The NetworkManager lockdown (dns=none, the pin's dispatcher hook, the
# per-device IPv6 hook) and the IPv6 switch are deb/root-ops pin's
# _nm_lockdown and _ipv6_disable.

# ─────────────────────────── Mullvad's DNS setting (BL-048) ──────────────────
#
# Mullvad VPN, connected, writes its own DNS servers into /etc/resolv.conf
# and overwrites the pin within milliseconds, unless its setting is custom
# 127.0.0.1; with that setting and nothing answering at 127.0.0.1 the host
# has no DNS at all (measured 2026-10-12, Mullvad 2026.3). So when Mullvad is
# installed, the Linux install records the setting it finds in
#   <state>/generations/<gen>/mullvad-dns.tsv   (0600)
# once the source is staged and before the preparation's own network steps,
# switches to Mullvad's default DNS only when no nice-dns stack is running
# and none of a loopback-only custom setting's servers answers, sets custom
# 127.0.0.1 right after the pin, and puts a setting back: the one this
# install found on a rollback or a failed preparation, the one from before
# nice-dns on an uninstall (user decision 2026-10-12, DEC-019). custom
# 127.0.0.1 found with no earlier record is nice-dns's own address (set by
# hand for an install from before records), not a setting from before
# nice-dns: nothing answers it once nice-dns is gone, so, like the helper's
# origin legacy, its stand-in is Mullvad's default. A setting the install
# cannot read stops it before any change.

ND_INST_MULLVAD_SCHEMA='nice-dns-mullvad-dns/1'
ND_INST_MULLVAD=0 ND_INST_MULLVAD_CHANGED=0
# A DNS server word: dotted IPv4, or IPv6 (hex groups with at least one ':').
# Spelled without a counted group: mawk 1.3.4 (Ubuntu, Mint) never matched
# ([0-9]{1,3}\.){3}. [.] rather than \., which awk -v reads as an escape.
ND_INST_MULLVAD_IP_ERE='^([0-9]{1,3}[.][0-9]{1,3}[.][0-9]{1,3}[.][0-9]{1,3}|[0-9A-Fa-f]*:[0-9A-Fa-f:.]*)$'

# _nd_inst_mullvad_read: Mullvad's current DNS setting as words, "custom
# <ip>..." or "default [<block>...]" (ads, trackers, malware, adult-content,
# gambling, social-media: the content blocking that is on). Fails on output
# it does not know.
_nd_inst_mullvad_read() {
  local out
  out="$(mullvad dns get 2>/dev/null)" || return 1
  printf '%s\n' "$out" | awk -v ip="$ND_INST_MULLVAD_IP_ERE" '
    NR == 1 { if ($0 == "Custom DNS: yes") m = "custom"; else if ($0 == "Custom DNS: no") m = "default"; else { bad = 1; exit } next }
    m == "custom" && NR == 2 { if ($0 != "Servers:") { bad = 1; exit } next }
    m == "custom" { if ($0 !~ ip) { bad = 1; exit } s = s " " $0; n++; next }
    {
      if ($0 !~ /^Block (ads|trackers|malware|adult content|gambling|social media): (true|false)$/) { bad = 1; exit }
      if ($NF == "true") { k = $0; sub(/^Block /, "", k); sub(/: true$/, "", k); gsub(/ /, "-", k); s = s " " k }
      d++
    }
    END { if (bad || m == "" || (m == "custom" && n == 0) || (m == "default" && d != 6)) exit 1; print m s }'
}

# _nd_inst_mullvad_record_get <file> <key>: a recorded setting as words.
_nd_inst_mullvad_record_get() {
  local f="$1" first=""
  if [ -L "$f" ] || [ ! -f "$f" ]; then return 1; fi
  IFS= read -r first <"$f" || true
  [ "$first" = "schema$ND_INST_TAB$ND_INST_MULLVAD_SCHEMA" ] || return 1
  awk -F '\t' -v k="$2" -v ip="$ND_INST_MULLVAD_IP_ERE" '
    NR > 1 && $1 == k {
      if ($2 == "custom") { if (NF < 3) exit 1; for (i = 3; i <= NF; i++) if ($i !~ ip) exit 1 }
      else if ($2 == "default") { for (i = 3; i <= NF; i++) if ($i !~ /^(ads|trackers|malware|adult-content|gambling|social-media)$/) exit 1 }
      else exit 1
      s = $2; for (i = 3; i <= NF; i++) s = s " " $i; print s; found = 1; exit
    }
    END { if (!found) exit 1 }' "$f"
}

# _nd_inst_mullvad_apply <custom|default> <word>...: sets Mullvad's DNS.
_nd_inst_mullvad_apply() {
  local m="$1" w
  shift
  case "$m" in
    custom) mullvad dns set custom "$@" >/dev/null ;;
    default)
      for w in "$@"; do set -- "$@" "--block-$w"; shift; done
      mullvad dns set default "$@" >/dev/null ;;
    *) return 1 ;;
  esac
}

# _nd_inst_mullvad_loopback_only <word>...: the setting is custom with only
# loopback servers.
_nd_inst_mullvad_loopback_only() {
  local w
  [ "${1:-}" = custom ] || return 1
  shift
  for w in "$@"; do case "$w" in 127.*|::1) ;; *) return 1 ;; esac; done
}

# _nd_inst_mullvad_restore <file> <key>: puts a recorded setting back.
_nd_inst_mullvad_restore() {
  local s
  s="$(_nd_inst_mullvad_record_get "$1" "$2")" || {
    _nd_inst_err "the recorded Mullvad DNS setting ($1) cannot be read; set it by hand with 'mullvad dns set ...', then remove that file and run the uninstall again"; return 1; }
  # shellcheck disable=SC2086  # the recorded words
  _nd_inst_mullvad_apply $s || { _nd_inst_err "could not set Mullvad's DNS back to: $s (is mullvad-daemon running?)"; return 1; }
  echo "  • Mullvad's DNS setting is back to: $s"
}

# _nd_inst_linux_prep_exit: the EXIT trap of the preparation once Mullvad's
# setting may have changed, or (Linux and macOS) once install-helper ran: a
# failure or a signal puts them back (the interruption's own trap,
# _nd_inst_exit_trap, replaces this one).
_nd_inst_linux_prep_exit() {
  local rc=$?
  trap - EXIT
  # A second Ctrl-C must not cut the restore short.
  trap '' INT TERM HUP
  set +e
  if [ "$rc" -ne 0 ] && [ "$ND_INST_MULLVAD_CHANGED" = 1 ]; then
    _nd_inst_mullvad_restore "$ND_INST_STATE/generations/$ND_INST_GEN/mullvad-dns.tsv" before_install
  fi
  [ "$rc" -eq 0 ] || _nd_inst_helper_undo
  _nd_inst_sudo_keepalive_stop
  nd_root_runner_stop
  [ -z "${ND_INST_CLEANUP:-}" ] || rm -rf "${ND_INST_CLEANUP:?}"
  [ -z "${ND_INST_WORK:-}" ] || rm -rf "${ND_INST_WORK:?}"
  exit "$rc"
}

# _nd_inst_mullvad_answers <word>...: a nice-dns stack is running, or one of
# the setting's servers answers. A running stack counts even when it is slow
# (a Tor round trip takes 3-7 s): switching then would send the preparation's
# DNS around Tor.
_nd_inst_mullvad_answers() {
  local w
  shift
  systemctl --user is-active --quiet nice-dns-pod.service 2>/dev/null && return 0
  command -v dig >/dev/null 2>&1 || return 1
  for w in "$@"; do
    if dig "@$w" +time=5 +tries=2 +short "$ND_INST_PROBE_NAME" 2>/dev/null | grep -Eq '^[0-9.]+$'; then return 0; fi
  done
  return 1
}

# nd_install_linux_mullvad_prepare: with Mullvad installed, records its DNS
# setting and, when no nice-dns stack runs and none of a loopback-only custom
# setting's servers answers, switches to Mullvad's default DNS so the
# preparation can resolve. Runs once the source is staged, before the
# preparation's own network steps (a run without a checkout has cloned the
# source by then, which needs DNS); refuses (exit 1) when the setting cannot
# be read.
nd_install_linux_mullvad_prepare() {
  local now prev="" rec pf
  command -v mullvad >/dev/null 2>&1 || return 0
  now="$(_nd_inst_mullvad_read)" || {
    _nd_inst_err "Mullvad is installed, but its DNS setting cannot be read ('mullvad dns get'; is mullvad-daemon running?); nothing was changed."
    exit 1; }
  rec="$ND_INST_STATE/generations/$ND_INST_GEN/mullvad-dns.tsv"
  pf="$ND_INST_STATE/generations/$ND_INST_PREV/mullvad-dns.tsv"
  # custom 127.0.0.1 is what the previous install left: the setting from
  # before nice-dns is the one it carried. Any other setting is the owner's.
  if [ "$ND_INST_PREV" != none ] && [ -f "$pf" ] && [ "$now" = "custom 127.0.0.1" ]; then
    prev="$(_nd_inst_mullvad_record_get "$pf" before_nicedns)" || {
      _nd_inst_err "the Mullvad DNS setting recorded in $pf cannot be read; nothing was changed."; exit 1; }
  fi
  if [ -z "$prev" ] && [ "$now" = "custom 127.0.0.1" ]; then prev=default; fi
  [ -n "$prev" ] || prev="$now"
  _nd_inst_write_file "$rec" "$(printf 'schema\t%s\nbefore_install\t%s\nbefore_nicedns\t%s' "$ND_INST_MULLVAD_SCHEMA" \
    "$(printf '%s' "$now" | tr ' ' '\t')" "$(printf '%s' "$prev" | tr ' ' '\t')")" || exit 1
  ND_INST_MULLVAD=1
  trap '_nd_inst_linux_prep_exit' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  echo "  • Mullvad's DNS setting is recorded: $now"
  # shellcheck disable=SC2086  # the setting's words
  _nd_inst_mullvad_loopback_only $now || return 0
  # shellcheck disable=SC2086
  if _nd_inst_mullvad_answers $now; then return 0; fi
  echo "▸ Mullvad's custom DNS ($now) has nothing answering and no nice-dns stack runs: using Mullvad's default DNS until the stack is pinned."
  ND_INST_MULLVAD_CHANGED=1
  _nd_inst_mullvad_apply default || { _nd_inst_err "could not switch Mullvad to its default DNS"; exit 1; }
  printf 'switched\tdefault\n' >>"$rec"
}

# _nd_inst_linux_mullvad_loopback: after the pin, Mullvad's DNS goes to
# custom 127.0.0.1, the one setting that keeps the pin (and the stack) in use.
_nd_inst_linux_mullvad_loopback() {
  [ "$ND_INST_MULLVAD" = 1 ] || return 0
  ND_INST_MULLVAD_CHANGED=1
  mullvad dns set custom 127.0.0.1 >/dev/null || { _nd_inst_err "could not set Mullvad's DNS to custom 127.0.0.1"; return 1; }
  echo "  • Mullvad's DNS is custom 127.0.0.1, the stack."
}

# _nd_inst_linux_mullvad_uninstall: while Mullvad's setting is still the
# custom 127.0.0.1 an install set, puts back the one from before nice-dns
# (the current generation's record; without one, an install from before
# records, Mullvad's default). A setting the owner changed since is left as
# it is. Fails when the setting or the record cannot be read.
_nd_inst_linux_mullvad_uninstall() {
  local sd g="" rec now
  command -v mullvad >/dev/null 2>&1 || return 0
  sd="$(nd_install_state_dir)" || return 1
  if [ -e "$sd/current" ] || [ -L "$sd/current" ]; then
    g="$(nd_install_read_current "$sd")" || {
      _nd_inst_err "Mullvad's DNS setting was not given back: the current generation cannot be read"; return 1; }
  fi
  now="$(_nd_inst_mullvad_read)" || {
    _nd_inst_err "Mullvad's DNS setting was not given back: 'mullvad dns get' failed (is mullvad-daemon running?). Start it and run the uninstall again."; return 1; }
  if [ "$now" != "custom 127.0.0.1" ]; then
    echo "  • Mullvad's DNS setting ($now) was changed since the install; leaving it as it is."
    return 0
  fi
  rec="$sd/generations/$g/mullvad-dns.tsv"
  if [ -n "$g" ] && [ -f "$rec" ]; then
    _nd_inst_mullvad_restore "$rec" before_nicedns
    return
  fi
  echo "  • No record of Mullvad's DNS setting from before nice-dns (an install from before records): using Mullvad's default DNS."
  _nd_inst_mullvad_apply default || { _nd_inst_err "could not set Mullvad's DNS to its default (is mullvad-daemon running?)"; return 1; }
}

# _nd_inst_linux_mullvad_resolves: after an uninstall on a Mullvad host, says
# so when the host does not resolve. The resolver record may hold a file
# Mullvad wrote while connected, which only works through its tunnel
# (Stage 1 gate, 2026-10-12; measured live in Stage 3).
_nd_inst_linux_mullvad_resolves() {
  command -v mullvad >/dev/null 2>&1 || return 0
  command -v dig >/dev/null 2>&1 || return 0
  dig +time=3 +tries=2 +short "$ND_INST_PROBE_NAME" 2>/dev/null | grep -Eq '^[0-9.]+$' && return 0
  echo "  ! The host does not resolve now. With Mullvad installed, 'mullvad reconnect' (or 'mullvad dns set default') lets Mullvad write the host's resolver again." >&2
}

# nd_install_linux_pin: the resolver cutover, only after the new stack answers
# and the controller passed its self-check. The pin itself is the helper's.
nd_install_linux_pin() {
  ND_INST_PINNED=1
  # The boot-time pin service, the NetworkManager lockdown and the IPv6
  # switch on the devices there are (deb/root-ops pin-setup).
  nd_root_deb pin-setup
  # Then each Ethernet and Wi-Fi profile gets ipv6.method disabled, which a
  # rollback of this install gives back (DEC-020), and the pin itself
  # (deb/root-ops pin).
  ND_INST_V6_PROFILES=1
  nd_root_deb pin
  _nd_inst_linux_mullvad_loopback
}

# nd_install_linux_activate: records the owned DNS state, then interrupts,
# activates and pins, rolling back on any failure (see the transaction notes).
nd_install_linux_activate() {
  _nd_inst_begin_interruption
  _nd_inst_dns_helper snapshot
  nd_install_hold_controller
  nd_install_linux_stop_stack
  nd_install_linux_interrupt_prereqs
  nd_install_linux_activate_images
  nd_install_linux_state_volumes
  nd_install_seed_route
  # Quadlets, the bridge selection, the pod start and the controller install
  # (whose own self-check must pass before it replaces anything).
  ( cd "$ND_INST_TREE" && ./deb/persistent-podman.sh "$ND_INST_VARIANT" "$ND_INST_PIHOLE" )
  _nd_inst_step 3
  nd_install_wait_ready
  _nd_inst_step 4
  nd_install_controller_self_check
  nd_install_linux_pin
  nd_install_verify_pin
  # The profile step's undo list is for a rollback of this install only.
  if [ "${ND_INST_V6_PROFILES:-0}" = 1 ]; then
    nd_root_deb profiles-done || true
  fi
  _nd_inst_end_interruption
}

# nd_install_linux_uninstall: removes the stack, its images and controller,
# and gives back the DNS state recorded before nice-dns. System-wide tweaks
# (PPA pin, sysctl port range, AppArmor, subuid/subgid, cgroup delegation)
# are left in place — they're harmless and may be shared with other Podman
# workloads.
nd_install_linux_uninstall() {
  local ref ep sd dns_ok=1
  ND_INST_TREE="$ND_INST_SRC"
  nd_root_runner_start || true
  # Host DNS goes back first, while the stack still answers (BL-043 item 6,
  # WF-DNS-003), with the controller held so nothing restarts or pins it
  # meanwhile: the DNS state before nice-dns (resolv.conf, systemd-resolved,
  # the ipv6 sysctls and the NetworkManager/systemd files the pin installed),
  # then, only once that is back, Mullvad's DNS setting from before nice-dns
  # (BL-048, DEC-019). A failed restore keeps its record and stops nothing;
  # the exit trap releases the controller.
  _nd_inst_uninstall_hold
  _nd_inst_dns_helper restore || dns_ok=0
  if [ "$dns_ok" = 1 ]; then _nd_inst_linux_mullvad_uninstall || dns_ok=0; fi
  if [ "$dns_ok" = 0 ]; then
    _nd_inst_uninstall_kept
    return 1
  fi
  _nd_inst_uninstall_go
  nd_install_linux_stop_stack
  systemctl --user disable --now nice-dns-fetch-bridges.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/nice-dns-fetch-bridges.service" "$HOME/.local/bin/nice-dns-fetch-bridges"
  ep="$(_nd_inst_controller_entry)"
  if [ -n "$ep" ] && [ -f "$ep" ]; then bash "$ep" uninstall || true; fi
  systemctl --user daemon-reload 2>/dev/null || true
  # A unit that failed stays listed as "not-found failed" after its file is gone.
  for ref in nice-dns-pod nice-dns-network pi-hole unbound tor-haproxy tor-socat \
             nice-dns-health nice-dns-health-bridges nice-dns-health-update nice-dns-fetch-bridges; do
    systemctl --user reset-failed "$ref.service" 2>/dev/null || true
  done
  # The locally built images (localhost/unbound, localhost/pi-hole and the
  # hardened base), their generation tags, and the pulled tor images: those
  # are stored under their full docker.io/sureserver/... reference, which a
  # bare name does not match, so they are named in full.
  for ref in unbound pi-hole pi-hole-hardened-base \
             localhost/unbound:latest localhost/pi-hole:latest localhost/pi-hole-hardened-base:latest \
             docker.io/sureserver/tor-haproxy:latest docker.io/sureserver/tor-socat:latest \
             docker.io/sureserver/pi-hole-hardened:latest \
             $(ND_INST_PLATFORM=linux _nd_inst_generation_refs); do
    podman image rm -f "$ref" 2>/dev/null || true
  done
  _nd_inst_linux_mullvad_resolves
  # The pin helper and the legacy grub drop-in go.
  nd_root_deb uninstall
  nd_root_runner_stop
  _nd_inst_uninstall_state "$dns_ok"
  _nd_inst_uninstall_verdict "$dns_ok"
}

# _nd_inst_uninstall_state <dns_ok>: the instance state (Tor, root anchor,
# Pi-hole lists) and the admin password go last, and only once host DNS was
# given back. An uninstall that stops before that, or whose restore failed,
# keeps them, so an operator who then reinstalls instead of retrying loses
# nothing (Stage 2 gate second pass, 2026-09-28). The current-generation
# marker goes with them: a reinstall reads it as the generation to keep for
# rollback (nd_install_begin).
_nd_inst_uninstall_state() {
  local sd
  [ "$1" = 1 ] || return 0
  _nd_inst_state_remove
  _nd_inst_pihole_credential_remove
  # The generation records go with the marker (BL-061), and the state
  # directory once nothing else is left in it.
  if sd="$(nd_install_state_dir)"; then
    rm -f "${sd:?}/current" "${sd:?}/held"
    if [ -d "$sd/generations" ] && [ ! -L "$sd" ] && [ ! -L "$sd/generations" ]; then
      rm -rf "${sd:?}/generations"
    fi
    rmdir "$sd" 2>/dev/null || true
  fi
  # The bridges mode goes too, so a later install starts with bridges on
  # (BL-060), and the config directory once nothing else is left in it.
  rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns/bridges-mode.env"
  rmdir "${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns" 2>/dev/null || true
  _nd_inst_command_remove
}

# _nd_inst_uninstall_kept: an uninstall whose DNS restore failed, before it
# stopped anything (BL-043 item 6). The restore may have changed part of the
# host's DNS before it failed; its own message says which.
_nd_inst_uninstall_kept() {
  _nd_inst_err "host DNS was NOT given back in full (the message above says what the restore did and did not change), so the stack was not stopped or removed: nice-dns keeps running and answering, with its Tor state, root anchor, Pi-hole lists and admin password, and Unbound's route."
  _nd_inst_err "Fix the cause and run 'nice-dns uninstall' again."
}

# _nd_inst_uninstall_hold: before an uninstall gives host DNS back, the
# controller's schedules are held and, as `nice-dns restart` does
# (restart_take_lock), its state lock is taken: stopping a schedule does not
# end a pass already running, and a macOS rebuild would pin again. Up to
# ND_INST_LOCK_TRIES (125) tries, 5 s apart (the lock's lease is 600 s); a
# state directory that cannot be locked has no controller to wait for. From
# here the exit trap releases both on any exit, a signal included, until
# _nd_inst_uninstall_go.
_nd_inst_uninstall_hold() {
  local i=0 rc max="${ND_INST_LOCK_TRIES:-125}"
  ND_INST_HELD="" ND_INST_UNINSTALL_RELEASE=1 ND_INST_UNINSTALL_LOCK=""
  trap '_nd_inst_uninstall_exit' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  nd_install_hold_controller
  ND_PLATFORM="$ND_INST_PLATFORM"; export ND_PLATFORM
  # shellcheck source=lib/recovery.sh
  . "$ND_INST_SRC/lib/recovery.sh" || return 1
  while :; do
    # || keeps errexit (the entrypoints' set -e) from ending here on 2 or 3.
    rc=0; ND_INST_UNINSTALL_LOCK="$(nd_state_lock 2>/dev/null)" || rc=$?
    case "$rc" in
      0) return 0 ;;
      3) ;;
      *) ND_INST_UNINSTALL_LOCK=""; return 0 ;;
    esac
    ND_INST_UNINSTALL_LOCK=""
    i=$((i + 1))
    if [ "$i" -ge "$max" ]; then
      _nd_inst_err "a controller pass still holds its state lock; nothing was changed. Run 'nice-dns uninstall' again."
      return 1
    fi
    sleep 5
  done
}

# _nd_inst_uninstall_go: host DNS is back; from here the uninstall removes
# the controller and the stack, so nothing is released again.
_nd_inst_uninstall_go() {
  [ -z "${ND_INST_UNINSTALL_LOCK:-}" ] || nd_state_unlock "$ND_INST_UNINSTALL_LOCK" >/dev/null 2>&1 || true
  ND_INST_UNINSTALL_LOCK="" ND_INST_UNINSTALL_RELEASE=0
}

# _nd_inst_uninstall_exit: the uninstall's EXIT trap (it replaces the
# entrypoint's, whose cleanup it repeats).
_nd_inst_uninstall_exit() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP
  set +e
  [ -z "${ND_INST_UNINSTALL_LOCK:-}" ] || nd_state_unlock "$ND_INST_UNINSTALL_LOCK" >/dev/null 2>&1
  [ "${ND_INST_UNINSTALL_RELEASE:-0}" = 1 ] && _nd_inst_release_controller
  nd_root_runner_stop
  [ -z "${ND_INST_CLEANUP:-}" ] || rm -rf "${ND_INST_CLEANUP:?}"
  [ -z "${ND_INST_WORK:-}" ] || rm -rf "${ND_INST_WORK:?}"
  exit "$rc"
}

# _nd_inst_uninstall_verdict <dns_ok>: fails the uninstall when host DNS was
# not given back.
_nd_inst_uninstall_verdict() {
  [ "$1" = 1 ] && return 0
  _nd_inst_err "the stack is removed, but host DNS was NOT given back (see the helper's message above); it may still point at nice-dns, which is gone."
  _nd_inst_err "Fix the cause and run the uninstall again: the record of the state before nice-dns is kept, and so are the Tor state, root anchor, Pi-hole lists and admin password, and Unbound's route."
  return 1
}

# nd_install_linux_interrupt_prereqs: host changes that interrupt the running
# stack or host DNS, so they run only after the teardown.
nd_install_linux_interrupt_prereqs() {
  # NetworkManager's dns=dnsmasq runs a dnsmasq on port 53, which conflicts
  # with pi-hole. NetworkManager.conf is not nice-dns's to edit (Sub-plan 4:
  # only owned state changes): the owned 90-nice-dns.conf drop-in (dns=none,
  # which the pin installs anyway) overrides it, and a rollback or uninstall
  # removes it again.
  nd_root_deb interrupt-prereqs

  # Pick up subuid/subgid and cgroup delegation changes. It stops every
  # running container of this user (podman-system-migrate(1)), so it is not
  # part of preparation.
  podman system migrate

  # Reconcile the rootless firewall driver with the installed netavark's
  # capabilities before the stack starts (see the function comment). After
  # the teardown, which removes the drop-in.
  _nd_inst_linux_netavark_firewall_driver
}

# Podman 5.x defaults the network firewall_driver to "nftables", but the
# netavark nftables driver was only added in netavark 1.9.0. The sejug/podman
# PPA ships Podman 5.x and aardvark-dns but NOT netavark, so on stock Ubuntu the
# resolved netavark stays at 1.4.0 (iptables-only). With that skew every rootless
# podman bridge fails to come up — the pod's infra container exits 125 with
# "netavark: nftables support presently not available", which cascades into
# dependency failures on tor/unbound/pi-hole and the whole stack stays down.
#
# Pin the rootless firewall_driver to whatever the installed netavark can
# actually do. Written as a scoped containers.conf.d drop-in: it never touches
# the system /etc/containers/containers.conf nor the user's own containers.conf,
# and teardown removes it so a later netavark upgrade isn't shadowed.
_nd_inst_linux_netavark_firewall_driver() {
  local drop_in nv_ver
  drop_in="$HOME/.config/containers/containers.conf.d/90-nice-dns-firewall.conf"
  nv_ver=$(podman info --format '{{.Host.NetworkBackendInfo.Version}}' 2>/dev/null \
    | grep -oP '\d+\.\d+\.\d+' || echo "0.0.0")
  # netavark >= 1.9.0 has the nftables driver; leave Podman's default alone.
  if printf '1.9.0\n%s\n' "$nv_ver" | sort -V -C; then
    rm -f "$drop_in"
    return 0
  fi
  mkdir -p "$(dirname "$drop_in")"
  cat > "$drop_in" <<'EOF'
# Installed by nice-dns. netavark < 1.9.0 has no nftables firewall driver, but
# Podman 5.x defaults firewall_driver to "nftables" — the mismatch makes every
# rootless bridge fail with "nftables support presently not available". Pin the
# driver this netavark can actually use. Removed by `install-deb.sh uninstall`.
[network]
firewall_driver = "iptables"
EOF
}

# nd_install_linux_activate_images: points :latest at this generation, so the
# quadlets (Image=localhost/{unbound,pi-hole}:latest) run it unchanged.
nd_install_linux_activate_images() {
  local gen="$ND_INST_GEN" name
  for name in unbound pi-hole; do
    podman tag "localhost/$name:$gen" "localhost/$name:latest" || return 1
  done
  podman tag "localhost/tor-${ND_INST_VARIANT}:$gen" "docker.io/sureserver/tor-${ND_INST_VARIANT}:latest" || return 1
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    podman tag "localhost/pi-hole-hardened-base:$gen" localhost/pi-hole-hardened-base:latest || return 1
  fi
}

# ─────────────────────────── macOS ───────────────────────────────────────────

# nd_install_macos_host_prereqs: Homebrew packages, Rosetta and the runtime.
# A `container` upgrade stops the runtime (and the stack), so it is only
# detected here and applied by nd_install_macos_upgrade_runtime after the
# teardown.
nd_install_macos_host_prereqs() {
  local pkg
  # The helper first, so a run without a terminal takes every later root step
  # through the version this tree expects.
  nd_install_helper mac || return 1
  # The menu-bar app's release asset (Sub-plan 7 Task 2.1), landed in
  # ~/Applications only when the whole install succeeds.
  _nd_inst_stage_gui || return 1
  # -- Homebrew + container + Rosetta + git --
  if ! command -v brew >/dev/null; then
    echo "Homebrew not found. Install from https://brew.sh and re-run." >&2
    exit 1
  fi

  brew update

  # Install what's missing AND upgrade what's outdated. The previous form was
  # `brew list ... || brew install`, which only ever installed: once a host had
  # `container` at any version, every later reinstall kept it. Observed in the
  # wild on a host that had been installed months earlier — still running
  # container 0.11.0 while 1.2.2 was current, i.e. five minor releases of
  # networking and lifecycle fixes behind, with the installer reporting success.
  #
  # `brew outdated --quiet` lists only formulae with a newer version available,
  # so an up-to-date host does no work here.
  ND_INST_CONTAINER_UPGRADE=0
  for pkg in git container; do
    if ! brew list --formula "$pkg" >/dev/null 2>&1; then
      brew install --formula "$pkg"
    elif brew outdated --formula --quiet 2>/dev/null | grep -qx "$pkg"; then
      if [ "$pkg" = container ]; then
        # The upgrade stops the runtime, so it is applied in the interruption,
        # where host DNS stays pinned to the stopped stack: download it now
        # (Task 1.2/1.3 bootstrap inventory, release/bootstrap.tsv).
        brew fetch --formula container
        ND_INST_CONTAINER_UPGRADE=1
      else
        brew upgrade --formula "$pkg"
      fi
    fi
  done

  # Apple's container builder is arm64 native, but its VM mounts the host's
  # Rosetta so amd64 binaries can run during multi-arch builds (the builder
  # config sets rosetta:true unconditionally, with no flag to disable it).
  # Install Rosetta so the mount has something to point at; no-op when present.
  nd_root_mac host-prereqs

  # -- Bring up the runtime + default kernel --
  CONTAINER_BIN="${CONTAINER_BIN:-/opt/homebrew/bin/container}"
  # First-time start prompts [Y/n] for the kata kernel download;
  # _nd_inst_mac_runtime feeds `yes` so the install is non-interactive.
  _nd_inst_mac_runtime start >/dev/null
  nd_install_macos_runtime_images
}

# _nd_inst_mac_runtime_images <container program>: the images that version of
# Apple's runtime needs for itself, one a line: the builder's ([build]) and
# the init image every container starts with ([vminit]). Fails when it does
# not name both.
_nd_inst_mac_runtime_images() {
  "$1" system property list 2>/dev/null | awk '
    /^\[/ { s = $0 }
    /^image = "[^"]*"$/ { split($0, q, "\""); img[s] = q[2] }
    END {
      b = img["[build]"]; v = img["[vminit]"]; ok = "^[a-z0-9][A-Za-z0-9.:_@/-]*$"
      if (b !~ ok || v !~ ok) exit 1
      print b; print v
    }'
}

# _nd_inst_mac_package_images: the same for the `container` package Homebrew
# has fetched, from its own program, unpacked alone and removed again.
_nd_inst_mac_package_images() (
  pkg="$(brew --cache --formula container 2>/dev/null)" && [ -f "$pkg" ] || exit 1
  d="$(mktemp -d "${TMPDIR:-/tmp}/nice-dns-container.XXXXXXXX")" || exit 1
  trap 'rm -rf "${d:?}"' EXIT
  bin="$(tar -tzf "$pkg" 2>/dev/null | awk '$0 ~ "^container/[^/]+/bin/container$" && !b { b = $0 } END { print b }')"
  [ -n "$bin" ] && tar -xzf "$pkg" -C "$d" "$bin" && _nd_inst_mac_runtime_images "$d/$bin"
)

# _nd_inst_mac_pull_runtime_images <names>: pulls each one the host lacks.
# `image list` leaves the runtime's own images out; `image inspect` finds them.
_nd_inst_mac_pull_runtime_images() {
  local ref
  for ref in $1; do
    "$CONTAINER_BIN" image inspect "$ref" >/dev/null 2>&1 && continue
    echo "▸ Fetching $ref, which the container runtime needs"
    _nd_inst_retry_lookup "$CONTAINER_BIN" image pull "$ref" || { _nd_inst_err "could not fetch $ref"; return 1; }
  done
}

# nd_install_macos_runtime_images: the runtime's own images, fetched while
# DNS works. Once the stack is stopped nothing can fetch them, and neither
# the new stack nor the rollback starts without them (BL-071). A pending
# upgrade whose images cannot be had is put off; an image missing for the
# installed runtime ends the install here, with nothing touched.
nd_install_macos_runtime_images() {
  local names v why=""
  if [ "${ND_INST_CONTAINER_UPGRADE:-0}" = 1 ]; then
    if ! names="$(_nd_inst_mac_package_images)"; then
      why="its new package does not say which images it needs"
    elif ! _nd_inst_mac_pull_runtime_images "$names"; then
      why="the images its new version needs could not be fetched"
    fi
    if [ -n "$why" ]; then
      ND_INST_CONTAINER_UPGRADE=0
      v="$("$CONTAINER_BIN" --version 2>/dev/null | awk 'NR == 1 { print $4 }')" || v=""
      echo "  ! container stays at ${v:-its version}: $why. The install goes on; the next one tries the upgrade again." >&2
    fi
  fi
  if ! names="$(_nd_inst_mac_runtime_images "$CONTAINER_BIN")"; then
    echo "  ! warning: the container runtime does not name the images it needs, so they were not checked." >&2
    return 0
  fi
  _nd_inst_mac_pull_runtime_images "$names" && return 0
  _nd_inst_err "the container runtime starts nothing without that image, so the install ends here. Nothing was changed; run it again once DNS answers."
  return 1
}

# nd_install_macos_check_session: the runtime and the start-container agent
# live in the user's login session (gui/<uid>). An install outside it (ssh)
# reaches it through root-ops' `runtime` verb (_nd_inst_mac_runtime), so a
# session must exist, and that verb runs through sudo even where the helper
# runs every other root step (lib/root.sh): sudo must work now, so a
# password it cannot ask for fails here, not in the cutover. Either refusal
# comes before the install starts, before its generation is prepared
# (BL-052; Stage 2 gate review I1).
nd_install_macos_check_session() {
  [ "$(launchctl managername 2>/dev/null)" = Aqua ] && return 0
  if ! launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
    _nd_inst_err "a user must be logged in at the Mac: the container runtime and the start-container agent run in $(id -un)'s login session (gui/$(id -u)), and there is none. Log in at the Mac (or turn on automatic login) and run the install again; refusing before the install starts"
    return 1
  fi
  if ! sudo -n true 2>/dev/null && ! sudo -v; then
    _nd_inst_err "outside the Mac's login session (ssh) the install reaches the container runtime through sudo, and sudo could not authenticate here. Run it over 'ssh -t' so sudo can ask, or from Terminal at the Mac; refusing before the install starts"
    return 1
  fi
}

# nd_install_macos_check_uninstall: the uninstall's root steps (the DNS
# restore, the teardown, remove-helper) go through nice-dns-helper while it
# is usable for this tree at its version, else through sudo (lib/root.sh
# nd_root_mac). Outside the login session (ssh) a sudo that cannot ask fails
# them part-way: the restore, or past it the teardown. So that case refuses
# before any change (BL-068).
nd_install_macos_check_uninstall() {
  [ "$(launchctl managername 2>/dev/null)" = Aqua ] && return 0
  ND_INST_TREE="$ND_INST_SRC"
  _nd_root_helper_mac >/dev/null 2>&1 && return 0
  if ! sudo -n true 2>/dev/null && ! sudo -v; then
    _nd_inst_err "outside the Mac's login session (ssh) the uninstall's root steps go through sudo (nice-dns-helper is not installed, or cannot run them for this tree), and sudo could not authenticate here. Run it over 'ssh -t' so sudo can ask, or from Terminal at the Mac; nothing was changed"
    return 1
  fi
}

# _nd_inst_mac_runtime <start|status|stop>: the container runtime the
# start-container agent uses, in the user's login session (gui/<uid>). In
# that session (`launchctl managername` Aqua: Terminal) the CLI runs as
# before; outside it (ssh, Background) `system status` does not see that
# runtime, `system start` would start one in the ssh domain (2026-11-07:
# vmnet wedged, no DNS 11:11-13:01 UTC; BL-052) and `system stop` leaves it
# running (2026-11-19: the fresh-datapath restart did nothing; OD-6), so all
# three go through root-ops'
# `runtime` verb, which reaches gui/<uid> with launchctl asuser (BL-052,
# DEC-024). `yes` answers start's first-run prompts; the group swallows the
# SIGPIPE that hits it when the CLI exits, which would trip pipefail.
_nd_inst_mac_runtime() {
  case "${1:-}" in start|status|stop) ;; *) return 2 ;; esac
  if [ "$(launchctl managername 2>/dev/null)" = Aqua ]; then
    if [ "$1" = start ]; then { yes 2>/dev/null || true; } | "$CONTAINER_BIN" system "$1"; else "$CONTAINER_BIN" system "$1"; fi
  elif [ "$1" = start ]; then
    { yes 2>/dev/null || true; } | nd_root_mac runtime "$1"
  else
    nd_root_mac runtime "$1" </dev/null
  fi
}

# _nd_inst_mac_runtime_stop <what a running runtime would mean>: stops the
# runtime, then reads its status until it reports stopped: up to 10 reads,
# 2 s apart. The stop's own exit status is not the answer: a stop that
# reached no runtime exited 0 and left it running (2026-11-19, from ssh;
# OD-6). A runtime still running fails the step (BL-068).
_nd_inst_mac_runtime_stop() {
  local i=0 rc=0
  _nd_inst_mac_runtime stop >/dev/null 2>&1 || rc=$?
  while _nd_inst_mac_runtime status >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 10 ]; then
      _nd_inst_err "the container runtime did not stop, so $1 (the stop exited $rc; the status still reads running after $i reads)"
      return 1
    fi
    sleep 2
  done
}

# nd_install_macos_upgrade_runtime: the deferred `container` upgrade, in the
# interruption window.
nd_install_macos_upgrade_runtime() {
  [ "${ND_INST_CONTAINER_UPGRADE:-0}" = 1 ] || return 0
  if command -v container >/dev/null 2>&1; then
    # Stop the runtime before its binaries are replaced, so the
    # launchd-registered apiserver isn't left pointing at a path brew is
    # about to rewrite. The start below re-registers it.
    _nd_inst_mac_runtime_stop "brew would replace the binaries of a running runtime" || return 1
  fi
  # From the bottle fetched in preparation; no update: host DNS is pinned to
  # the stopped stack here (fails closed), so nothing may need the network.
  # The new runtime's own images are here too (nd_install_macos_runtime_images).
  HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade --formula container
  _nd_inst_mac_runtime start >/dev/null
}

# nd_install_macos_stage_tree: the build tree, a private copy under $HOME.
nd_install_macos_stage_tree() {
  # Place WORK under $HOME -- Apple Container's builder VM cannot read
  # /var/folders/.../T/ (the macOS default $TMPDIR), so mktemp -d lands in a
  # location the build context transfer can't see, yielding an empty context
  # and "lstat /etc: no such file or directory" during ADD/COPY.
  #
  # A clone already sits under $HOME (the entrypoint put it there). An in-tree
  # checkout is copied, so the macOS-only rewrites below never touch the
  # user's on-disk checkout.
  if [ "$ND_INST_ORIGIN" = checkout ]; then
    ND_INST_WORK="$(mktemp -d "$HOME/.nice-dns-install.XXXXXXXX")" || return 1
    cp -R "$ND_INST_SRC/." "$ND_INST_WORK/nice-dns" || return 1
    ND_INST_TREE="$ND_INST_WORK/nice-dns"
  else
    ND_INST_TREE="$ND_INST_SRC"
  fi
  nd_install_macos_rewrite_tree "$ND_INST_TREE"
}

# -- macOS-only unbound.conf + pihole.toml rewrites (cross-netns) --
# Linux runs pi-hole/unbound/tor-haproxy in a single Podman pod, so they share
# one network namespace and the stock configs (interface/upstream all set to
# 127.0.0.1) Just Work. Apple's `container` 0.11.0 has no pod / shared-netns
# support, so each container gets its own netns and its own IP from `dnsnet`.
# Patch the build tree (NOT the on-disk repo) so the macOS-built images
# bind on / forward to the dnsnet peer IPs. Linux is untouched. Written to a
# temp file and moved into place (no `sed -i ''`), so it runs on either sed.
#
# nd_install_macos_rewrite_tree <tree>
nd_install_macos_rewrite_tree() {
  local _uconf="$1/unbound/etc/unbound.conf" _rconf="$1/unbound/route/forward-route.conf"
  sed -e 's|^    interface: 127\.0\.0\.1$|    interface: 0.0.0.0|' \
      -e 's|^    access-control: 127\.0\.0\.0/8 allow$|    access-control: 127.0.0.0/8 allow\
    access-control: 172.31.240.248/29 allow|' \
      "$_uconf" >"$_uconf.nd-tmp" && mv -f "$_uconf.nd-tmp" "$_uconf" || return 1
  # The forwarder lives in the route include (unbound/route/forward-route.conf,
  # the image default route); unbound.conf only includes it.
  sed -e 's|^    forward-addr: 127\.0\.0\.1@853#tor\.cloudflare-dns\.com$|    forward-addr: 172.31.240.252@853#tor.cloudflare-dns.com|' \
      "$_rconf" >"$_rconf.nd-tmp" && mv -f "$_rconf.nd-tmp" "$_rconf" || return 1

  # Note: pi-hole's bundled pihole.toml hardcodes upstreams = ["127.0.0.1#5335"]
  # for the Linux pod path; on macOS unbound is a peer container at .251. We
  # can't sed the toml at build time — pi-hole runs `pihole -g` during image
  # build and pre-flights the configured upstream, which would fail (no unbound
  # yet). Instead, override at runtime via FTLCONF_dns_upstreams (set on the
  # pi-hole container in nd_install_macos_run_stack).
}

# nd_install_macos_prepare_images: the pulls (the proxy and the build bases,
# the hardened base's Alpine among them). Builds wait for the
# _nd_inst_containerfile_base <file>: the image its first FROM names (an
# ARG-named base resolves to the ARG's default).
_nd_inst_containerfile_base() {
  awk '
    /^ARG[ \t]+[A-Za-z_]+=/ { split($2, kv, "="); arg[kv[1]] = kv[2] }
    /^FROM[ \t]/ {
      b = $2
      if (b ~ /^\$\{[A-Za-z_]+\}$/) { n = substr(b, 3, length(b) - 3); b = arg[n] }
      print b; exit
    }' "$1"
}

# _nd_inst_macos_pull_base <ref> [<local name>]: a build base, pulled in
# preparation (and given a plain local name for the builder).
_nd_inst_macos_pull_base() {
  [ -n "$1" ] || { _nd_inst_err "cannot read a build base"; return 1; }
  _nd_inst_retry_lookup "$CONTAINER_BIN" image pull "$1" || return 1
  if [ -n "${2:-}" ]; then
    "$CONTAINER_BIN" image tag "$1" "$2" || return 1
    _nd_inst_record_image base "$2" || return 1
  fi
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled base "$1"
}

# interruption window.
nd_install_macos_prepare_images() {
  local gen="$ND_INST_GEN"
  # The tor proxy is the one image we don't build — it's pulled from Docker Hub.
  # `container run` has no --pull flag and reuses any locally cached copy without
  # consulting the registry, so an install on a host that ever ran nice-dns would
  # silently keep an old image indefinitely. Observed in practice: a host running
  # a four-month-old tor-haproxy (ConfluxEnabled 0, NumPrimaryGuards 2, timeout
  # server 60s) long after those were fixed upstream, which showed up as multi-
  # second cold DNS latency with nothing wrong in this repo. Pull explicitly, by
  # the reviewed digest in release/images.lock (Task 1.3); :latest moves to it
  # only at activation.
  _nd_inst_retry_lookup "$CONTAINER_BIN" image pull "$ND_INST_PINNED_PROXY" || return 1
  "$CONTAINER_BIN" image tag "$ND_INST_PINNED_PROXY" "tor-${ND_INST_VARIANT}:$gen" || return 1
  _nd_inst_record_image proxy "tor-${ND_INST_VARIANT}:$gen" || return 1
  _nd_inst_manifest_row "$ND_INST_MANIFEST" pulled proxy "$ND_INST_PINNED_PROXY" || return 1

  # The bases of the local builds, by their locked digests, pulled now while
  # host DNS still answers; the builds run later without --pull (see
  # nd_install_macos_build_images). Apple's builder resolves a local base only
  # by a plain name (fc5e6ec), so each gets one for this generation.
  _nd_inst_macos_pull_base "$ND_INST_PINNED_UNBOUND" "unbound-base:$gen" || return 1
  if [ "$ND_INST_PIHOLE" = standard ]; then
    _nd_inst_macos_pull_base "$ND_INST_PINNED_PIHOLE" "pihole-base:$gen" || return 1
  fi
  _nd_inst_record_blocklist || return 1

  [ "$ND_INST_PIHOLE" = hardened ] || return 0
  # The hardened base is not published: it is built from the tree's
  # pihole-hardened/base once the stack stops. Its Alpine is pulled now by
  # the locked digest, under the plain name its Dockerfile builds FROM.
  echo "▸ Preparing the hardened base (built from the nice-dns tree after the stack stops)…"
  _nd_inst_hardened_base >/dev/null || return 1
  _nd_inst_macos_pull_base "$ND_INST_PINNED_HARDENED_OS" "$ND_INST_HARDENED_OS_NAME"
}

# nd_install_macos_bridges: bridges.env, and the proxy's BRIDGEn arguments in
# ND_INST_BRIDGE_ARGS.
nd_install_macos_bridges() {
  local _bridges_file _nbridges=0 _bline _mode=on
  # The bridges mode (nice-dns bridges on|off), read as data: with
  # TOR_BRIDGES=off Tor runs direct, so no set is fetched or required.
  if [ "$(awk -F '=' '$1 == "TOR_BRIDGES" && NF >= 2 { v = $2 } END { print v }' "${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns/bridges-mode.env" 2>/dev/null)" = off ]; then
    _mode=off
  fi
  # Fetch default obfs4 bridges from the Tor Project on first install, then
  # pass them into the container. Idempotent: bridges.env is reused on re-runs.
  if [ "$_mode" = on ]; then "$ND_INST_TREE/scripts/fetch-bridges.sh" || return 1; fi
  # bridges.env is written without surrounding quotes for podman --env-file /
  # systemd EnvironmentFile= compatibility (Linux quadlets), so bash `source`
  # can't be used here — it would split on whitespace inside the obfs4 line.
  # Parse the keys directly with sed instead, taking EVERY BRIDGEn rather than
  # the first three. The image accepts BRIDGE1..16, and >=3 is what Conflux needs
  # for distinct primary guards -- more is better, not worse. Measured on this
  # stack (isolated, alternated, one tor at a time), 3 bridges bootstrapped in a
  # 141s median against 41s for 7, with a much worse tail. bridges.env is ranked
  # fastest-first and that order is preserved here; slots are renumbered
  # contiguously because the image walks BRIDGE1..16 and a gap in the source file
  # would hide everything after it.
  _bridges_file="${XDG_CONFIG_HOME:-$HOME/.config}/nice-dns/bridges.env"
  ND_INST_BRIDGE_ARGS=( -e "TOR_BRIDGES=${_mode}" )
  while IFS= read -r _bline; do
    [[ -n "$_bline" ]] || continue
    (( _nbridges < 16 )) || break
    _nbridges=$(( _nbridges + 1 ))
    ND_INST_BRIDGE_ARGS+=( -e "BRIDGE${_nbridges}=${_bline}" )
  done < <(sed -n 's/^BRIDGE[0-9][0-9]*=//p' "$_bridges_file" 2>/dev/null)
  if [ "$_mode" = off ]; then
    echo "Bridges off: Tor runs direct (keeping $_nbridges bridge(s) from bridges.env for \`nice-dns bridges on\`)."
    return 0
  fi
  if (( _nbridges < 3 )); then
    echo "bridges.env yielded $_nbridges bridge(s); need at least 3." >&2
    return 1
  fi
  echo "Using $_nbridges obfs4 bridge(s) from bridges.env."
}

# Reverse every piece of nice-dns state installed by the script: the
# LaunchAgent, sudoers rule, privileged helpers, containers/network,
# and the system DNS pin — plus the Podman-era jobs from installs predating
# commit 7538f02, which no version of this script had ever removed. Homebrew
# packages (container, git) and Rosetta are left in place — they may be
# shared with other tools.
#
# nd_install_macos_teardown <reinstall|uninstall>: a reinstall keeps every
# image (the previous generation is the rollback target, ARCH-08); uninstall
# removes them as before, generation tags included.
nd_install_macos_teardown() {
  local mode="${1:-reinstall}" _a _p _legacy_agent c i
  for _a in org.nice-dns.start-container org.nice-dns.bridge-eval; do
    _p="$HOME/Library/LaunchAgents/${_a}.plist"
    launchctl unload "$_p" 2>/dev/null || true
    rm -f "$_p"
  done
  # The debug monitor is set up by hand (mac/org.nice-dns.debug-monitor.plist),
  # so a reinstall leaves it; an uninstall leaves no org.nice-dns.* agent. Its
  # logs stay: they are the evidence it was run for.
  if [ "$mode" = uninstall ]; then
    _p="$HOME/Library/LaunchAgents/org.nice-dns.debug-monitor.plist"
    launchctl unload "$_p" 2>/dev/null || true
    rm -f "$_p"
  fi
  # The Podman-era user agent (installs predating commit 7538f02): it starts
  # a Podman VM that no longer exists.
  _legacy_agent="$HOME/Library/LaunchAgents/org.startpodman.plist"
  launchctl unload "$_legacy_agent" 2>/dev/null || true
  rm -f "$_legacy_agent"

  # The root helpers and sudoers rule (and, on uninstall, the debug monitor's
  # helper; its logs stay: they are the evidence it was run for), and the
  # Podman-era root jobs, which no version of this script had ever removed:
  #   org.nice-dns.free-port53   boots out com.apple.mDNSResponder at every
  #                              boot, leaving the host with no system
  #                              resolver at all;
  #   com.local.mullvad-pfctl-disable-on-connect
  #                              runs `pfctl -d` once a second, forever
  #                              (KeepAlive + StartInterval 1);
  #   com.local.loopbackalias    aliases 127.0.0.53 onto lo0.
  # Observed in the wild on a host installed pre-7538f02: mDNSResponder had
  # been dead across reboots and a gvproxy from the old VM still held :53.
  # Then mDNSResponder is bootstrapped again if free-port53 left it out.
  nd_root_mac teardown "$mode"

  # Stop the old Podman stack if it is still up; gvproxy squats :53 and will
  # fight the new pi-hole for it.
  if command -v podman >/dev/null 2>&1; then
    podman machine stop >/dev/null 2>&1 || true
  fi

  # Container CLI may be absent on a half-installed/fresh host — tolerate.
  local bin="${CONTAINER_BIN:-container}"
  if command -v "$bin" >/dev/null 2>&1; then
    for c in pi-hole unbound tor-haproxy tor-socat; do
      "$bin" stop "$c" >/dev/null 2>&1 || true
      "$bin" rm   "$c" >/dev/null 2>&1 || true
    done
    if [ "$mode" = uninstall ]; then
      # Drop the images too on uninstall, not just the containers. Both the
      # bare and registry-qualified names are removed because the local builds
      # are tagged bare (`-t unbound:<generation>`, re-tagged :latest) while
      # the pulled images carry their full docker.io/... reference.
      for i in pi-hole unbound pi-hole-hardened-base \
               pi-hole:latest unbound:latest pi-hole-hardened-base:latest \
               docker.io/sureserver/tor-haproxy:latest \
               docker.io/sureserver/tor-socat:latest \
               docker.io/sureserver/pi-hole-hardened:latest \
               $(ND_INST_PLATFORM=macos _nd_inst_generation_refs); do
        "$bin" image rm "$i" >/dev/null 2>&1 || true
      done
    fi
    "$bin" network rm dnsnet >/dev/null 2>&1 || true
  fi

  # Host DNS is not touched here: during a reinstall every service keeps its
  # pin (it fails closed until the new stack answers), and uninstall gives
  # back the recorded servers through the root helper (nd_install_macos_uninstall).
}

# _nd_inst_macos_stop_new: the rollback's first step, the new stack goes.
_nd_inst_macos_stop_new() {
  local p c bin="${CONTAINER_BIN:-container}"
  # A build that failed leaves Apple's builder running on the default
  # network, which wedges dnsnet (live 2026-09-28: a failed apk fetch left
  # buildkit up after the rollback). Stopping it does not heal a wedge that
  # already happened: the rollback also restarts the runtime.
  "$bin" builder stop >/dev/null 2>&1 || true
  for p in start-container health health-bridges health-update; do
    launchctl unload "$HOME/Library/LaunchAgents/org.nice-dns.$p.plist" 2>/dev/null || true
  done
  for c in pi-hole unbound tor-haproxy tor-socat; do
    "$bin" stop "$c" >/dev/null 2>&1 || true
    "$bin" rm "$c" >/dev/null 2>&1 || true
  done
  "$bin" network rm dnsnet >/dev/null 2>&1 || true
}

# nd_install_macos_activate: records the owned DNS state, then interrupts,
# builds, activates and pins, rolling back on any failure (see the
# transaction notes).
nd_install_macos_activate() {
  _nd_inst_begin_interruption
  _nd_inst_dns_helper snapshot
  nd_install_hold_controller
  nd_install_macos_teardown reinstall
  nd_install_macos_upgrade_runtime
  nd_install_macos_build_images
  nd_install_macos_activate_images
  nd_install_macos_state_volumes
  nd_install_seed_route
  nd_install_macos_fresh_datapath
  nd_install_macos_run_stack
  _nd_inst_step 3
  nd_install_wait_ready
  _nd_inst_step 4
  # persist.sh installs the controller, runs the installed copy's self-check
  # and only then loads the start-container agent, whose first run pins every
  # network service: that load is the cutover on macOS. The self-check and the
  # pin below re-assert both (idempotent) before the pin is verified. From
  # here a first install's rollback restores rather than discards (restore
  # leaves a service already at its recorded servers alone).
  ND_INST_PINNED=1
  "$ND_INST_TREE/mac/persist.sh" "$ND_INST_VARIANT"
  nd_install_controller_self_check
  _nd_inst_dns_helper post
  nd_install_verify_pin
  _nd_inst_end_interruption
}

# nd_install_macos_uninstall: removes the stack, its agents, helpers, images
# and controller, and gives back every network service's DNS servers recorded
# before nice-dns.
nd_install_macos_uninstall() {
  local ep sd dns_ok=1 helper_ok=1
  ND_INST_TREE="$ND_INST_SRC"
  # Host DNS goes back first, while the stack still answers (BL-043 item 6),
  # with the controller held: a rebuild it started would pin again. A failed
  # restore keeps its record and stops nothing; the exit trap releases the
  # controller.
  _nd_inst_uninstall_hold
  _nd_inst_dns_helper restore || dns_ok=0
  if [ "$dns_ok" = 0 ]; then
    _nd_inst_uninstall_kept
    return 1
  fi
  _nd_inst_uninstall_go
  nd_install_macos_teardown uninstall
  ep="$(_nd_inst_controller_entry)"
  if [ -n "$ep" ] && [ -f "$ep" ]; then bash "$ep" uninstall || true; fi
  # The helper goes last, so every root step above could use it. Left
  # behind it is passwordless root for its owner, so the uninstall fails.
  nd_root_mac remove-helper || helper_ok=0
  # A helper left behind keeps the state and the command too, for the retry.
  if [ "$helper_ok" = 0 ]; then
    _nd_inst_err "nice-dns-helper, a setuid root program, was NOT removed. Run nice-dns uninstall again, or remove it as root: rm -rf /usr/local/libexec/nice-dns-helper /usr/local/libexec/nice-dns"
  fi
  if [ "$dns_ok" = 1 ] && [ "$helper_ok" = 1 ]; then _nd_inst_uninstall_state 1; else _nd_inst_uninstall_state 0; fi
  _nd_inst_uninstall_verdict "$dns_ok" || return 1
  [ "$helper_ok" = 1 ]
}

# nd_install_macos_build_images: the local builds, in the interruption window.
#
# The macOS exception to "build before interrupting": Apple's `container
# build` starts a buildkit container on the default network, and that wedges
# the running stack's dnsnet within seconds (field evidence 2026-09-25). So on
# macOS the builds run only once the stack's containers are stopped; the
# pulls, bridge fetch and source staging stay in preparation.
nd_install_macos_build_images() {
  local gen="$ND_INST_GEN"
  cd "$ND_INST_TREE" || return 1
  # -- Build local images --
  # --dns 1.1.1.1 (release/bootstrap.tsv literal build-dns) because Apple's
  # container builder VM's default DNS forwarding is unreliable when the host
  # network's DNS is censoring or partial; the pi-hole image build does an
  # upstream pihole -g which needs working DNS.
  #
  # No --pull: these builds run while host DNS is pinned to the stopped stack
  # (fail closed), so the builder could not reach a registry through it. The
  # bases were pulled fresh in preparation (nd_install_macos_prepare_images):
  # both Containerfiles build on a floating :latest tag (sureserver/hardened-
  # unbound, pihole/pihole), and without that pull the builder silently reuses
  # whatever base it cached the first time — so a reinstall months later can
  # still produce an image built on a months-old base while reporting success.
  #
  # --no-cache is the other half, and --pull alone is not enough. The builder's
  # layer cache outlives the images themselves: deleting an image and rebuilding
  # still replays cached RUN layers, so their *output* is whatever the first
  # build produced. That matters here because our RUN steps fetch from the
  # network — pihole/Containerfile runs `pihole -g` to download the gravity
  # blocklists and `apk -U upgrade` to apply security updates, and
  # unbound/Containerfile runs post-install.sh. Cached, a reinstall yields an
  # image whose blocklists and package updates are as old as the first install.
  # The cost is a slower install; the alternative is an installer that claims
  # to have built a current image and hasn't.
  #
  # The standard and hardened entrypoints build with the same flags.
  "$CONTAINER_BIN" builder start >/dev/null 2>&1 || true
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    echo "  • Building the hardened base from pihole-hardened/base."
    "$CONTAINER_BIN" build "${ND_INST_MACOS_BUILD_FLAGS[@]}" -t "pi-hole-hardened-base:$gen" pihole-hardened/base || return 1
    _nd_inst_record_image hardened-base "pi-hole-hardened-base:$gen" || return 1
  fi
  "$CONTAINER_BIN" build "${ND_INST_MACOS_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=unbound-base:$gen" \
    -t "unbound:$gen" unbound/ || return 1
  _nd_inst_record_image unbound "unbound:$gen" || return 1
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    # Apple's builder resolves a local base only by its plain name, hence the
    # build arg (see pihole-hardened/Containerfile). With --pull the builder
    # would fetch this local-only base from a registry (fc5e6ec).
    "$CONTAINER_BIN" build "${ND_INST_MACOS_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=pi-hole-hardened-base:$gen" \
      -t "pi-hole:$gen" -f pihole-hardened/Containerfile . || return 1
  else
    "$CONTAINER_BIN" build "${ND_INST_MACOS_BUILD_FLAGS[@]}" --build-arg "BASE_IMAGE=pihole-base:$gen" \
      -t "pi-hole:$gen" pihole/ || return 1
  fi
  _nd_inst_record_image pi-hole "pi-hole:$gen" || return 1

  # The builder isn't needed once images are built: deleted, not only
  # stopped, so its container and disk go too; the next `container build`
  # creates it again (BL-024).
  _nd_inst_mac_builder_delete
}

# _nd_inst_mac_builder_delete: deletes Apple's builder once per install
# (after the builds; the fresh datapath step tries again only when the
# builds never got that far, as in a rollback). A builder that cannot be
# deleted never fails the install: it is stopped, and the install says it
# was left (BL-024).
ND_INST_BUILDER_DELETE_TRIED=0
_nd_inst_mac_builder_delete() {
  [ "$ND_INST_BUILDER_DELETE_TRIED" = 0 ] || return 0
  ND_INST_BUILDER_DELETE_TRIED=1
  "$CONTAINER_BIN" builder delete --force >/dev/null 2>&1 && return 0
  "$CONTAINER_BIN" builder stop >/dev/null 2>&1 || true
  echo "  ! The container builder could not be deleted and was left (stopped); 'container builder delete --force' removes it." >&2
  return 0
}

# nd_install_macos_fresh_datapath: the stack starts on a freshly started
# runtime. The builds (buildkit) and the volume hand-over ran containers on
# the default network, and Apple's runtime cannot carry two vmnet networks at
# once: the dnsnet containers then come up with their vmenet interfaces down
# (live, 2026-09-28 mac upgrade: vmenet3-5 down, the readiness wait ran out
# and the install rolled back). Recreating containers does not heal it; a
# runtime restart does (mac/start-container.sh restart_container_runtime),
# and during an install no agent is loaded to do it.
nd_install_macos_fresh_datapath() {
  local tries=0
  _nd_inst_mac_builder_delete
  _nd_inst_mac_runtime_stop "the stack would start on the old datapath" || return 1
  sleep 8
  # _nd_inst_mac_runtime answers the start's first-run prompts, as in
  # nd_install_macos_host_prereqs; the agent's copy runs after an install,
  # when there is nothing left to answer.
  _nd_inst_mac_runtime start >/dev/null || { _nd_inst_err "the container runtime did not start again"; return 1; }
  until _nd_inst_mac_runtime status >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -lt 10 ] || { _nd_inst_err "the container runtime is not up after its restart"; return 1; }
    sleep 4
  done
  echo "  • Container runtime restarted, so the stack starts on a fresh network datapath."
}

# nd_install_macos_activate_images: points :latest at this generation.
nd_install_macos_activate_images() {
  local gen="$ND_INST_GEN" name
  for name in unbound pi-hole; do
    "$CONTAINER_BIN" image tag "$name:$gen" "$name:latest" || return 1
  done
  "$CONTAINER_BIN" image tag "tor-${ND_INST_VARIANT}:$gen" "docker.io/sureserver/tor-${ND_INST_VARIANT}:latest" || return 1
  if [ "$ND_INST_PIHOLE" = hardened ]; then
    "$CONTAINER_BIN" image tag "pi-hole-hardened-base:$gen" pi-hole-hardened-base:latest || return 1
  fi
}

# nd_install_macos_run_stack: the network and containers, in IP-allocation order.
nd_install_macos_run_stack() {
  # -- Create network and start containers in IP-allocation order --
  "$CONTAINER_BIN" network create --subnet 172.31.240.248/29 dnsnet >/dev/null

  # Pi-hole: keep these arguments identical to start_or_create_stack in
  # mac/start-container.sh, which recreates it (integration/deployment-security
  # checks they agree). The secret directory is mounted read-only; the
  # capability set is the one both images were proven to need (Task 2.1,
  # pi-hole-standard.conf says why each is there).
  local PIHOLE_SECRET_DIR TOR_STATE_DIR
  PIHOLE_SECRET_DIR="$(nd_install_pihole_secret_dir)"
  TOR_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/nice-dns/tor-${ND_INST_VARIANT}"
  "$CONTAINER_BIN" run -d --name pi-hole --network dnsnet \
    -c 1 -m 256M \
    -v "${PIHOLE_SECRET_DIR}:/run/secrets:ro" \
    -v nice-dns-pihole-lists:/var/lib/nice-dns-pihole \
    -e WEBPASSWORD_FILE=pihole_webpassword \
    --cap-drop ALL \
    --cap-add CAP_CHOWN --cap-add CAP_DAC_OVERRIDE --cap-add CAP_FOWNER --cap-add CAP_KILL \
    --cap-add CAP_NET_BIND_SERVICE --cap-add CAP_SETFCAP --cap-add CAP_SETGID --cap-add CAP_SETPCAP \
    --cap-add CAP_SETUID \
    -e TZ=Europe/London \
    -e DNS1=172.31.240.251#5335 \
    -e FTLCONF_dns_upstreams=172.31.240.251#5335 \
    -e DISABLE_GITHUB_UPDATES=true \
    pi-hole:latest >/dev/null

  # Sub-plan 5 Task 1.4 (fix A): a controller from an earlier install demotes
  # a persisted onion route before Unbound starts (never blocks the install).
  if [ -f "$HOME/Library/Application Support/nice-dns-health/route-start" ]; then
    /bin/sh "$HOME/Library/Application Support/nice-dns-health/route-start" >/dev/null 2>&1 || true
  fi
  "$CONTAINER_BIN" run -d --name unbound --network dnsnet \
    -c 1 -m 256M \
    -v nice-dns-unbound-anchor:/var/lib/unbound \
    -v "$(_nd_inst_route_dir):/etc/unbound/route:ro" \
    unbound:latest >/dev/null

  "$CONTAINER_BIN" run -d --name "tor-${ND_INST_VARIANT}" --network dnsnet \
    -c 1 -m 512M \
    -v "${TOR_STATE_DIR}:/app/data" \
    "${ND_INST_BRIDGE_ARGS[@]}" \
    "docker.io/sureserver/tor-${ND_INST_VARIANT}:latest" >/dev/null
}
