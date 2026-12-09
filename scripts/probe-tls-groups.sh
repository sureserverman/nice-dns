#!/usr/bin/env bash
# shellcheck shell=bash
# probe-tls-groups — record the TLS 1.3 key-exchange group each DoT route
# negotiates. Manual observation, not part of the minute health check.
#
# OpenSSL 3.5 (the hardened Unbound image) offers the hybrid group
# X25519MLKEM768 by default. This runs that OpenSSL's s_client inside the
# Unbound container, because the proxy images have no TLS client, against
# every listener in routes/providers.tsv. The connect address is the one the
# health adapters use: 127.0.0.1 in the pod on Linux, the proxy container
# address on macOS (nd_platform_route_addr). The SNI is the route's tls_name.
# Nothing here is an upstream host of our own.
#
# OpenSSL 3.5.10 (apps/lib/s_cb.c ssl_print_tmp_key) prints
# "Negotiated TLS1.3 group: NAME" when the handshake has no classical temp
# key (the hybrid groups) and "Peer Temp Key: X25519, 253 bits" for classical
# X25519. Both are accepted. A classical group is a warning. The process
# exits non-zero only when a route cannot be reached, or the invocation is
# wrong.
#
#   ./scripts/probe-tls-groups.sh
#   ./scripts/probe-tls-groups.sh --parse   # s_client transcript on stdin
#
# Bash 3.2 (macOS /bin/bash). Output is tab-separated data, never sourced.

set -u

# nd_tls_group_awk: s_client transcript on stdin. Prints "group<TAB>ok|warn"
# or exits 1 when no TLS 1.3 group was negotiated. ok is a hybrid (ML-KEM or
# Kyber in the name); anything else that was actually negotiated is warn.
nd_tls_group_awk() {
  awk '
    BEGIN { neg = ""; temp = "" }
    {
      sub(/\r$/, "")
      sub(/[ \t]+$/, "")
      if ($0 ~ /^Negotiated TLS1\.3 group: [A-Za-z0-9_-]+$/) { neg = $NF; next }
      if (neg != "") next
      if ($0 ~ /^(Peer|Server) Temp Key: /) {
        line = $0
        sub(/^(Peer|Server) Temp Key: /, "", line)
        if (line ~ /^ECDH, [A-Za-z0-9_-]+, [0-9]+ bits$/) {
          split(line, p, ", ")
          if (p[2] ~ /^[A-Za-z0-9_-]+$/) temp = p[2]
        } else if (line ~ /^[A-Za-z0-9_-]+, [0-9]+ bits$/) {
          split(line, p, ", ")
          if (p[1] != "RSA" && p[1] != "DH" && p[1] ~ /^[A-Za-z0-9_-]+$/) temp = p[1]
        } else if (line ~ /^[A-Za-z0-9_-]+$/) {
          temp = line
        }
      }
    }
    END {
      g = neg
      if (g == "") g = temp
      if (g == "") exit 1
      st = "warn"
      if (toupper(g) ~ /MLKEM|KYBER/) st = "ok"
      printf "%s\t%s\n", g, st
    }
  '
}

# nd_tls_groups_parse: --parse. 0 with a group line, 1 when none was negotiated.
nd_tls_groups_parse() {
  local out rc=0
  out="$(nd_tls_group_awk)" || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
    printf 'probe-tls-groups: no negotiated TLS 1.3 group\n' >&2
    return 1
  fi
  printf '%s\n' "$out"
}

nd_tls_groups_usage() {
  cat <<'EOF'
Usage: probe-tls-groups.sh [--parse]
  Record the TLS 1.3 key-exchange group each DoT route negotiates.
  Runs openssl s_client -tls1_3 -brief inside the Unbound container
  against each listener in routes/providers.tsv.

  --parse   read an s_client transcript on stdin and print
            group<TAB>ok|warn. No network. Exit 1 when no group
            was negotiated.

Exit 0 when every route was reached. A classical group (X25519) is a
warning on stderr and does not fail the run. Exit 1 when a route could
not be reached. Exit 2 on a bad invocation or an unreadable route table.

NICE_DNS_TLS_GROUP_DEADLINE  seconds to wait for one handshake (default 30).
EOF
}

# nd_tls_first <err> <out>: the first useful line of a failed handshake.
nd_tls_first() {
  { nd_platform_stderr "$1"; cat "$2" 2>/dev/null; } | awk '
    /^$/ { next }
    { gsub(/\t/, " "); gsub(/[[:cntrl:]]/, " "); print; exit }
  ' | cut -c 1-160
}

nd_tls_groups_probe() {
  local root rows addr dl tmp id port sni errf outf parsed group status rc why fail tab runtime
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
  # shellcheck source=lib/health.sh
  . "$root/lib/health.sh" || {
    printf 'probe-tls-groups: cannot load %s\n' "$root/lib/health.sh" >&2
    return 2
  }
  dl="${NICE_DNS_TLS_GROUP_DEADLINE:-30}"
  case "$dl" in
    ''|*[!0-9]*|0)
      printf 'probe-tls-groups: NICE_DNS_TLS_GROUP_DEADLINE must be a positive integer\n' >&2
      return 2 ;;
  esac
  rows="$(nd_health_routes)" || return 2
  addr="$(nd_platform_route_addr)"
  case "$addr" in
    *.*.*.*) ;;
    *) printf 'probe-tls-groups: platform route address is not usable: %s\n' "$addr" >&2; return 2 ;;
  esac
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/nice-dns-tls-groups.XXXXXX")" || return 2
  # tmp is local, so the EXIT trap keeps its own copy. ${nd_tls_tmp:-} stays
  # safe under set -u after this function returns.
  nd_tls_tmp="$tmp"
  trap 'rm -rf "${nd_tls_tmp:-}"' EXIT
  tab="$(printf '\t')"
  fail=0
  runtime=1
  nd_platform_runtime_bin >/dev/null 2>&1 || runtime=0
  printf 'schema\tnice-dns-tls-groups/1\n'
  while IFS="$tab" read -r id port sni _ _; do
    [ -n "${id:-}" ] || continue
    if [ "$runtime" -eq 0 ]; then
      printf 'route\t%s\t%s\t-\tunreachable\n' "$id" "$sni"
      printf 'probe-tls-groups: %s (%s) unreachable at %s:%s: container runtime CLI is not installed\n' \
        "$id" "$sni" "$addr" "$port" >&2
      fail=1
      continue
    fi
    errf="$tmp/$id.err"
    outf="$tmp/$id.out"
    nd_bounded "$dl" "$outf" "$errf" \
      nd_platform_unbound_exec \
      openssl s_client -connect "$addr:$port" -servername "$sni" -tls1_3 -brief
    rc=$?
    parsed="$(cat "$errf" "$outf" 2>/dev/null | nd_tls_group_awk)" || parsed=""
    # A parsed group means the handshake finished, even when s_client's own
    # exit is non-zero (verification noise) or the deadline landed afterwards.
    case "$parsed" in
      *"$tab"ok|*"$tab"warn)
        group="${parsed%%"$tab"*}"
        status="${parsed#*"$tab"}"
        printf 'route\t%s\t%s\t%s\t%s\n' "$id" "$sni" "$group" "$status"
        if [ "$status" = warn ]; then
          printf 'probe-tls-groups: warning: %s (%s) negotiated classical group %s\n' \
            "$id" "$sni" "$group" >&2
        fi
        continue ;;
    esac
    if [ "$rc" -eq 124 ]; then
      why="deadline: no TLS handshake within ${dl}s"
    else
      why="$(nd_tls_first "$errf" "$outf")"
      [ -n "$why" ] || why="openssl exited $rc with no negotiated group"
    fi
    printf 'route\t%s\t%s\t-\tunreachable\n' "$id" "$sni"
    printf 'probe-tls-groups: %s (%s) unreachable at %s:%s: %s\n' \
      "$id" "$sni" "$addr" "$port" "$why" >&2
    fail=1
  done <<EOF
$rows
EOF
  return "$fail"
}

nd_tls_groups_main() {
  case "${1:-}" in
    -h|--help) nd_tls_groups_usage; return 0 ;;
    --parse)
      shift
      if [ $# -ne 0 ]; then nd_tls_groups_usage >&2; return 2; fi
      nd_tls_groups_parse
      return ;;
    '') ;;
    *) nd_tls_groups_usage >&2; return 2 ;;
  esac
  nd_tls_groups_probe
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nd_tls_groups_main "$@"
fi
