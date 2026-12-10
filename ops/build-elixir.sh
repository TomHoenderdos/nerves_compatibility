#!/bin/bash
# Compiles Elixir from source, at a pinned commit, on the OTP that runs this
# script, and installs it under PREFIX. A prebuilt Elixir (the builds.hex.pm
# zip, which setup-beam and the hexpm/elixir images install) carries modules
# an older compiler built: the zip of v1.20.5-otp-28 was compiled by OTP
# 28.0's compiler 9.0, before the 2026-12-09 OTP security release fixed the
# compiler (CVE-2026-133560, compiler 9.0.6.5 in OTP 28.5.0.10), whose faulty
# code stays in every module it built until it is compiled again.
#
# Usage: build-elixir.sh TAG COMMIT PREFIX
#   TAG     the release tag, v1.20.5
#   COMMIT  the commit the tag must name (builds.hex.pm builds/elixir/builds.txt)
#   PREFIX  where to install; an install that is already there for the same
#           tag, commit and OTP release is kept, so a rerun compiles nothing.
#
# Needs git, make and an Erlang/OTP with erlc on PATH.
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 TAG COMMIT PREFIX" >&2
  exit 2
fi
tag=$1 commit=$2 prefix=$3
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad Elixir tag: $tag" >&2; exit 2; }
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "bad commit: $commit" >&2; exit 2; }

otp=$(erl -noshell -eval '{ok, V} = file:read_file(filename:join([code:root_dir(), "releases", erlang:system_info(otp_release), "OTP_VERSION"])), io:format("~s", [string:trim(V)]), halt().')
stamp="$tag $commit $otp"

if [[ -x $prefix/bin/elixir && -f $prefix/.ncc-built && $(cat "$prefix/.ncc-built") == "$stamp" ]]; then
  echo "Elixir $tag already built on OTP $otp in $prefix"
  exit 0
fi

src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
git clone -q --depth 1 --branch "$tag" https://github.com/elixir-lang/elixir.git "$src/elixir"
head=$(git -C "$src/elixir" rev-parse HEAD)
[[ $head == "$commit" ]] || { echo "Elixir $tag is at $head, not $commit" >&2; exit 1; }

rm -rf "$prefix"
make -C "$src/elixir" -j"$(nproc 2>/dev/null || echo 2)" compile >/dev/null
make -C "$src/elixir" install PREFIX="$prefix" >/dev/null
printf '%s\n' "$stamp" > "$prefix/.ncc-built"
echo "Elixir $tag built on OTP $otp in $prefix"
