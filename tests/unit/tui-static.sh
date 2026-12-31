# shellcheck shell=bash
# Group unit/tui-static (terminal UI plan, Task 1.4; ARCH-05).
#
# Builds nice-dns-tui as release.yml does, for both processors of a Linux
# host: one static program that needs no library of the machine it lands on.
# The arm64 build runs under qemu-aarch64.

ts_build() {
  # ts_build <target>: the release build, linked statically. --target keeps the
  # flag away from the build scripts and macros, which run here.
  CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc RUSTFLAGS='-C target-feature=+crt-static' \
    cargo build --release --locked --manifest-path "$NICE_DNS_ROOT/gui/Cargo.toml" -p nice-dns-tui --target "$1" >"$CASE_DIR/build.log" 2>&1 ||
    { tail -20 "$CASE_DIR/build.log" >&2; return 1; }
}

ts_check() {
  # ts_check <target> [runner]
  local bin="$NICE_DNS_ROOT/gui/target/$1/release/nice-dns-tui" want
  shift
  want="nice-dns-tui $(sed -n 's/^version = "\(.*\)"$/\1/p' "$NICE_DNS_ROOT/gui/tui/Cargo.toml" | head -1)"
  assert_match 'static-pie linked' "$(file -b "$bin")" "it needs no library and no loader"
  assert_eq "$want" "$("$@" "$bin" --version)" "it runs and names its version"
}

t_amd64_is_one_static_program() {
  ts_build x86_64-unknown-linux-gnu || return 1
  ts_check x86_64-unknown-linux-gnu
}

t_arm64_is_one_static_program() {
  ts_build aarch64-unknown-linux-gnu || return 1
  ts_check aarch64-unknown-linux-gnu qemu-aarch64
}
