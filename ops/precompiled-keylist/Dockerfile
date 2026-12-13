# The weekly signing-key-list job (Cloud Run job). Build from a tagged
# commit and pin the result by digest in the job definition. The base
# image is passed pinned by digest: --build-arg ELIXIR_IMAGE=<name>@sha256:<digest>
# Pick one whose OTP is at or above the compiler floor of its series
# (27.3.4.21, 28.5.0.10, 29.2); the build prints the OTP version.
ARG ELIXIR_IMAGE
FROM ${ELIXIR_IMAGE}
# TLS to Cloud KMS and Storage verifies against the system CA store, and the
# job refuses to connect without one: a base image without it fails here.
RUN elixir -e '[_ | _] = :public_key.cacerts_get(); \
  r = :erlang.system_info(:otp_release); \
  IO.puts("OTP " <> File.read!(Path.join([:code.root_dir(), "releases", r, "OTP_VERSION"])))'
RUN useradd --system --uid 10001 --no-create-home keylist
COPY keylist.exs /app/keylist.exs
USER 10001
ENTRYPOINT ["elixir", "/app/keylist.exs"]
