.PHONY: build build-clean build-toolchains toolchain-tags toolchain-pairs check-code-loading-shapes dev test test-integration test-portability-goldens test-remote-e2e test-remote-integration test-report-e2e test-relocate-e2e format clean help all

WORKER_IMAGE := ncc-worker:local

# The worker images build only under BuildKit (apps/ncc_worker/README.md,
# "Develop"). Forced on, a docker without the buildx component stops at once
# with "BuildKit is enabled but the buildx component is missing" instead of
# falling back to the legacy builder and failing deep inside the image build.
export DOCKER_BUILDKIT := 1

# Toolchain images, as space-separated `tag=base=elixir` entries: the worker on
# a plain Elixir/OTP pair (apps/ncc_worker/Dockerfile.toolchain). Each tag must
# also be in Portal.Toolchains' images. `base` is a hexpm/erlang image pinned by
# its multi-arch index digest (the tag kept for reading; CI builds each
# architecture in its own job, and a tag can be pushed again),
# `elixir` the Elixir release compiled on it (`v<version>-otp-<major>`), whose
# commit the Dockerfile pins; without `=elixir` the base's own Elixir is used.
#
# The Elixir patch is the oldest the client's audience runs, never the newest:
# a client takes a build made on x.y.N only on x.y.M for M >= N (precompiled
# client, `Precompiled.Match.elixir_ok/2`), so a newer patch here drops every
# user on an older one. The OTP is the newest patch of its major, at or above
# the 2026-12-09 security release (27.3.4.21, 28.5.0.10, 29.2): the image's
# compiler builds every module the portal publishes from it, and a module an
# affected compiler built keeps the faulty code (ops/test_otp_floor.py).
#
# A deploy passes TOOLCHAIN_SUFFIX=-deploy to build candidate tags beside the
# live ones; by default it pulls them instead, from the per-architecture images
# deploy.yml pushes for the commit (ops/builder-deploy.sh), and builds them only
# when that pull fails.
TOOLCHAIN_IMAGES := \
  ncc-worker:elixir-1.20-otp-29=hexpm/erlang:29.2-debian-bookworm-20261123-slim@sha256:41dd43032c85c6a3b720bd1fb022702497d330b3d66c398e9bce5457c861c87f=v1.20.3-otp-29 \
  ncc-worker:elixir-1.19-otp-28=hexpm/erlang:28.5.0.10-debian-bookworm-20261123-slim@sha256:a34ac6700128e1d776e91b7d849b422bf6548652cf57a03c89109692757f9ddb=v1.19.3-otp-28
TOOLCHAIN_SUFFIX :=
# The commit each toolchain image is built from, as its `ncc.commit` label: a
# deploy that falls back to a prebuilt image (ops/builder-deploy.sh) accepts
# only one labelled with the commit it deploys. CI passes the same label. A
# checkout with uncommitted changes labels `<sha>-dirty`, which no deploy takes.
TOOLCHAIN_COMMIT ?= $(shell sha=$$(git rev-parse HEAD 2>/dev/null) && if git diff --quiet HEAD 2>/dev/null; then echo "$$sha"; else echo "$$sha-dirty"; fi)
# The same label on the worker image: a rerun of a builder deploy keeps
# ncc-worker:previous when the live image already is this commit's
# (ops/builder-deploy.sh, builder_same_commit).
WORKER_COMMIT ?= $(TOOLCHAIN_COMMIT)

all: help

help:
	@echo "Nerves Compatibility Tracker"
	@echo ""
	@echo "Targets:"
	@echo "  build            Build the worker Docker image ($(WORKER_IMAGE))"
	@echo "  build-clean      Same, but with --no-cache"
	@echo "  build-toolchains Build the toolchain worker images (TOOLCHAIN_IMAGES)"
	@echo "  dev              Start the Phoenix portal server"
	@echo "  test             Run the umbrella test suite"
	@echo "  test-integration Run the Docker-backed portal build and toolchain integration tests"
	@echo "                   and the Hex-backed compile-time trace tests (goldens, ColocatedHook)"
	@echo "  check-code-loading-shapes  Re-record OTP code-loading stack shapes in the images and compare"
	@echo "  test-portability-goldens  Only the trace goldens, the ColocatedHook and the identity tests (needs Hex.pm)"
	@echo "  test-remote-e2e  Run a real ncc_agent process against the portal with a fake docker"
	@echo "  test-remote-integration  Same against the real worker container (needs Docker)"
	@echo "  test-report-e2e  Run the precompiled client's report command against the portal"
	@echo "  test-relocate-e2e  Install a relocated build at the real roots with the client"
	@echo "  format           Format the umbrella projects"
	@echo "  clean            Remove generated umbrella build artifacts"

# Layer caching is on. The Dockerfile COPYs apps/ncc_worker and
# apps/compatibility, so a source change invalidates from that layer down on its
# own; --no-cache only threw away the apt, Elixir and hex-archive layers above
# it and turned every rebuild into a ~1.67GB from-scratch build. Use
# `make build-clean` when you actually want those refetched.
build: apps/ncc_worker/Dockerfile
	@echo "Building worker Docker image..."
	docker build -f apps/ncc_worker/Dockerfile --label ncc.commit=$(WORKER_COMMIT) -t $(WORKER_IMAGE) .
	@echo "Build complete: $(WORKER_IMAGE)"

build-clean: apps/ncc_worker/Dockerfile
	@echo "Building worker Docker image from scratch..."
	docker build --no-cache -f apps/ncc_worker/Dockerfile --label ncc.commit=$(WORKER_COMMIT) -t $(WORKER_IMAGE) .
	@echo "Build complete: $(WORKER_IMAGE)"

build-toolchains: apps/ncc_worker/Dockerfile.toolchain
	@set -e; for pair in $(TOOLCHAIN_IMAGES); do \
	  tag=$${pair%%=*}; rest=$${pair#*=}; base=$${rest%%=*}; elixir=; \
	  case $$rest in *=*) elixir=$${rest#*=} ;; esac; \
	  echo "Building toolchain image $$tag$(TOOLCHAIN_SUFFIX) from $$base $$elixir..."; \
	  docker build -f apps/ncc_worker/Dockerfile.toolchain --build-arg BASE=$$base --build-arg ELIXIR=$$elixir --label ncc.commit=$(TOOLCHAIN_COMMIT) -t $$tag$(TOOLCHAIN_SUFFIX) .; \
	done
	@echo "Toolchain images built."

# The toolchain tags alone, one per line, for ops/builder-deploy.sh.
toolchain-tags:
	@for pair in $(TOOLCHAIN_IMAGES); do echo "$${pair%%=*}"; done

# The `tag=base` pairs, one per line, for deploy.yml's toolchain image jobs.
toolchain-pairs:
	@for pair in $(TOOLCHAIN_IMAGES); do echo "$$pair"; done

dev:
	mix phx.server

test:
	mix test

# OTP's code-loading stack shapes in the worker and toolchain images against
# the pinned fixtures (apps/ncc_worker/test/fixtures/code_loading); part of
# test-integration, never of an image build: a mismatch only fails closed.
# A mismatch means re-record the shapes: run check_images.sh (or the recording
# step in the fixture directory) and commit the new otp-<release>.term.
check-code-loading-shapes:
	apps/ncc_worker/test/fixtures/code_loading/check_images.sh $(WORKER_IMAGE) $(foreach pair,$(TOOLCHAIN_IMAGES),$(firstword $(subst =, ,$(pair)))$(TOOLCHAIN_SUFFIX))

# WORKER_IMAGE and TOOLCHAIN_SUFFIX name the images under test, so a run on a
# build host can build its own (`make build WORKER_IMAGE=ncc-worker:it`,
# `make build-toolchains TOOLCHAIN_SUFFIX=-it`) and never retag the ones the
# host's production builds use.
test-integration:
	NCC_DOCKER_IMAGE=$(WORKER_IMAGE) NCC_IT_TOOLCHAIN_SUFFIX=$(TOOLCHAIN_SUFFIX) mix test apps/portal/test/portal/workers/build_integration_test.exs apps/portal/test/portal/workers/toolchain_integration_test.exs apps/portal/test/portal/workers/toolchain_rule2_integration_test.exs apps/portal/test/portal/workers/system_abi_integration_test.exs --only integration
	$(MAKE) test-portability-goldens
	$(MAKE) check-code-loading-shapes

# Real Hex packages under the compile-time tracer, on this machine's
# toolchain: the golden observations (apps/ncc_worker/test/fixtures/
# portability_goldens), the real ColocatedHook, and traced-equals-untraced
# identity of real packages' built files. Tagged :integration, which
# the ncc_worker test helper excludes from `mix test`.
test-portability-goldens:
	mix test apps/ncc_worker/test/ncc_worker/tracer/goldens_integration_test.exs apps/ncc_worker/test/ncc_worker/tracer/colocated_integration_test.exs apps/ncc_worker/test/ncc_worker/tracer/host_identity_integration_test.exs --only integration

# A real ncc_agent OS process against the portal's builder router; Docker is
# faked, so this runs anywhere the test database does.
test-remote-e2e:
	mix test apps/portal/test/portal/builders/agent_e2e_test.exs --only e2e

# The same through the real worker container (ncc-worker:local, `make build`).
test-remote-integration:
	mix test apps/portal/test/portal/builders/remote_integration_test.exs --only integration

# The precompiled client's report command against a live test endpoint.
# PRECOMPILED_CLIENT_DIR names a precompiled checkout.
test-report-e2e:
	mix test apps/portal/test/portal_web/precompiled_report_client_e2e_test.exs --only e2e

# S4: a relocated build at the worker's real roots, installed by the client
# in PRECOMPILED_CLIENT_DIR into a child project.
test-relocate-e2e:
	mix test apps/portal/test/portal_web/precompiled_relocated_client_e2e_test.exs --only e2e

format:
	mix format
	@echo "Formatted umbrella code."

clean:
	@echo "Cleaning generated umbrella build artifacts..."
	rm -rf _build deps apps/*/_build apps/*/deps
	@echo "Clean complete"
