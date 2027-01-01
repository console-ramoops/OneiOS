#!/bin/bash
# Offline regression of --ld's libdispatch discovery and configure/loader flags. No downloads or builds.
# Run with bash scripts/setup/test-ios-toolchain.sh [SCRIPT]; retain fixtures under out/tests/ios-toolchain.*.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
mkdir -p "$ROOT/out/tests"
T=$(mktemp -d "$ROOT/out/tests/ios-toolchain.XXXXXX")
trap 'printf "ios-toolchain fixtures retained: %s\n" "$T"' EXIT

# Exercise the real build function with a synthetic prefix and mocked host paths.
. <(sed -n '/^build_ld() {/,/^}/p' "${1:-$HERE/ios-toolchain.sh}")

expect_line() {
  if ! grep -qxF -- "$2" "$1"; then
    echo "FAIL: expected '$2' in $1; got:" >&2
    cat "$1" >&2
    exit 1
  fi
}

run_case() (
  local name=$1 headers=$2 layout=$3 cache=$4 cache_status=$5 expected_status=$6
  ROOT=$T/$name
  PREFIX=$ROOT/out/ios-toolchain
  export CASE_DIR=$ROOT
  JOBS=2
  mkdir -p "$ROOT/kernel" "$PREFIX/lib" "$PREFIX/src/cctools-port/cctools" "$PREFIX/cctools/bin"
  touch "$PREFIX/lib/libtapi.so"
  cat > "$ROOT/kernel/pins.sh" <<'EOF'
PINS_TOOLCHAIN='cctools-port unused unused unused'
pin_rows() { printf '%s\n' "$1"; }
pin_fetch() { :; }
EOF
  mkdir -p "$ROOT/host$headers/dispatch" "$ROOT/host$headers/Block"
  touch "$ROOT/host$headers/dispatch/dispatch.h" "$ROOT/host$headers/Block/Block.h"
  local expected_lib= expected_cpp= expected_ld=
  case "$layout" in
    linux|flat)
      expected_lib=$headers
      [ "$layout" != linux ] || expected_lib=$headers/linux
      mkdir -p "$ROOT/host$expected_lib"
      touch "$ROOT/host$expected_lib/libdispatch.so" ;;
    system|missing) ;;
    *) echo "unknown fixture layout: $layout" >&2; exit 1 ;;
  esac
  case "$cache" in
    valid)
      expected_lib=/usr/lib/cached-swift
      mkdir -p "$ROOT/host$expected_lib"
      touch "$ROOT/host$expected_lib/libdispatch.so"
      cache="libdispatch.so (libc6) => $expected_lib/libdispatch.so" ;;
    stale) cache='libdispatch.so (libc6) => /usr/lib/stale-swift/libdispatch.so' ;;
    empty) cache= ;;
    *) echo "unknown fixture cache: $cache" >&2; exit 1 ;;
  esac
  printf '#!%s\n' "$BASH" > "$PREFIX/src/cctools-port/cctools/configure"
  cat >> "$PREFIX/src/cctools-port/cctools/configure" <<'EOF'
set -eu
printf '%s\n' "$CPPFLAGS" > "$CASE_DIR/cppflags"
printf '%s\n' "$LDFLAGS" > "$CASE_DIR/ldflags"
printf '%s\n' "$@" > "$CASE_DIR/configure.args"
EOF
  printf '#!%s\n' "$BASH" > "$PREFIX/cctools/bin/ld"
  cat >> "$PREFIX/cctools/bin/ld" <<'EOF'
echo 'ld64-956.6 with TAPI support'
EOF
  chmod +x "$PREFIX/src/cctools-port/cctools/configure" "$PREFIX/cctools/bin/ld"

  uname() { echo Linux; }
  ldconfig() {
    printf '%s\n' "$cache"
    return "$cache_status"
  }
  make() { printf '%s\n' "$*" >> "$CASE_DIR/make.args"; }
  patchelf() {
    case "$1" in
      --print-rpath) ;;
      --set-rpath) printf '%s\n' "$2" > "$CASE_DIR/rpath" ;;
      *) return 1 ;;
    esac
  }
  function [ {
    local args=("$@") i
    for i in "${!args[@]}"; do
      [[ ${args[$i]} != /usr/* ]] || args[$i]=$ROOT/host${args[$i]}
    done
    builtin [ "${args[@]}"
  }

  # A child shell preserves errexit inside build_ld, including its configure/make chain.
  local status=0
  (set -e; build_ld) > "$ROOT/build.log" 2>&1 &
  local job=$!
  wait "$job" || status=$?
  if [ "$status" != "$expected_status" ]; then
    cat "$ROOT/build.log" >&2
    echo "FAIL $name: exit $status, expected $expected_status" >&2
    exit 1
  fi
  if [ "$expected_status" != 0 ]; then
    grep -qF "libdispatch headers in $headers but no libdispatch.so" "$ROOT/build.log"
    [ ! -e "$ROOT/configure.args" ]
    echo "ok $name: missing library rejected before configure"
    exit 0
  fi
  [ -z "$expected_lib" ] || expected_cpp="-I$headers -I$headers/Block"
  expected_ld="-Wl,-rpath,$PREFIX/lib${expected_lib:+ -L$expected_lib -Wl,-rpath,$expected_lib}"
  expect_line "$ROOT/cppflags" "$expected_cpp"
  expect_line "$ROOT/ldflags" "$expected_ld"
  expect_line "$ROOT/configure.args" "--with-libtapi=$PREFIX"
  expect_line "$ROOT/make.args" '-j2'
  expect_line "$ROOT/make.args" install
  expect_line "$ROOT/rpath" '$ORIGIN/../../lib'"${expected_lib:+:$expected_lib}"
  echo "ok $name: configure and installed runtime paths"
)

run_case runner-share /usr/share/swift/usr/lib/swift linux empty 0 0
run_case runner-local /usr/local/swift/usr/lib/swift linux empty 0 0
run_case cached /usr/lib/swift linux valid 0 0
run_case stale-cache /usr/share/swift/usr/lib/swift linux stale 0 0
run_case failed-ldconfig /usr/local/swift/usr/lib/swift linux empty 1 0
run_case flat /usr/lib/swift/usr/lib/swift flat empty 0 0
run_case system /usr/include system empty 1 0
run_case missing-library /usr/share/swift/usr/lib/swift missing empty 0 1
echo 'ios-toolchain: all libdispatch mock checks passed'
