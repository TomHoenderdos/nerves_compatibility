#!/bin/bash
# Builds the portal release for this host.
#
# There is no Elixir on the host, so the build happens in a container. The base
# must be ubuntu-noble: a release links against the glibc of the machine that
# built it, and both hosts are Ubuntu 24.04. Anything else produces a release
# that will not start here.
#
# Run from the checkout, once it is on the commit being deployed, by
# ops/deploy.sh and ops/blue-green.sh. See the operator runbook.
set -euo pipefail

# The host layout (where the checkout, the release and the config files live)
# comes from the operator's deploy env file, never from this repository: see
# ops/deploy.env.example. A script deploy.sh starts inherits every variable
# and reads no file. Without the file it refuses rather than guess a path.
ncc_layout() {
  local file=${NCC_DEPLOY_ENV:-/etc/ncc-deploy.env} name missing=()
  for name in "$@"; do [[ -n ${!name:-} ]] || missing+=("$name"); done
  [[ ${#missing[@]} -gt 0 ]] || return 0
  if [[ ! -r $file ]]; then
    echo "ERROR: no host layout: $file is missing or unreadable; it must set ${missing[*]} (see ops/deploy.env.example)" >&2
    return 1
  fi
  set -a
  # shellcheck source=/dev/null
  . "$file"
  set +a
  missing=()
  for name in "$@"; do [[ -n ${!name:-} ]] || missing+=("$name"); done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "ERROR: $file does not set ${missing[*]} (see ops/deploy.env.example)" >&2
    return 1
  fi
}

# DOCKER_HOST names docker-ncc's root-only unix socket, the one path its authz
# policy leaves unrestricted, which this trusted container with no runtime
# flag needs. Without it the docker CLI would fall back to
# /var/run/docker.sock, a daemon that is not there or runs no builds.
ncc_layout NCC_SRC_DIR NCC_INSTALL_DIR DOCKER_HOST || exit 1

SRC=$NCC_SRC_DIR
# The default is the single-release layout; ops/blue-green.sh passes the idle
# colour's directory. Never anywhere outside the install dir: the copy below
# starts with rm -rf.
DEST=${1:-$NCC_INSTALL_DIR/portal}
if [[ $DEST != "$NCC_INSTALL_DIR"/* ]] || [[ /$DEST/ == */../* ]]; then
  echo "ERROR: release destination $DEST must be under $NCC_INSTALL_DIR" >&2
  exit 1
fi
BUILD_SHA=$(git -C "$SRC" rev-parse HEAD)
# The release ships this image's ERTS, so this OTP is the one the portal runs.
# It must be at or above the patch of the 2026-12-09 OTP security release
# (28.5.0.10: the ssl client certificate DoS that reaches the mTLS builder
# endpoint, the x86-64 JIT binary-match skip, the compiler's literal
# corruption). Pinned by its multi-arch index digest, the tag kept for
# reading. ops/test_otp_floor.py holds every pin to that floor.
BUILDER=hexpm/erlang:28.5.0.10-ubuntu-noble-20261120.1@sha256:1e47510d33be41c298225b6a9e0d8e0decf5cc7cf7a4d18be2d2947ef676ee75
# Elixir is compiled from source on that OTP (ops/build-elixir.sh), cached in
# the checkout's .buildhome per tag, commit and OTP release: a prebuilt Elixir
# ships modules an unfixed compiler built, which only a recompile fixes. Every
# beam of the release is then checked against the fixed compiler, 9.0.6.5
# (ops/check-release-compiler.exs).
ELIXIR_TAG=v1.20.5
ELIXIR_COMMIT=4a28692668bef879029291b7ff329a84a1f933bb
MIN_COMPILER=9.0.6.5

docker run --rm \
  -v "$SRC":/src -w /src \
  -e MIX_ENV=prod -e HOME=/src/.buildhome \
  -e ELIXIR_TAG="$ELIXIR_TAG" -e ELIXIR_COMMIT="$ELIXIR_COMMIT" -e MIN_COMPILER="$MIN_COMPILER" \
  "$BUILDER" \
  bash -euo pipefail -c '
    # archive.ubuntu.com and security.ubuntu.com answer plain HTTP from these
    # hosts with "connection reset by peer" (verified 2026-09-04); apt then
    # hangs in its http method until the deploy is killed. Country mirrors are
    # unaffected. HTTPS would also work, but not here: apt cannot verify a
    # certificate before ca-certificates is installed, which is the very thing
    # this apt run exists to install.
    sed -i -e "s|http://archive\.ubuntu\.com/ubuntu|http://nl.archive.ubuntu.com/ubuntu|g" \
           -e "s|http://security\.ubuntu\.com/ubuntu|http://nl.archive.ubuntu.com/ubuntu|g" \
           /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list 2>/dev/null || true

    # The image ships without a CA bundle, and OTP reads the OS store, so
    # every HTTPS call to hex.pm dies on :no_cacerts_found without this.
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends ca-certificates git build-essential >/dev/null
    ELIXIR_HOME="/src/.buildhome/elixir/$ELIXIR_TAG"
    bash ops/build-elixir.sh "$ELIXIR_TAG" "$ELIXIR_COMMIT" "$ELIXIR_HOME"
    export PATH="$ELIXIR_HOME/bin:$PATH"
    # A new Elixir/OTP pair starts from an empty _build/prod, so no beam an
    # older compiler built survives into the release (ops/release-stamp.sh).
    bash ops/release-stamp.sh check "$ELIXIR_HOME" _build/prod
    mix local.hex --force >/dev/null
    mix local.rebar --force >/dev/null

    # Dependency advisory audit.
    #
    # Warn-only on purpose. The blocking copy of this check is
    # .github/workflows/audit.yml, which runs on every push to main and weekly
    # against an unchanged lock. Failing the deploy here as well would mean an
    # advisory published upstream overnight blocks an unrelated hotfix at 3am,
    # for a lock that was already green when it was committed.
    #
    # mix_audit is `only: [:dev, :test]`, so it needs a full `deps.get` rather
    # than the `--only prod` one below; `_build/dev` is separate from the prod
    # tree, so this does not touch what gets released. `deps.loadpaths` is what
    # puts mix_audit s yaml_elixir on the code path — `mix deps.audit` alone
    # dies with `function YamlElixir.read_from_file/1 is undefined`.
    #
    # Both checks run, because they do not see the same advisories. mix_audit
    # reads a mirror of the GitHub Advisory Database; hex.audit asks hex.pm,
    # which carries EEF-issued CVEs the mirror can lag on. The first real
    # finding here came from hex.audit alone, against a lock mix_audit called
    # clean. hex.audit only reports advisories on Hex >= 2.5, which the
    # local.hex above installs fresh.
    echo "=== dependency advisory audit ==="
    audit_ok=1
    MIX_ENV=dev mix deps.get >/dev/null || audit_ok=0
    MIX_ENV=dev mix do deps.loadpaths + deps.audit || audit_ok=0
    mix hex.audit || audit_ok=0
    if [ "$audit_ok" = 1 ]; then
      echo "=== audit clean ==="
    else
      echo "!!!" >&2
      echo "!!! ADVISORY AUDIT FAILED - the deploy continues, but fix mix.lock." >&2
      echo "!!! Reproduce: mix do deps.loadpaths + deps.audit ; mix hex.audit" >&2
      echo "!!!" >&2
    fi

    mix deps.get --only prod
    mix assets.setup
    mix assets.deploy
    mix release portal --overwrite
    elixir ops/check-release-compiler.exs _build/prod/rel/portal "$MIN_COMPILER"
    bash ops/release-stamp.sh record "$ELIXIR_HOME" _build/prod
  '

rm -rf "$DEST"
cp -a "$SRC/_build/prod/rel/portal" "$DEST"
printf '%s\n' "$BUILD_SHA" > "$DEST/BUILD_SHA"
chown -R ncc:ncc "$DEST"
echo "Release at $DEST"
