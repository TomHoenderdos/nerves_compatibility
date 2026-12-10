#!/bin/bash
# Prints, as one JSON object, the full OTP release of every image digest
# given on stdin (one `sha256:<64 hex>` per line) that this host's docker
# still has: the mapping Portal.Precompiled.OtpCompilerBackfill.run/2 reads.
# A digest the host no longer has is left out and stays unknown.
#
# Run on a build host, as the user whose docker holds the worker and
# toolchain images (DOCKER_HOST as for ops/build-release.sh), with the
# digests the portal lists:
#
#   Portal.Precompiled.OtpCompilerBackfill.unresolved()  (over rpc)
#
# Each image runs once, with no network, its entrypoint replaced by erl,
# reading `<root>/releases/<major>/OTP_VERSION`.
set -euo pipefail

read_otp='{ok, V} = file:read_file(filename:join([code:root_dir(), "releases", erlang:system_info(otp_release), "OTP_VERSION"])), io:format("~s", [string:trim(V)]), halt().'
sep='{'
while IFS= read -r digest; do
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { [[ -z $digest ]] || echo "skipping $digest" >&2; continue; }
  if ! docker image inspect "$digest" >/dev/null 2>&1; then
    echo "not on this host: $digest" >&2
    continue
  fi
  if otp=$(docker run --rm --network none --entrypoint erl "$digest" -noshell -eval "$read_otp" 2>/dev/null) &&
    [[ $otp =~ ^[0-9]{1,4}(\.[0-9]{1,6}){1,5}$ ]]; then
    printf '%s\n  "%s": "%s"' "$sep" "$digest" "$otp"
    sep=','
  else
    echo "no OTP release read from $digest" >&2
  fi
done
if [[ $sep == '{' ]]; then echo '{}'; else printf '\n}\n'; fi
