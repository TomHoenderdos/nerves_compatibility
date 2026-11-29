#!/usr/bin/env bash
# Runs the installed deploy.sh on a host from CI: `deploy.sh <sha>` on the web
# host (`portal`), or `deploy.sh <sha> builder` on the build host (`builder`),
# reached through the web host.
#
# The deploy never runs in the foreground of an ssh session. A relay that
# dropped mid-drain once took deploy.sh down with it (SIGHUP) and left the
# builder drained for hours, while the job hung on the dead ssh. So:
#   1. one ssh call starts the deploy detached on the host (setsid, nohup,
#      stdin from /dev/null) under the deploy lock, writing to its own log;
#      it returns at once, and nothing on the host waits on ssh
#   2. short, separate ssh calls poll that log from here, print its new lines
#      and stop at the DEPLOY_EXIT line the detached shell writes last, on a
#      line of its own even after output that did not end in a newline
#   3. the job exits with deploy.sh's own exit code: 124 when no DEPLOY_EXIT
#      came within the wait, 255 when the host stayed unreachable
# A job cancelled or timed out here leaves the deploy running; its log on the
# host says how it ended. The log's first line, DEPLOY_PID=<pid>, names the
# detached shell, which leads the deploy's process group: on the host,
# `kill -TERM -- -<pid>` stops the deploy (a builder deploy then resumes its
# queues), and the shell, which only waits through that TERM, still writes
# the DEPLOY_EXIT line.
#
# Written for the bash 3.2 macOS ships, which runs ops/test_ssh_deploy.py.
set -euo pipefail

role=${1:-}
[[ "$role" == portal || "$role" == builder ]] || { echo 'invalid deployment role' >&2; exit 1; }
[[ ${GITHUB_SHA:-} =~ ^[0-9a-f]{40}$ ]] || { echo 'invalid commit SHA' >&2; exit 1; }
[[ ${DEPLOY_HOST:-} =~ ^[a-zA-Z0-9.-]+$ ]] || { echo 'invalid deployment host' >&2; exit 1; }
# Where the hosts installed their deploy bootstrap (ops/deploy-bootstrap.sh,
# as deploy.sh): the NCC_REMOTE_DEPLOY Actions secret, never a path in this
# repository, and a secret so the public run log masks it.
[[ ${NCC_REMOTE_DEPLOY:-} =~ ^/[A-Za-z0-9._/-]+$ && $NCC_REMOTE_DEPLOY != *..* ]] || {
  echo "NCC_REMOTE_DEPLOY is unset or not an absolute path: set the Actions secret to the hosts' deploy.sh" >&2
  exit 1
}
# The detached deploy's log directory and the lock it holds on the host. The
# lock is the one an operator's own detached deploy takes
# (`flock -n /run/ncc-deploy.lock ...`), so CI and a manual run never
# overlap; the bootstrap's deploy lock still serializes every deploy behind
# it. Both variables are for the tests.
log_dir=${NCC_DEPLOY_LOG_DIR:-/var/log/ncc-deploy}
lock=${NCC_DEPLOY_LOCK:-/run/ncc-deploy.lock}
for path in "$log_dir" "$lock"; do
  [[ $path =~ ^/[A-Za-z0-9._/-]+$ && $path != *..* ]] || { echo "invalid host path: $path" >&2; exit 1; }
done
# A builder deploy drains its build queues first (NCC_DEPLOY_DRAIN_SECONDS,
# 2 h 5 min), swaps the worker image, builds the release, migrates and warms
# the Nerves cache (at most 1 h): 3 h 30 min, the most the deploy job's cap
# leaves room for (deploy.yml has the sum). A deploy that also had to build
# its worker image locally can outlast it; the job then fails with 124 while
# the deploy runs on. A web host deploy takes well under its 55 min.
poll_seconds=${NCC_DEPLOY_POLL_SECONDS:-30}
if [[ "$role" == builder ]]; then
  wait_seconds=${NCC_DEPLOY_WAIT_SECONDS:-12600}
else
  wait_seconds=${NCC_DEPLOY_WAIT_SECONDS:-3300}
fi
# Every ssh call is bounded here as well: keepalives end a dead connection,
# not a live one whose command hangs (a `tail` on a wedged disk). A call
# that runs out fails like any other; a poll never runs past the deadline.
ssh_seconds=${NCC_DEPLOY_SSH_SECONDS:-90}
[[ $poll_seconds =~ ^[0-9]+$ && $wait_seconds =~ ^[0-9]+$ && $ssh_seconds =~ ^[1-9][0-9]*$ ]] || {
  echo 'invalid poll, wait or ssh seconds' >&2
  exit 1
}
: "${DEPLOY_SSH_KEY:?}"
: "${DEPLOY_KNOWN_HOSTS:?}"
: "${RUNNER_TEMP:?}"

umask 077
ssh_dir=$(mktemp -d "$RUNNER_TEMP/ncc-ssh.XXXXXX")
# shellcheck disable=SC2317,SC2329 # run by the EXIT trap (older shellcheck says SC2317)
cleanup_ssh() {
  local ssh_status=$?
  trap - EXIT
  rm -f "$ssh_dir/key" "$ssh_dir/builder-key" "$ssh_dir/known_hosts" "$ssh_dir/config" "$ssh_dir/chunk"
  rmdir "$ssh_dir"
  exit "$ssh_status"
}
trap cleanup_ssh EXIT
printf '%s\n' "$DEPLOY_SSH_KEY" > "$ssh_dir/key"
printf '%s\n' "$DEPLOY_KNOWN_HOSTS" > "$ssh_dir/known_hosts"
unset DEPLOY_SSH_KEY DEPLOY_KNOWN_HOSTS

# Every call has keepalives, so a dead connection ends it within a minute
# instead of leaving it hanging.
cat > "$ssh_dir/config" <<EOF
Host *
  User root
  IdentitiesOnly yes
  BatchMode yes
  StrictHostKeyChecking yes
  UserKnownHostsFile $ssh_dir/known_hosts
  ServerAliveInterval 15
  ServerAliveCountMax 4
Host portal
  HostName $DEPLOY_HOST
  IdentityFile $ssh_dir/key
  ConnectTimeout 15
EOF

# One ssh call, cut off after $1 seconds.
call() {
  local limit=$1
  shift
  timeout -k 5 "$limit" ssh -n -F "$ssh_dir/config" "$@"
}

set -- "$NCC_REMOTE_DEPLOY" "$GITHUB_SHA"
if [[ "$role" == builder ]]; then
  [[ ${BUILDER_HOST:-} =~ ^[a-zA-Z0-9.-]+$ ]] || { echo 'invalid builder host' >&2; exit 1; }
  : "${BUILDER_DEPLOY_SSH_KEY:?}"
  printf '%s\n' "$BUILDER_DEPLOY_SSH_KEY" > "$ssh_dir/builder-key"
  unset BUILDER_DEPLOY_SSH_KEY
  # The builder is reached through the web host over the private network, right after
  # the portal step has compiled a release on that same host. With both hosts
  # loaded, the jumped handshake has missed a 15s ConnectTimeout twice in a
  # row ("Connection timed out during banner exchange"), so every builder
  # call allows 60s.
  cat >> "$ssh_dir/config" <<EOF
Host builder
  HostName $BUILDER_HOST
  IdentityFile $ssh_dir/builder-key
  ProxyJump portal
  ConnectTimeout 60
EOF
  set -- "$@" builder

  # Probe with a few attempts first; the deploy itself still starts exactly
  # once, so a retry can never start a second deploy.
  attempt=1
  until call "$ssh_seconds" builder true; do
    if (( attempt >= 4 )); then
      echo "builder unreachable after $attempt attempts" >&2
      exit 255
    fi
    echo "builder connection attempt $attempt failed; retrying in $((attempt * 20))s" >&2
    sleep $((attempt * 20))
    attempt=$((attempt + 1))
  done
fi

# Every command string is built here from validated values only: the commit,
# the role, NCC_REMOTE_DEPLOY and the two host paths above.
remote() { call "$1" "$role" "$2"; }

# One log per deploy, named after the commit; noclobber refuses a name
# already taken. This script's own logs older than 30 days go, and nothing
# else in the directory, nor below it.
log=$log_dir/$role-$GITHUB_SHA-$(date -u +%Y%m%dT%H%M%SZ).log
start="mkdir -p $log_dir && { find $log_dir -maxdepth 1 -type f \\( -name 'portal-*.log' -o -name 'builder-*.log' \\) -mtime +30 -delete || true; } && set -C && : >$log"
start+=" && setsid -f nohup bash -c 'echo DEPLOY_PID=\$\$; trap : TERM; if ! exec 8>$lock; then echo \"cannot open the deploy lock $lock\"; echo DEPLOY_EXIT=1; exit 1; fi; flock -n 8 || { echo \"another deployment is running (it holds $lock)\"; echo DEPLOY_EXIT=1; exit 1; }; $*; printf \"\nDEPLOY_EXIT=%s\n\" \$?' >>$log 2>&1 </dev/null"
remote "$ssh_seconds" "$start" || {
  status=$?
  echo "could not start the deploy on the $role host (ssh exited $status); if it started anyway, its log there is $log" >&2
  exit "$status"
}
echo "deploy of ${GITHUB_SHA:0:12} started detached on the $role host; its log there is $log"

# Prints the log lines that arrived since the last poll and sets `code` once
# the DEPLOY_EXIT line is among them. A last line still being written waits
# for the next poll. Fails when ssh does.
seen=0
code=
exit_line='^DEPLOY_EXIT=([0-9]+)$'
poll() {
  local line limit=$((deadline - SECONDS))
  ((limit <= ssh_seconds)) || limit=$ssh_seconds
  ((limit >= 1)) || limit=1
  remote "$limit" "tail -n +$((seen + 1)) $log" >"$ssh_dir/chunk" || return 1
  while IFS= read -r line; do
    seen=$((seen + 1))
    if [[ $line =~ $exit_line ]]; then
      code=${BASH_REMATCH[1]}
      return 0
    fi
    printf '%s\n' "$line"
  done <"$ssh_dir/chunk"
}

# The relay through the web host resets now and then: a failed poll is
# retried, and only five in a row give up.
failures=0
deadline=$((SECONDS + wait_seconds))
while :; do
  if poll; then
    failures=0
    [[ -z $code ]] || break
  else
    failures=$((failures + 1))
    if (( failures >= 5 )); then
      echo "lost contact with the $role host: $failures polls in a row failed; the deploy goes on there detached, see $log" >&2
      exit 255
    fi
    echo "poll of the $role host failed ($failures of 5); retrying" >&2
  fi
  if (( SECONDS >= deadline )); then
    echo "no DEPLOY_EXIT from the $role host within ${wait_seconds}s; the deploy may still be running there detached, see $log" >&2
    exit 124
  fi
  sleep "$poll_seconds"
done

if [[ $code != 0 ]]; then
  echo "deploy.sh exited $code on the $role host; its log there is $log" >&2
fi
exit "$code"
