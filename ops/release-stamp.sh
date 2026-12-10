#!/bin/bash
# Keeps a release build dir to one Elixir/OTP pair (re-review L-d).
#
# ops/build-elixir.sh stamps its install with `<tag> <commit> <OTP release>`
# (.ncc-built). `check` removes BUILD_DIR unless it carries that same stamp:
# a new Elixir, or an OTP-only bump, would otherwise leave beams an older
# compiler built in it, which Mix does not recompile on an OTP change.
# `record` writes the stamp into BUILD_DIR after a release built there.
#
# Usage: release-stamp.sh check|record ELIXIR_PREFIX BUILD_DIR
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 check|record ELIXIR_PREFIX BUILD_DIR" >&2
  exit 2
fi
action=$1 prefix=$2 build=$3

stamp=$(cat "$prefix/.ncc-built") || { echo "no Elixir stamp in $prefix" >&2; exit 1; }

case $action in
  check)
    if [[ -e $build && $(cat "$build/.ncc-built" 2>/dev/null || true) != "$stamp" ]]; then
      echo "toolchain is now $stamp: removing $build"
      rm -rf "$build"
    fi
    ;;
  record)
    mkdir -p "$build"
    printf '%s\n' "$stamp" > "$build/.ncc-built"
    ;;
  *)
    echo "unknown action: $action" >&2
    exit 2
    ;;
esac
