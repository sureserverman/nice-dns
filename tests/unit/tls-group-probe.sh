# shellcheck shell=bash
# Group unit/tls-group-probe. Offline only: openssl s_client transcripts and
# a PATH stub for podman / Apple container. No handshake, no network.
#
# The stub records the exec the probe would run and replies with a saved
# transcript. Routes and SNIs are the ones in routes/providers.tsv.

TG_SCRIPT="$NICE_DNS_ROOT/scripts/probe-tls-groups.sh"
TG_TAB="$(printf '\t')"
TG_REAL_PATH="$PATH"

# tg_parse <transcript>: --parse. Sets TG_RC and TG_OUT (stdout only).
tg_parse() {
  TG_OUT="$(printf '%s\n' "$1" | bash "$TG_SCRIPT" --parse 2>"$CASE_DIR/parse.err")"
  TG_RC=$?
}

tg_runtime() {
  mkdir -p "$1"
  cat >"$1/runtime" <<'STUB'
#!/bin/sh
log="${TG_FAKE_LOG:?TG_FAKE_LOG unset}"
dir="${TG_FAKE_DIR:?TG_FAKE_DIR unset}"
{
  printf '%s' "$(basename "$0")"
  for a in "$@"; do printf ' %s' "$a"; done
  printf '\n'
} >>"$log"
if [ "${1:-}" != exec ]; then
  echo "stub: expected exec, got ${1:-nothing}" >&2
  exit 2
fi
shift
if [ "${1:-}" = --user ]; then
  shift
  if [ "${1:-}" != unbound ]; then echo "stub: expected --user unbound" >&2; exit 2; fi
  shift
fi
if [ "${1:-}" != unbound ]; then
  echo "stub: expected container unbound, got ${1:-nothing}" >&2
  exit 2
fi
shift
connect="" prev=""
for a in "$@"; do
  if [ "$prev" = -connect ]; then connect="$a"; fi
  prev="$a"
done
port="${connect##*:}"
f="$dir/transcript/$port"
if [ ! -f "$f" ]; then
  echo "connect: Connection refused" >&2
  exit 1
fi
if [ "$(head -n 1 "$f")" = HANG ]; then
  sleep "${TG_FAKE_HANG:-30}"
  exit 1
fi
cat "$f" >&2
rc=0
if [ -f "$f.rc" ]; then rc="$(cat "$f.rc")"; fi
exit "$rc"
STUB
  chmod 755 "$1/runtime"
  ln -s runtime "$1/podman"
  ln -s runtime "$1/container"
}

# tg_setup <linux|macos>: a private runtime stub and an empty call log.
tg_setup() {
  TG_PLAT="$1"
  TG_FAKE="$CASE_DIR/fake"
  TG_LOG="$TG_FAKE/calls.log"
  TG_BIN="$CASE_DIR/bin"
  rm -rf "$TG_FAKE" "$TG_BIN"
  mkdir -p "$TG_FAKE/transcript"
  tg_runtime "$TG_BIN"
  : >"$TG_LOG"
  export TG_FAKE_LOG="$TG_LOG" TG_FAKE_DIR="$TG_FAKE" ND_PLATFORM="$TG_PLAT"
  unset ND_ROUTES_FILE ND_UNBOUND_CONTAINER NICE_DNS_TLS_GROUP_DEADLINE CONTAINER_BIN TG_FAKE_HANG
  if [ "$TG_PLAT" = macos ]; then CONTAINER_BIN="$TG_BIN/container"; export CONTAINER_BIN; fi
}

tg_hybrid() {
  printf '%s\n' \
    'Protocol version: TLSv1.3' \
    'Ciphersuite: TLS_AES_256_GCM_SHA384' \
    'Supported groups: X25519MLKEM768:X25519:secp256r1' \
    'Negotiated TLS1.3 group: X25519MLKEM768' \
    'Verification: OK' >"$TG_FAKE/transcript/$1"
}

tg_all_hybrid() {
  local p
  for p in 18531 18532 18533 853; do tg_hybrid "$p"; done
}

# tg_run: the real probe against the stub. Sets TG_RC, TG_OUT, TG_ERR.
tg_run() {
  PATH="$TG_BIN:$TG_REAL_PATH" bash "$TG_SCRIPT" >"$CASE_DIR/probe.out" 2>"$CASE_DIR/probe.err"
  TG_RC=$?
  TG_OUT="$(cat "$CASE_DIR/probe.out")"
  TG_ERR="$(cat "$CASE_DIR/probe.err")"
}

tg_exec_line() {
  # linux podman, or Apple container, then the openssl argv for one route.
  local bin="$1" addr="$2" port="$3" sni="$4"
  printf '%s exec --user unbound unbound openssl s_client -connect %s:%s -servername %s -tls1_3 -brief\n' \
    "$bin" "$addr" "$port" "$sni"
}

tg_ok_report() {
  printf 'schema\tnice-dns-tls-groups/1\n'
  printf 'route\tcloudflare-onion\ttor.cloudflare-dns.com\tX25519MLKEM768\tok\n'
  printf 'route\tcloudflare-exit\tone.one.one.one\tX25519MLKEM768\tok\n'
  printf 'route\tquad9-exit\tdns.quad9.net\tX25519MLKEM768\tok\n'
  printf 'route\tcloudflare-legacy\ttor.cloudflare-dns.com\tX25519MLKEM768\tok\n'
}

# ── parsing (openssl s_client text only) ────────────────────────────────────

t_hybrid_negotiated_line_is_ok() {
  tg_parse 'Protocol version: TLSv1.3
Supported groups: X25519MLKEM768:X25519:secp256r1
Negotiated TLS1.3 group: X25519MLKEM768
Verification: OK'
  assert_rc 0 "$TG_RC" "a hybrid group is success"
  assert_eq "X25519MLKEM768${TG_TAB}ok" "$TG_OUT" "the negotiated group, not the offered list"
}

t_classical_negotiated_line_is_a_warning() {
  tg_parse 'Negotiated TLS1.3 group: X25519'
  assert_rc 0 "$TG_RC" "a classical group is not a failure"
  assert_eq "X25519${TG_TAB}warn" "$TG_OUT"
}

t_openssl_35_peer_temp_key_x25519_is_a_warning() {
  # apps/lib/s_cb.c ssl_print_tmp_key, OpenSSL 3.5.10: a classical group is
  # "Peer Temp Key", and the Negotiated line is not printed.
  tg_parse 'Protocol version: TLSv1.3
Ciphersuite: TLS_AES_128_GCM_SHA256
Peer Temp Key: X25519, 253 bits
Verification: OK'
  assert_rc 0 "$TG_RC" "classical X25519 still counts as reached"
  assert_eq "X25519${TG_TAB}warn" "$TG_OUT"
}

t_server_temp_key_and_ecdh_curve_are_warnings() {
  tg_parse 'Server Temp Key: X25519, 253 bits'
  assert_rc 0 "$TG_RC"
  assert_eq "X25519${TG_TAB}warn" "$TG_OUT" "the older Server Temp Key label"
  tg_parse 'Peer Temp Key: ECDH, secp256r1, 256 bits'
  assert_rc 0 "$TG_RC"
  assert_eq "secp256r1${TG_TAB}warn" "$TG_OUT" "the curve, not the ECDH word"
}

t_other_hybrid_names_are_ok() {
  tg_parse 'Negotiated TLS1.3 group: SecP384r1MLKEM1024'
  assert_rc 0 "$TG_RC"
  assert_eq "SecP384r1MLKEM1024${TG_TAB}ok" "$TG_OUT"
  tg_parse 'Peer Temp Key: X25519Kyber768Draft00'
  assert_rc 0 "$TG_RC"
  assert_eq "X25519Kyber768Draft00${TG_TAB}ok" "$TG_OUT" "a Kyber hybrid is still hybrid"
}

t_negotiated_line_wins_and_a_null_line_does_not() {
  tg_parse 'Peer Temp Key: X25519, 253 bits
Negotiated TLS1.3 group: X25519MLKEM768'
  assert_eq "X25519MLKEM768${TG_TAB}ok" "$TG_OUT" "the Negotiated line is the group"
  tg_parse 'Negotiated TLS1.3 group: (null)
Peer Temp Key: X25519, 253 bits'
  assert_rc 0 "$TG_RC"
  assert_eq "X25519${TG_TAB}warn" "$TG_OUT" "an unusable Negotiated line falls through"
}

t_no_group_is_not_a_result() {
  local rc
  tg_parse 'connect: Connection refused'
  assert_rc 1 "$TG_RC" "a refused connect has no group"
  assert_eq "" "$TG_OUT" "no group line on stdout"
  assert_match 'no negotiated TLS 1.3 group' "$(cat "$CASE_DIR/parse.err")"
  tg_parse 'Supported groups: X25519MLKEM768:X25519:secp256r1'
  assert_rc 1 "$TG_RC" "the offer list is not a negotiation"
  tg_parse 'Peer Temp Key: RSA, 2048 bits'
  assert_rc 1 "$TG_RC" "an RSA temp key is not a TLS 1.3 group"
  bash "$TG_SCRIPT" --parse --extra >/dev/null 2>&1
  rc=$?
  assert_rc 2 "$rc" "--parse takes no arguments"
  bash "$TG_SCRIPT" --bogus >/dev/null 2>&1
  rc=$?
  assert_rc 2 "$rc" "an unknown flag is refused"
}

# ── the probe command, against a runtime stub ───────────────────────────────

t_linux_probe_uses_the_route_table_on_pod_loopback() {
  local want
  tg_setup linux
  tg_all_hybrid
  tg_run
  assert_rc 0 "$TG_RC" "every route answered: $TG_ERR"
  assert_eq "$(tg_ok_report)" "$TG_OUT" "route, SNI and group in table order"
  want="$(tg_exec_line podman 127.0.0.1 18531 tor.cloudflare-dns.com)"
  want="$want
$(tg_exec_line podman 127.0.0.1 18532 one.one.one.one)"
  want="$want
$(tg_exec_line podman 127.0.0.1 18533 dns.quad9.net)"
  want="$want
$(tg_exec_line podman 127.0.0.1 853 tor.cloudflare-dns.com)"
  assert_eq "$want" "$(cat "$TG_LOG")" "podman exec inside unbound, SNI from providers.tsv"
  assert_not_match 'unbound variable' "$TG_ERR" "cleanup does not trip set -u"
}

t_macos_probe_uses_the_proxy_address() {
  local want
  tg_setup macos
  tg_all_hybrid
  tg_run
  assert_rc 0 "$TG_RC" "every route answered: $TG_ERR"
  assert_eq "$(tg_ok_report)" "$TG_OUT"
  want="$(tg_exec_line container 172.31.240.252 18531 tor.cloudflare-dns.com)"
  want="$want
$(tg_exec_line container 172.31.240.252 18532 one.one.one.one)"
  want="$want
$(tg_exec_line container 172.31.240.252 18533 dns.quad9.net)"
  want="$want
$(tg_exec_line container 172.31.240.252 853 tor.cloudflare-dns.com)"
  assert_eq "$want" "$(cat "$TG_LOG")" "container exec, proxy address from the macOS adapter"
}

t_a_classical_group_warns_and_still_exits_zero() {
  tg_setup linux
  tg_all_hybrid
  printf '%s\n' 'Protocol version: TLSv1.3' 'Peer Temp Key: X25519, 253 bits' \
    >"$TG_FAKE/transcript/18533"
  tg_run
  assert_rc 0 "$TG_RC" "X25519 on quad9-exit is a warning: $TG_ERR"
  assert_match 'route	quad9-exit	dns\.quad9\.net	X25519	warn' "$TG_OUT" "the row records the classical group"
  assert_match 'warning: quad9-exit \(dns\.quad9\.net\) negotiated classical group X25519' "$TG_ERR"
  assert_match 'route	cloudflare-onion	tor\.cloudflare-dns\.com	X25519MLKEM768	ok' "$TG_OUT"
}

t_an_unreachable_route_exits_nonzero() {
  tg_setup linux
  tg_hybrid 18531
  tg_hybrid 18532
  tg_hybrid 853
  tg_run
  assert_rc 1 "$TG_RC" "quad9-exit had no transcript: $TG_OUT"
  assert_match 'route	quad9-exit	dns\.quad9\.net	-	unreachable' "$TG_OUT"
  assert_match 'quad9-exit \(dns\.quad9\.net\) unreachable at 127\.0\.0\.1:18533: connect: Connection refused' "$TG_ERR"
  assert_match 'route	cloudflare-legacy	tor\.cloudflare-dns\.com	X25519MLKEM768	ok' "$TG_OUT" "a later route is still reported"
}

t_a_deadline_is_unreachable() {
  tg_setup linux
  printf 'schema\tnice-dns-routes/1\nquad9-exit\t18533\tdns.quad9.net\tquad9\tidentity\n' \
    >"$CASE_DIR/routes.tsv"
  ND_ROUTES_FILE="$CASE_DIR/routes.tsv"
  NICE_DNS_TLS_GROUP_DEADLINE=1
  TG_FAKE_HANG=5
  export ND_ROUTES_FILE NICE_DNS_TLS_GROUP_DEADLINE TG_FAKE_HANG
  printf 'HANG\n' >"$TG_FAKE/transcript/18533"
  tg_run
  assert_rc 1 "$TG_RC" "a handshake that does not finish is unreachable"
  assert_eq "$(printf 'schema\tnice-dns-tls-groups/1\nroute\tquad9-exit\tdns.quad9.net\t-\tunreachable\n')" "$TG_OUT"
  assert_match 'deadline: no TLS handshake within 1s' "$TG_ERR"
}

t_a_missing_runtime_cli_is_unreachable() {
  local b t p err
  # A private PATH with no podman and no container CLI, so a host that has
  # either installed cannot turn this into a real exec.
  b="$CASE_DIR/noruntime"
  mkdir -p "$b"
  for t in awk cat cut dirname grep head id mktemp rm; do
    p="$(command -v "$t")" && ln -s "$p" "$b/$t"
  done
  # An assignment to PATH is used to find the command itself, so bash has to
  # be named by its path. It is not put on the script's PATH.
  TG_OUT="$(ND_PLATFORM=linux PATH="$b" "$(command -v bash)" "$TG_SCRIPT" 2>"$CASE_DIR/probe.err")"
  TG_RC=$?
  err="$(cat "$CASE_DIR/probe.err")"
  assert_rc 1 "$TG_RC" "no runtime CLI means the routes cannot be reached"
  assert_match 'route	quad9-exit	dns\.quad9\.net	-	unreachable' "$TG_OUT" "quad9 is still named from the route table"
  assert_match 'container runtime CLI is not installed' "$err"
  assert_not_match 'command not found' "$err" "the miss is reported as unreachable, not a shell error"
}

t_a_bad_route_table_is_refused_without_exec() {
  tg_setup linux
  printf 'not a route table\n' >"$CASE_DIR/bad.tsv"
  ND_ROUTES_FILE="$CASE_DIR/bad.tsv" PATH="$TG_BIN:$TG_REAL_PATH" bash "$TG_SCRIPT" >"$CASE_DIR/probe.out" 2>"$CASE_DIR/probe.err"
  assert_rc 2 "$?" "a bad table is exit 2"
  assert_eq "" "$(cat "$TG_LOG")" "podman is not asked"
}
