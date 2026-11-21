# The base determines the OTP version the *target* runs. Official Nerves systems
# moved to OTP 29, and nerves refuses to build when host and target majors differ,
# so this tag and the Elixir build below must stay on the same major.
# nerves_system_br 1.35.3 ships Erlang 29.1.2.
#
# Pinned by the multi-arch index digest, with the tag kept for reading: CI
# builds the linux/amd64 and linux/arm64 images in separate jobs, and a
# floating tag could hand each a different base. Under this index sit
# linux/amd64 sha256:e35997c3899e90d22dc183f9d767559fd64379b80d54d1837b904f94820ec7e2
# and linux/arm64 sha256:964e8f59abe64a837f66881aa7b1375cb2d0e05a42036c1939b81beee134565e.
# To bump: `docker buildx imagetools inspect ghcr.io/nerves-project/nerves_system_br:<tag>`
# and copy its top-level Digest.
FROM ghcr.io/nerves-project/nerves_system_br:1.35.3@sha256:acc9bf8904678ff83b64a295064425f72ab6cd649cba363329cf066f05b4ddfb

# Install Elixir from GitHub releases
RUN wget https://repo.hex.pm/builds/elixir/v1.20.3-otp-29.zip && \
    unzip v1.20.3-otp-29.zip -d /home/nerves/.elixir && \
    rm v1.20.3-otp-29.zip

ENV PATH="/home/nerves/.elixir/bin:${PATH}"

# Install Hex, Rebar, Nerves Bootstrap, and Igniter archives. nerves_bootstrap
# is pinned: its `mix nerves.new` template is the project every package is
# built in, and 1.17.3 is the first with `--prerelease` (NccWorker.Project).
ARG NERVES_BOOTSTRAP_VERSION=1.17.4
# Hex is pinned, not the latest: 2.6 renamed its registry cache, which
# NccWorker.HexHome shares between targets by name. Bump it together with
# HexHome.registry_file/1 (NccWorker.DockerfileTest checks the two agree).
ARG HEX_VERSION=2.6.0
RUN mix local.hex ${HEX_VERSION} --force && \
    mix local.rebar --force && \
    mix archive.install hex nerves_bootstrap ${NERVES_BOOTSTRAP_VERSION} --force && \
    mix archive.install hex igniter_new --force

# mksquashfs sets ownership on the rootfs entries while assembling a firmware
# image. The build container runs with --cap-drop=ALL, so those chowns fail and
# the image build dies. fakeroot fakes the bookkeeping in userspace, which lets
# the firmware step succeed without the container ever holding CAP_CHOWN.
#
# libnl-3-dev and libnl-genl-3-dev: vintage_net_wifi's host build includes
# <netlink/genl/genl.h>, and so does every package that depends on it
# (nerves_pack, vintage_net_wizard). Without the headers the host result of
# all of them is a fail and their host beams are never published (issue #44).
# The Nerves systems carry their own libnl in the toolchain sysroot.
#
# libsrtp2-dev: ex_webrtc's host build links against libsrtp2 (its own
# Makefile also hard-codes /opt/homebrew paths, which stays its problem).
RUN sudo apt-get update && \
    sudo apt-get install -y --no-install-recommends fakeroot libnl-3-dev libnl-genl-3-dev libsrtp2-dev && \
    sudo rm -rf /var/lib/apt/lists/*

# argus_beam's escript, pinned. The worker calls it by absolute path, so PATH
# under an arbitrary --user uid does not matter.
#
# Since 0.22 argus solves its rules in FlowLog engines, not Souffle. A release
# ships them prebuilt (a static musl bundle, about 120 MB) and argus downloads
# it on first use. That download happens here, once, by running argus over a
# throwaway project with its cache pointed at /opt/argus-flowlog, so builds
# never reach GitHub: the worker copies this seed into each run's project
# (argus runs an engine only from a cache its own uid owns) and runs argus
# with ARGUS_OFFLINE=1. See NccWorker.Argus. The run fails the image build
# when the bundle cannot be fetched or does not run here.
ARG ARGUS_VERSION=0.25.0
RUN set -eux; \
    mix escript.install hex argus_beam ${ARGUS_VERSION} --force; \
    /home/nerves/.mix/escripts/argus version; \
    sudo install -d -o nerves -g nerves -m 700 /opt/argus-flowlog; \
    cd /tmp; \
    mix new argus_warm; \
    cd argus_warm; \
    mix compile; \
    status=0; \
    ARGUS_FLOWLOG_DIR=/opt/argus-flowlog ARGUS_CACHE_DIR=/tmp/argus-warm-cache \
      /home/nerves/.mix/escripts/argus --project beams \
        --ebin _build/dev/lib/argus_warm/ebin --analyses default,exposure \
        --format json --color never --state-dir /tmp/argus-warm-state \
        > /tmp/argus-warm.json || status=$?; \
    [ "$status" -le 1 ]; \
    ls /opt/argus-flowlog/prebuilt/*/bundle.json; \
    sudo chmod -R a+rX /opt/argus-flowlog; \
    cd /; \
    rm -rf /tmp/argus_warm /tmp/argus-warm-*

# The pinned gleam compiler for Gleam packages (`NccWorker.GleamBuild`, behind
# NCC_INPUT.judge.gleam): the release's static musl binary for this image's
# arch, checked against the sha256 the release publishes, about 27 MB. Its
# release is every gleam build's compile input, so a client takes a gleam
# build only with this exact gleam on its PATH; bump it in both Dockerfiles
# together (NccWorker.DockerfileTest).
ARG GLEAM_VERSION=1.19.2
ARG GLEAM_SHA256_AMD64=2ba2afb66ca9f6dcc01a4a6e9169b6942963bad6483bec9571ddc078cfe6f41f
ARG GLEAM_SHA256_ARM64=d1d1a9d53f6b317c0563a4806873c8ccace54291ead023373728af379402d4f1
RUN case "$(dpkg --print-architecture)" in \
      amd64) triple=x86_64-unknown-linux-musl; sum=${GLEAM_SHA256_AMD64};; \
      arm64) triple=aarch64-unknown-linux-musl; sum=${GLEAM_SHA256_ARM64};; \
      *) echo "no gleam release for this arch" >&2; exit 1;; \
    esac && \
    sudo curl -fsSL -o /tmp/gleam.tar.gz \
      "https://github.com/gleam-lang/gleam/releases/download/v${GLEAM_VERSION}/gleam-v${GLEAM_VERSION}-${triple}.tar.gz" && \
    echo "${sum}  /tmp/gleam.tar.gz" | sha256sum -c - && \
    sudo tar --no-same-owner -xzf /tmp/gleam.tar.gz -C /usr/local/bin gleam && \
    sudo rm /tmp/gleam.tar.gz && \
    sudo chmod 755 /usr/local/bin/gleam && \
    gleam --version

# The host mounts /hex-cache read-only only for an image carrying this label:
# its worker seeds a per-run HEX_HOME from the mount (NccWorker.HexCache),
# where an older one writes the mount itself (Compatibility.Builder.Argv).
LABEL ncc.hex-cache=seeded

# Create every directory the portal bind-mounts. The container runs
# --read-only; runc creates mount points before the root goes read-only, so
# a missing one would probably still work, but pre-creating costs nothing
# and keeps the set of mounts in one place. /tmp exists in the base image.
RUN sudo mkdir -p /work /out /files /tmp /hex-cache /nerves-cache /home/nerves/.cache /build-cache

# Create app directory
WORKDIR /app

# Copy umbrella manifest + config and ONLY the apps the worker needs.
# apps/portal is intentionally NOT copied, so Phoenix/Ash never enter the image.
COPY mix.exs mix.lock ./
COPY config ./config
COPY apps/compatibility ./apps/compatibility
COPY apps/ncc_worker        ./apps/ncc_worker

# Ensure nerves user owns the directories
RUN sudo chown -R nerves:nerves /app /work /out /hex-cache /nerves-cache

# Build the worker escript. Mix only discovers compatibility + ncc_worker under
# apps/, so dep resolution never pulls Phoenix/Ash/Oban into the image even
# though the umbrella's mix.lock includes those entries.
WORKDIR /app/apps/ncc_worker
# Build the worker escript as a standalone Mix project. Copy the umbrella's
# shared mix.lock so dep versions match the rest of the repo, then let the
# child app resolve its own (tiny) dep closure: compatibility + req + jason.
RUN cp /app/mix.lock mix.lock && mix deps.get && mix escript.build

# Set environment defaults
ENV NCC_INPUT=/work/input.json

# Create bogus ssh keys so that default config works
RUN ssh-keygen -t rsa -N "" -f $HOME/.ssh/id_rsa

# Make the nerves home and app dir readable by any runtime uid. The runner
# passes --user $(id -u):$(id -g) (or 0:0 on a rootless daemon), so the
# container process is not the nerves user baked into the image and needs
# to read the Mix archives, the Elixir install and the worker escript.
# Readable only: the root filesystem is mounted read-only by Portal.Builder,
# and the two places the toolchain writes (/tmp, ~/.cache) are bind mounts.
RUN sudo chmod -R a+rX /home/nerves /app

# Set entrypoint
ENTRYPOINT ["/app/apps/ncc_worker/ncc_worker"]
