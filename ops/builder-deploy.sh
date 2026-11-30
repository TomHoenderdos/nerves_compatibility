#!/usr/bin/env bash
# Sourced by deploy.sh only for a builder release.
#
# The pause contract. A builder deploy pauses this node's builder queues on
# the running ncc-portal process (`local_only`, so the pause lives exactly
# as long as that process), waits for their jobs, and restarts into the new
# release, whose queues start running.
#
#   1. The pause marker (builder_pause_marker) is written before any queue
#      pauses, naming the process, and again after every pause
#      (builder_pause_marked): ncc-portal restarts by itself on a crash, and
#      a pause sent after that reaches a process the first marker does not
#      name. A run that cannot write it pauses nothing and refuses.
#   2. From the pause until the restart, every exit of the deploy runs
#      builder_cleanup (EXIT, INT, TERM and HUP traps; only SIGKILL or a
#      lost host skip it). It resumes the queues, unless the run was
#      activating the new image (builder_activating) or took over a pause
#      an activating run left (builder_keep_paused): the old release's
#      builds are denied then, so they stay paused, with the marker.
#   3. A resume counts only once the producers confirm it
#      (builder_resume): Oban's resume is a pg_notify through the repo's
#      pool and answers :ok even when it went nowhere. The marker goes
#      only with a confirmed resume. One that cannot be confirmed keeps
#      it, so the next deploy on the same process takes the pause over
#      instead of refusing, and prints the command that resumes by hand
#      and then removes the marker.
#   4. The restart ends the pause (builder_restarted): its process is
#      gone, and the marker goes with it.
#   5. Queues found paused without a marker naming the running process
#      are an operator's, or nobody's: the deploy refuses and never
#      resumes them, and prints the command that resumes them.
#
# What the deploy prints goes into the public CI log, so it names the host
# layout by its variables (NCC_INSTALL_DIR and the rest, set in the deploy
# env file), never by their values, and never a queue name, which can carry
# the node's.

builder_paused=false
# Set while the new worker image is being activated. A failure there leaves
# the old release running in memory, and docker-ncc's authz policy denies its
# argv: resuming its queues would only burn every build's retries.
builder_activating=false
# Set when this run took over a pause an earlier run left behind while
# activating (builder_own_pause): the same reason holds until this run
# activates, so its cleanup must not resume either.
builder_keep_paused=false
# Set once a docker call of the image prune timed out, or the prune ran out
# of time (builder_prune_docker).
builder_prune_stuck=false
builder_prune_deadline=0
builder_prune_out=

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

# deploy.sh has read the env file already; this is for an older installed
# deploy.sh that predates it, and for the tests.
# DOCKER_HOST names docker-ncc's root-only unix socket, where every image pull,
# build, load and tag below goes, as root. Without it the docker CLI would fall
# back to /var/run/docker.sock, a daemon that runs no builds.
ncc_layout NCC_SRC_DIR NCC_INSTALL_DIR NCC_PORTAL_ENV NCC_PORTAL_WORKDIR \
  DOCKER_HOST || return 1

builder_src=$NCC_SRC_DIR
builder_portal_env=$NCC_PORTAL_ENV
builder_portal_workdir=$NCC_PORTAL_WORKDIR
builder_portal_bin=$NCC_INSTALL_DIR/portal/bin/portal

# `NCC_EGRESS_CHECK=0` in portal.env is the rollback: it turns the portal's
# preflight off, and here the check of the running service.
builder_egress_disabled() {
  [[ -r "$builder_portal_env" ]] || return 1
  (
    set -a
    # shellcheck source=/dev/null
    . "$builder_portal_env"
    [[ ${NCC_EGRESS_CHECK:-} == 0 ]]
  )
}

# The new release's own checks: the build egress filter, and a
# toolchain_big queue in OBAN_QUEUES whose NCC_TOOLCHAIN_BIG_MEMORY is not
# above the toolchain limit (the release would drop the queue at boot, see
# Portal.Toolchains.MemoryRouting). Before any live image tag moves (except on
# a daemon that has none yet) or the service restarts. By then the new
# release is already installed and migrated, so a failure here does not keep
# it from running: the next restart, crash or reboot starts it, and it then
# refuses every build (fail closed). Until then the queues stay paused
# (builder_cleanup). The release this deploy replaced is in deploy.sh's own
# backup tarball, beside the deploy directory.
builder_check_egress() {
  if ! sudo -u ncc bash -c '
    set -euo pipefail
    cd "$1"
    set -a
    . "$2"
    set +a
    exec "$3" eval "$4"
  ' -- "$builder_portal_workdir" "$builder_portal_env" "$builder_portal_bin" \
    'case with(:ok <- Portal.Builder.check_egress(),
              do: Portal.Builder.check_toolchain_big_memory()) do
    :ok ->
      :ok

    error ->
      IO.puts(:stderr, inspect(error))
      System.halt(1)
  end'; then
    echo 'refusing to activate: the new release finds no build egress filter, or runs toolchain_big with an NCC_TOOLCHAIN_BIG_MEMORY not above its toolchain limit (the error is above; see the operator runbook)' >&2
    return 1
  fi
}

# After the restart, the same preflight asked of the running ncc-portal
# service, which is where builds run: the eval above runs under sudo, outside
# the unit's sandboxing, PATH and environment, so it can pass where the
# service refuses. Loud and non-zero, but after the restart: nothing is
# rolled back and no queue is paused.
builder_check_running_egress() {
  if [[ ${NCC_EGRESS_CHECK:-} == 0 ]] || builder_egress_disabled; then
    echo 'NCC_EGRESS_CHECK=0: not asking the running service for the build egress filter'
    return 0
  fi

  local answer
  answer=$(builder_rpc 'IO.inspect(Portal.Builder.check_egress())') || true
  if [[ $(printf '%s\n' "$answer" | tail -n 1) != ':ok' ]]; then
    cat >&2 <<EOF
ERROR: the running ncc-portal finds no build egress filter, so it refuses
every build (each one snoozes 15 minutes), although the deploy-time check
passed. It answered: ${answer:-nothing}
The table is the host configuration's, in the host's network namespace, and
the deploy-time eval found it there, so the likely cause is the ncc-portal
unit itself (its sandboxing, PATH or environment) or the status socket it
reads the table through. Check:
  nft list table inet ncc_egress
  systemctl status ncc-egress-status.socket
  systemctl show ncc-portal -p PrivateNetwork -p RestrictAddressFamilies -p Environment
  journalctl -u ncc-portal -n 50
See the operator runbook.
EOF
    return 1
  fi
  echo 'the running ncc-portal finds the build egress filter'
}

builder_rpc() {
  sudo -u ncc bash -c '
    set -euo pipefail
    cd "$1"
    set -a
    . "$2"
    set +a
    exec "$3" rpc "$4"
  ' -- "$builder_portal_workdir" "$builder_portal_env" "$builder_portal_bin" "$1"
}

# The queues to drain, asked of the running release. One from before
# `builder_queues/0` existed has no node-local ingest queue to drain.
builder_queues='(if Code.ensure_loaded?(Portal.Workers.Ingest) and
    function_exported?(Portal.Workers.Ingest, :builder_queues, 0),
  do: Portal.Workers.Ingest.builder_queues(),
  else: [:builds, :ingest])'

# The queues the running release paused by itself because a host check
# failed (Portal.Builder.AutoPause), which it resumes once the check passes.
# One from before Portal.Builder.AutoPause pauses nothing by itself.
builder_auto_paused='(if Code.ensure_loaded?(Portal.Builder.AutoPause) and
    function_exported?(Portal.Builder.AutoPause, :held_queues, 0),
  do: Portal.Builder.AutoPause.held_queues(),
  else: [])'

# `true` when every builder queue runs, `paused` when every one exists and
# at least one is paused, anything else (`false`, an error, nothing) when a
# queue is missing or the release does not answer. A queue the release
# paused by itself counts as running: it is no operator's pause, and the
# drain below takes it over. Then one `paused_queue <queue>` line per
# paused queue. Oban.check_queue asks each producer, never the database.
builder_queues_available() {
  builder_rpc "auto_paused = $builder_auto_paused
  queues = $builder_queues
  states = Enum.map(queues, fn queue ->
    case Oban.check_queue(queue: queue) do
      %{paused: false} -> :running
      %{paused: true} -> if to_string(queue) in auto_paused, do: :running, else: :paused
      _ -> :missing
    end
  end)
  IO.puts(cond do
    Enum.all?(states, &(&1 == :running)) -> true
    :missing in states -> false
    true -> :paused
  end)
  Enum.zip(queues, states)
  |> Enum.each(fn {queue, state} -> if state == :paused, do: IO.puts(\"paused_queue #{queue}\") end)"
}

# The queues an answer of builder_queues_available names paused, one per line.
builder_paused_queues() {
  printf '%s\n' "$1" | sed -n 's/^paused_queue //p'
}

# $1 in single quotes, for a command printed to be pasted. Through sed: how
# a pattern substitution treats quotes and backslashes in its replacement
# differs between bash 3, 4 and 5.2.
builder_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# The rpc expression of the manual recovery: resumes every builder queue
# paused on the running release (except one the release holds paused by
# itself), shows each queue's paused flag two seconds later, and raises
# when one is still paused, so the command it is part of stops there.
builder_resume_expression() {
  local queues=${builder_queues//$'\n'/ } held=${builder_auto_paused//$'\n'/ }
  printf '%s' "held = Enum.map($held, &to_string/1); queues = Enum.map($queues, &to_string/1); paused = Enum.filter(queues, &(&1 not in held and match?(%{paused: true}, Oban.check_queue(queue: &1)))); Enum.each(paused, &(:ok = Oban.resume_queue(queue: &1, local_only: true))); Process.sleep(2_000); states = Enum.map(queues, &{&1, Oban.check_queue(queue: &1)[:paused]}); IO.inspect(states, label: \"paused\"); still = for {queue, true} <- states, queue not in held, do: queue; if still != [], do: raise(\"still paused: \" <> Enum.join(still, \" \") <> \"; run the command again\")"
}

# Prints the command that resumes this node's builder queues by hand, to run
# as root on the host: it reads the host layout from the deploy env file,
# runs builder_resume_expression on the running release as the service
# user, and removes the pause marker only once that confirms every queue
# runs. It names the layout by its variables, never by their values.
builder_print_resume_command() {
  # The command's own "$1".."$4" and ${NCC_*} are expanded where it is pasted.
  # shellcheck disable=SC2016
  printf '  ( set -a; . "${NCC_DEPLOY_ENV:-/etc/ncc-deploy.env}"; set +a; sudo -u ncc bash -c %s -- "$NCC_PORTAL_WORKDIR" "$NCC_PORTAL_ENV" "$NCC_INSTALL_DIR/portal/bin/portal" %s && rm -f "$NCC_INSTALL_DIR/builder-paused-by-deploy" )\n' \
    "$(builder_quote 'cd "$1" && set -a && . "$2" && set +a && exec "$3" rpc "$4"')" \
    "$(builder_quote "$(builder_resume_expression)")"
}

# The pause marker. A pause is local to the running ncc-portal process
# (`local_only: true`), so the marker names that process by its systemd
# InvocationID, which changes on every start. Written before the queues
# pause and removed once this flow's resume is confirmed, or the restart
# has ended the pause; its second line says whether the run was draining
# or activating when it last wrote it.
#
# A marker whose InvocationID is the running service's means the pause on
# that process is this flow's: an earlier run paused it and never resumed
# it (killed, a lost host, a failed activation, a resume that went
# nowhere). The next run takes it over instead of refusing. An operator's
# pause leaves no marker, and a marker from before the service last
# started is about a process that is gone, so a paused queue then still
# refuses: the operator's decision stands. A run that cannot write the
# marker pauses nothing (builder_prepare).
builder_pause_marker=$NCC_INSTALL_DIR/builder-paused-by-deploy

builder_portal_invocation() {
  systemctl show -p InvocationID --value ncc-portal
}

# Fails, saying why, when the marker could not be written.
builder_mark_paused() { # phase
  local invocation
  invocation=$(builder_portal_invocation 2>/dev/null) || invocation=''
  if [[ ! $invocation =~ ^[0-9a-f]{32}$ ]]; then
    echo 'no ncc-portal InvocationID to name the pause marker after' >&2
    return 1
  fi
  if ! { printf '%s\n%s\n' "$invocation" "$1" >"$builder_pause_marker.tmp" &&
    mv "$builder_pause_marker.tmp" "$builder_pause_marker"; } 2>/dev/null; then
    rm -f "$builder_pause_marker.tmp" 2>/dev/null || true
    # shellcheck disable=SC2016 # the variable's name, not its value
    echo 'could not write the pause marker $NCC_INSTALL_DIR/builder-paused-by-deploy' >&2
    return 1
  fi
}

# Every pause of this flow: the marker names the running process before the
# pause is sent and again after it. ncc-portal is restarted by systemd when
# it crashes: a pause sent after such a restart reaches a process the marker
# written before it does not name, and a later deploy would refuse that
# pause as an operator's. Fails when either write fails; the caller's
# cleanup then resumes.
builder_pause_marked() { # phase
  local status=0
  builder_mark_paused "$1" || return 1
  builder_pause || status=$?
  builder_mark_paused "$1" || return 1
  return "$status"
}

builder_unmark_paused() {
  rm -f "$builder_pause_marker" "$builder_pause_marker.tmp" 2>/dev/null || true
}

# Succeeds when the marker names the running ncc-portal process, and prints
# the phase the earlier run was in.
builder_own_pause() {
  local invocation marked phase
  [[ -r $builder_pause_marker ]] || return 1
  invocation=$(builder_portal_invocation 2>/dev/null) || return 1
  [[ $invocation =~ ^[0-9a-f]{32}$ ]] || return 1
  { read -r marked && read -r phase; } <"$builder_pause_marker" || return 1
  [[ $marked == "$invocation" ]] || return 1
  case $phase in
    draining | activating) printf '%s\n' "$phase" ;;
    *) return 1 ;;
  esac
}

# The release lets go of every pause of its own on these queues first, in
# its own order: a resume it decided on before is sent by then, so none can
# land after this pause, and it neither resumes nor pauses them afterwards
# (Portal.Builder.AutoPause.let_go/1). When it does not answer in time the
# call raises, so this rpc fails before any pause and the cleanup resumes.
builder_pause() {
  builder_rpc "queues = $builder_queues
  if Code.ensure_loaded?(Portal.Builder.AutoPause) and
       function_exported?(Portal.Builder.AutoPause, :let_go, 1),
     do: :ok = Portal.Builder.AutoPause.let_go(queues)
  Enum.each(queues, fn queue ->
    :ok = Oban.pause_queue(queue: queue, local_only: true)
  end)"
}

# `true` or `false`, then one `orphan ...` line per job the producer still
# lists as running although its row is no longer executing under it
# (Portal.BuilderDrain): a process that hung after Lifeline rescued its row
# and another node retried it. Orphans do not hold the drain: restarting
# this node loses nothing of them. A running release from before
# Portal.BuilderDrain answers from the producer's running list alone.
builder_queues_drained() {
  builder_rpc "queues = $builder_queues
  if Code.ensure_loaded?(Portal.BuilderDrain) and
       function_exported?(Portal.BuilderDrain, :report, 1) do
    Portal.BuilderDrain.report(queues)
  else
    IO.puts(Enum.all?(queues, fn queue ->
      case Oban.check_queue(queue: queue) do
        %{paused: true, running: []} -> true
        _ -> false
      end
    end))
  end"
}

# Named in the deploy log, never killed from here: the restart ends their
# processes; a build container that outlives them is Portal.Builder.Stop's
# and the operator's.
builder_report_orphans() {
  local orphans=$1
  [[ -n "$orphans" ]] || return 0
  cat >&2 <<EOF
warning: the builder queues list jobs that no longer run here: their rows
were rescued, retried elsewhere, discarded or deleted, so they do not hold
the drain. They were not killed; the restart ends their processes. If a
build container named below still runs afterwards, it is stuck (see the
operator runbook, "hung build container"):
$orphans
EOF
}

# Sends the resume to every builder queue except one the release has paused
# by itself since (Portal.Builder.AutoPause), which is the release's to
# resume. Its :ok says nothing about whether the producers got it.
builder_send_resume() {
  builder_rpc "auto_paused = $builder_auto_paused
  Enum.each($builder_queues, fn queue ->
    if to_string(queue) not in auto_paused,
      do: :ok = Oban.resume_queue(queue: queue, local_only: true)
  end)"
}

# The deploy's resume, confirmed. Oban sends a resume as a pg_notify through
# the repo's pool, and Oban.resume_queue answers :ok even when the pool had
# no connection to send it on (Oban.Notifiers.Postgres ignores the query's
# error). On 2026-11-30 a cleanup's resume went nowhere that way during a
# pool timeout: the marker went with it, the builder sat paused for six
# hours, and every later deploy refused the pause as an operator's. So a
# resume counts only once builder_queues_available, which asks each
# producer and no database, says every queue runs. Until then it is sent
# again every 10 s, for up to NCC_DEPLOY_RESUME_SECONDS (300, checked by
# builder_check_limits before anything pauses). The queues the last answer
# named paused are left in builder_still_paused.
builder_still_paused=
builder_resume() {
  local deadline=$((SECONDS + 10#${NCC_DEPLOY_RESUME_SECONDS:-300})) answer
  while true; do
    answer=''
    if builder_send_resume; then
      answer=$(builder_queues_available) || answer=''
      if [[ ${answer%%$'\n'*} == true ]]; then
        builder_still_paused=''
        return 0
      fi
    fi
    builder_still_paused=$(builder_paused_queues "$answer")
    if ((SECONDS + 10 > deadline)); then
      return 1
    fi
    echo 'warning: the builder queues have not all resumed; sending the resume again in 10 s' >&2
    sleep 10
  done
}

# deploy.sh calls this right after `systemctl restart ncc-portal`: a pause
# lives in the process it was sent to, which is gone, and the new one starts
# its queues running. A failure from here on has nothing to resume.
builder_restarted() {
  builder_paused=false
  builder_activating=false
  builder_keep_paused=false
  builder_unmark_paused
}

builder_cleanup() {
  local result=$?
  trap - EXIT
  if [[ "$builder_paused" == true && "$builder_activating" == true ]]; then
    cat >&2 <<'EOF'
ERROR: the deploy failed while activating the new worker image, after the new
release was installed and migrated. The builder queues stay paused: the
release still running is the old one, and docker-ncc's authz policy denies
its builds. ncc-worker:local exists either way, so the next restart of
ncc-portal starts the new release with an image; that release refuses every
build until its egress check passes. Fix the cause, then restart ncc-portal
and run the deploy again. See the operator runbook.
EOF
    [[ "$result" -ne 0 ]] || result=1
  elif [[ "$builder_paused" == true && "$builder_keep_paused" == true ]]; then
    cat >&2 <<'EOF'
ERROR: the deploy failed before activating the new worker image, and the
builder queues it took over had been left paused by an earlier deploy that
failed while activating. They stay paused, for the reason that deploy left
them so, and so does its marker: the next deploy takes them over again.
EOF
    [[ "$result" -ne 0 ]] || result=1
  elif [[ "$builder_paused" == true ]]; then
    if builder_resume; then
      builder_unmark_paused
    else
      local count still=''
      count=$(printf '%s' "$builder_still_paused" | grep -c . || true)
      [[ $count == 0 ]] || still="$count of "
      cat >&2 <<EOF
ERROR: the builder queues did not resume: the running release still
reports ${still}them paused, or did not answer, after every resume this
deploy sent (each one is a pg_notify through the database pool, and goes
nowhere while the pool has no connection to spare). The pause marker
\$NCC_INSTALL_DIR/builder-paused-by-deploy stays, so the next deploy on
this ncc-portal process takes the pause over and resumes it. To resume
them by hand now, run this as root on this host; it removes the marker
once every builder queue runs, and stops, saying which queue is still
paused, otherwise (run it again then):
EOF
      builder_print_resume_command >&2
      [[ "$result" -ne 0 ]] || result=1
    fi
  fi
  exit "$result"
}

# Every build container runs under runsc, and docker-ncc's authz policy
# denies any other runtime: a daemon whose default is not runsc is not set
# up for this release. Asked before any queue pauses or image moves.
builder_check_runtime() {
  local runtime
  runtime=$(builder_docker info --format '{{.DefaultRuntime}}') || runtime=''
  if [[ "$runtime" != runsc ]]; then
    echo "refusing deployment: the docker daemon at $DOCKER_HOST has default runtime '${runtime:-unknown}', not runsc (see the operator runbook)" >&2
    return 1
  fi
}

# A gVisor sandbox can wedge so that docker cannot kill its container, and
# Portal.Builder.Stop leaves such a container to the host's root build
# reaper (ops/build-reaper.sh). A builder without one keeps it for as long
# as the host runs, holding the build slice's memory and every docker call
# that waits on the container. The reaper is the host configuration's, never
# installed from here. Asked before any queue pauses or image moves.
builder_check_reaper() {
  if ! systemctl is-active -q ncc-build-reaper.timer; then
    cat >&2 <<'EOF'
refusing deployment: ncc-build-reaper.timer is not active on this builder.
Without the build reaper (ops/build-reaper.sh, installed by the host
configuration as /usr/local/libexec/ncc-build-reaper with its service and
timer) a build container docker cannot kill runs until an operator kills
it. Install and enable it, then deploy again. See the operator runbook,
"hung build container".
EOF
    return 1
  fi
  if systemctl is-failed -q ncc-build-reaper.service; then
    cat >&2 <<'EOF'
refusing deployment: ncc-build-reaper.service failed its last run, so it
may protect nothing (exit 3: systemd does not know ncc-builds.slice) or
there is a build container it could not kill. Check:
  journalctl -u ncc-build-reaper.service -n 20
See the operator runbook, "hung build container".
EOF
    return 1
  fi
}

# Every numeric NCC_DEPLOY_* limit a builder deploy reads, checked before
# anything pauses: read later (NCC_DEPLOY_RESUME_SECONDS in the EXIT trap,
# the prune's after the restart), a value bash cannot compute with ends that
# step at once under set -u, with no resume sent and nothing said. Whole
# decimal numbers only, without a leading zero, which bash would read as
# octal (010 is 8 s, 08 an error).
builder_check_limits() {
  local name value
  for name in NCC_DEPLOY_DRAIN_SECONDS NCC_DEPLOY_RESUME_SECONDS \
    NCC_DEPLOY_PRUNE_SECONDS NCC_DEPLOY_PRUNE_TOTAL_SECONDS; do
    value=${!name:-0}
    if [[ ! $value =~ ^(0|[1-9][0-9]*)$ ]]; then
      echo "invalid $name '$value': a whole number of seconds without a leading zero; refusing deployment" >&2
      return 1
    fi
  done
  value=${NCC_DEPLOY_DRAIN_READ_FAILURES:-4}
  if [[ ! $value =~ ^[1-9][0-9]*$ ]]; then
    echo "invalid drain read failure limit: NCC_DEPLOY_DRAIN_READ_FAILURES '$value' must be a whole number from 1, without a leading zero; refusing deployment" >&2
    return 1
  fi
}

builder_prepare() {
  builder_check_limits || return 1
  local timeout=${NCC_DEPLOY_DRAIN_SECONDS:-7500}
  local limit=${NCC_DEPLOY_DRAIN_READ_FAILURES:-4}

  builder_check_runtime || return 1
  builder_check_reaper || return 1

  # Respect an operator's existing pause; never unpause it as a side effect.
  # A pause an earlier run of this flow left on the same ncc-portal process
  # is taken over instead (builder_own_pause): pausing again changes
  # nothing, the drain below still waits for every running job, and this
  # run's cleanup resumes it or leaves it paused by the same rules as a
  # pause of its own. One left while activating stays paused until this run
  # has activated (builder_keep_paused).
  local answer available phase count
  answer=$(builder_queues_available) || answer=''
  available=${answer%%$'\n'*}
  if [[ $available == paused ]] && phase=$(builder_own_pause); then
    echo "builder queues were left paused by an earlier deploy (it was $phase); taking the pause over"
    [[ $phase != activating ]] || builder_keep_paused=true
  elif [[ $available == paused ]]; then
    count=$(builder_paused_queues "$answer" | grep -c . || true)
    cat >&2 <<EOF
builder queues are already paused, and not by an earlier deploy on this ncc-portal process (no current \$NCC_INSTALL_DIR/builder-paused-by-deploy); refusing deployment
builder queues paused here: $count (the command below lists each by name)
A pause an operator made on purpose stands: deploy again once they run.
One nobody meant (left by a deploy older than the marker-first pause, or
made in Oban Web and forgotten) is resumed by running this as root on
this host. It stops, saying which queue is still paused, when one is (the
signal goes through the database pool, and is lost while the pool has no
connection to spare): run it again then. Then deploy again.
EOF
    builder_print_resume_command >&2
    return 1
  elif [[ $available != true ]]; then
    echo 'builder queues are missing or the running release did not answer; refusing deployment' >&2
    return 1
  else
    # Running queues: whatever pause a marker left here has ended (resumed
    # by hand, say, or a resume whose marker removal failed). A marker kept
    # past that would let a later run take over a pause an operator then
    # made on the same process, so it goes.
    builder_unmark_paused
  fi

  # The marker first: a pause this run leaves behind must always carry one,
  # or every later deploy refuses it as an operator's (pause contract, 1).
  # A taken-over pause whose marker cannot be rewritten keeps the old one.
  phase=draining
  [[ $builder_keep_paused != true ]] || phase=activating
  if ! builder_mark_paused "$phase"; then
    echo 'refusing deployment: without the pause marker, a pause this run left behind would refuse every later deploy; this run paused nothing' >&2
    return 1
  fi
  builder_paused=true
  trap builder_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  builder_pause_marked "$phase"

  # A drain question the running release raised on (its pool had no
  # connection to spare, as on 2026-11-30) is asked again at the next poll;
  # NCC_DEPLOY_DRAIN_READ_FAILURES (4) in a row end the drain, and the
  # cleanup resumes. A release with Portal.BuilderDrain's retry retries the
  # read itself first, for up to 30 s.
  local deadline=$((SECONDS + timeout)) failures=0
  local drained orphans unpaused
  while true; do
    if answer=$(builder_queues_drained); then
      failures=0
      drained=${answer%%$'\n'*}
      orphans=$(printf '%s\n' "$answer" | grep '^orphan ' || true)
      unpaused=$(printf '%s\n' "$answer" | sed -n 's/^unpaused //p')
      if [[ "$drained" == true ]]; then
        builder_report_orphans "$orphans"
        echo 'builder queues are paused and active jobs have finished'
        return 0
      fi
      if [[ "$drained" != false ]]; then
        echo 'builder did not drain; leaving the running release in place' >&2
        return 1
      fi
      # A pause that went nowhere (Oban sends it through the same pool), or
      # a process systemd started after ncc-portal crashed, whose queues
      # run: the pause is sent again, and the marker names the process it
      # reaches. Pausing a paused queue changes nothing.
      if [[ -n $unpaused ]]; then
        count=$(printf '%s\n' "$unpaused" | grep -c .)
        echo "builder queues still running: $count; sending the pause again"
        builder_pause_marked "$phase"
      fi
    else
      failures=$((failures + 1))
      if ((failures >= limit)); then
        echo "the running release did not answer the drain question $failures times in a row; leaving the running release in place" >&2
        return 1
      fi
      echo "warning: the running release did not answer the drain question ($failures of $limit in a row); asking again" >&2
    fi
    if ((SECONDS >= deadline)); then
      echo 'builder did not drain; leaving the running release in place' >&2
      return 1
    fi
    echo 'waiting for active builder jobs to finish'
    sleep 15
  done
}

# The worker image deploy.yml's image jobs push for every main commit, tagged
# with the commit's sha. Every host that pulls it gets the same image ID, and the build
# cache is keyed by that ID (`Portal.Builder.cache_slug/1`): only hosts on the
# same ID share entries through the L2 bucket. A locally built image gets an ID
# of its own on every host. `NCC_WORKER_FROM_REGISTRY=0` builds locally always.
builder_registry_image=${NCC_WORKER_REGISTRY:-ghcr.io/tomhoenderdos/ncc-worker}

builder_pull_worker_image() {
  local sha
  sha=$(git -C "$builder_src" rev-parse HEAD) || return 1
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
  builder_docker pull -q "$builder_registry_image:$sha" >/dev/null || return 1
  builder_docker tag "$builder_registry_image:$sha" ncc-worker:deploy || return 1
  echo "worker image: $builder_registry_image:$sha"
}

# The toolchain images the same jobs push, one manifest list per toolchain
# tag in the Makefile's TOOLCHAIN_IMAGES: the live `<repo>:<name>` is pulled
# as `$builder_toolchain_registry:<name>-<sha>`. Trusted the way the worker
# image's `:<sha>` is: deploy.yml's manifest job moves that tag only onto a
# list it has checked names exactly the two images its own builds pushed.
# `NCC_TOOLCHAIN_FROM_REGISTRY=0` skips the pull.
builder_toolchain_registry=${NCC_TOOLCHAIN_REGISTRY:-ghcr.io/tomhoenderdos/ncc-worker-toolchain}

# All or nothing: the caller falls back for every image if one is missing.
# A tag an earlier image already got stays, and is overwritten by the
# fallback's build or replaced by the next pull.
builder_pull_toolchain_images() {
  local sha tags tag remote label
  sha=$(git -C "$builder_src" rev-parse HEAD) || return 1
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
  tags=$(builder_toolchain_tags) || return 1
  for tag in $tags; do
    remote="$builder_toolchain_registry:${tag##*:}-$sha"
    builder_docker pull -q "$remote" >/dev/null || return 1
    # The label deploy.yml's build sets: a tag that names another commit's
    # image is treated as no image at all.
    label=$(builder_docker image inspect \
      --format '{{ index .Config.Labels "ncc.commit" }}' "$remote") || return 1
    if [[ $label != "$sha" ]]; then
      echo "toolchain image: $remote is labelled for commit '${label:-unknown}', not $sha" >&2
      return 1
    fi
    builder_docker tag "$remote" "$tag-deploy" || return 1
    echo "toolchain image: $remote"
  done
}

builder_build_image() {
  # A candidate tag either way. Existing jobs and failed builds retain the live
  # tag. The registry image for this commit exists only once deploy.yml's image
  # jobs have pushed it, which starts as soon as `test` passes (not after CI's
  # own deploy; CI's builder deploy waits for those jobs, ops/wait-for-images.sh);
  # until then this host builds its own and shares no build cache entries with
  # the others.
  if [[ ${NCC_WORKER_FROM_REGISTRY:-1} == 1 ]] && builder_pull_worker_image; then
    :
  else
    echo 'worker image: no registry image for this commit; building locally, so this host shares no build cache entries' >&2
    make build WORKER_IMAGE=ncc-worker:deploy
  fi
  # The same for every toolchain image: `<tag>-deploy` beside the live `<tag>`,
  # pulled from the registry first. A failure here stops the deploy before any
  # tag moves, like the main image.
  #
  # Without a registry image the fallback depends on the host. One whose
  # docker cannot run a Dockerfile's RUN steps (BuildKit under gVisor, where
  # every dpkg install fails) cannot build them: with
  # `NCC_TOOLCHAIN_PREBUILT=1` (ncc-deploy.env) it only checks that each one
  # was built elsewhere on the same architecture and `docker load`ed under
  # its `<tag>-deploy` name before the deploy. Every other host builds them.
  if [[ ${NCC_TOOLCHAIN_FROM_REGISTRY:-1} == 1 ]] && builder_pull_toolchain_images; then
    :
  elif [[ ${NCC_TOOLCHAIN_PREBUILT:-0} == 1 ]]; then
    echo 'toolchain images: no registry image for this commit; checking for prebuilt ones' >&2
    builder_check_prebuilt_toolchains
  else
    echo 'toolchain images: no registry image for this commit; building locally' >&2
    make build-toolchains TOOLCHAIN_SUFFIX=-deploy
  fi
}

# A prebuilt image must carry the `ncc.commit` label of the commit being
# deployed (`make build-toolchains` and deploy.yml set it), so an image an
# earlier deploy left under `<tag>-deploy` never passes for this one.
builder_check_prebuilt_toolchains() {
  local sha tag label
  sha=$(git -C "$builder_src" rev-parse HEAD) || return 1
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
  while read -r tag; do
    [[ -n $tag ]] || continue
    if ! label=$(builder_docker image inspect \
      --format '{{ index .Config.Labels "ncc.commit" }}' "$tag-deploy" 2>/dev/null); then
      echo "NCC_TOOLCHAIN_PREBUILT=1 and no registry image, but $tag-deploy is not loaded on this host; load the prebuilt image first" >&2
      return 1
    fi
    if [[ $label != "$sha" ]]; then
      echo "NCC_TOOLCHAIN_PREBUILT=1 and no registry image, but $tag-deploy was built for commit '${label:-unknown}', not $sha; load one built from this commit (make build-toolchains labels it)" >&2
      return 1
    fi
    echo "toolchain image: prebuilt $tag-deploy for $sha"
  done < <(builder_toolchain_tags)
}

# The live toolchain tags, one per line, from the Makefile's TOOLCHAIN_IMAGES.
builder_toolchain_tags() {
  make -s toolchain-tags
}

# On the daemon DOCKER_HOST names, as root: the portal's mTLS identity may not
# load or tag an image.
builder_docker() {
  docker "$@"
}

# Fills the Nerves cache with what the template resolves on the image just
# activated, before the restart lets the first build run (isolation spec,
# section 1). Through the new release's `eval`, so the warm container gets
# exactly the argv every build gets (Portal.Builder), not a copy of it here.
# Bounded at an hour, inside the deploy job's own limit. Never fatal: a run
# that fails before the one-time wipe finishes leaves the cache's old,
# untrusted entries in place and its trust marker unwritten, so the next
# deploy wipes and warms again; one that fails after it leaves builds
# extracting what they miss, which Portal.Workers.WarmNerves then fills.
# A timeout (124) kills the eval BEAM and with it Portal.Builder's own wall
# clock, while `docker run --rm` goes on writing the cache with nothing left
# to stop it, and its ncc- name keeps Portal.Workers.Sweep from evicting;
# builder_kill_warm stops it.
# The warm container is a build container, so it runs as the portal's builds
# do: on docker-ncc's mTLS listener, where the authz policy holds it to runsc,
# never on the root socket. The eval runs under sudo, outside the ncc-portal
# unit whose NixOS environment sets that identity, so it is set here, after
# portal.env, which must not override it.
builder_warm_nerves() {
  local status=0
  sudo -u ncc bash -c '
    set -euo pipefail
    cd "$1"
    set -a
    . "$2"
    set +a
    export DOCKER_HOST=tcp://127.0.0.1:2376 DOCKER_TLS_VERIFY=1 DOCKER_CERT_PATH=/etc/ncc/docker-tls
    exec timeout 60m "$3" eval "$4"
  ' -- "$builder_portal_workdir" "$builder_portal_env" "$builder_portal_bin" \
    'case Portal.NervesCache.deploy_warm() do
    :ok ->
      :ok

    error ->
      IO.puts(:stderr, inspect(error))
      System.halt(1)
  end' || status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      builder_kill_warm
    fi
    echo 'warning: deploy-time Nerves cache warm failed; the cache may still hold untrusted entries, and the warm will be retried next deploy' >&2
  fi
}

# Portal.Builder names a warm's container ncc-warm_nerves-<ms>
# (Portal.NervesCache.deploy_warm/1, container_name/1).
builder_kill_warm() {
  local ids
  ids=$(builder_docker ps -q --filter 'name=^ncc-warm_nerves-') || ids=''
  if [ -n "$ids" ]; then
    # One id per line; word splitting is what passes them as arguments.
    # shellcheck disable=SC2086
    builder_docker kill $ids >/dev/null || echo 'warning: could not kill the timed-out warm container' >&2
  fi
}

# Succeeds when both tags are images of the commit being deployed, by their
# `ncc.commit` label (make build, make build-toolchains and deploy.yml set
# it). Not by image ID: a rebuild of the same commit (a failed pull, then
# `make build`) gets an ID of its own, and the live tag would look like the
# old release's image and be moved to previous. An image without the label,
# or with another commit's (or a `-dirty` one), counts as different, so the
# live tag moves to previous as it always did.
builder_same_commit() {
  local sha a b
  sha=$(git -C "$builder_src" rev-parse HEAD 2>/dev/null) || return 1
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
  a=$(builder_docker image inspect --format '{{ index .Config.Labels "ncc.commit" }}' "$1" 2>/dev/null) || return 1
  b=$(builder_docker image inspect --format '{{ index .Config.Labels "ncc.commit" }}' "$2" 2>/dev/null) || return 1
  [[ $a == "$sha" && $b == "$sha" ]]
}

# The marker's phase rewrites below are best effort: the marker exists since
# builder_prepare, and only its phase would be stale.
builder_activate_image() {
  builder_activating=true
  builder_mark_paused activating || true
  local tags tag
  tags=$(builder_toolchain_tags)
  # Check every candidate before moving any tag, so a missing one leaves all
  # the live tags where they were.
  builder_docker image inspect ncc-worker:deploy >/dev/null
  for tag in $tags; do
    builder_docker image inspect "$tag-deploy" >/dev/null
  done
  # The first deploy on a new build daemon finds no live image, so there is
  # no previous to keep. The candidate becomes live before the egress check:
  # the new release is installed already, and if the check fails, the next
  # restart still starts it with an image to build with.
  # Space-separated, so an empty list is still set under bash 3's nounset.
  local fresh=' '
  if ! builder_docker image inspect ncc-worker:local >/dev/null 2>&1; then
    builder_docker tag ncc-worker:deploy ncc-worker:local
    fresh+='ncc-worker:local '
  fi
  for tag in $tags; do
    # A toolchain added in this deploy has no live tag yet, so no previous.
    if ! builder_docker image inspect "$tag" >/dev/null 2>&1; then
      builder_docker tag "$tag-deploy" "$tag"
      fresh+="$tag "
    fi
  done
  builder_check_egress || return 1
  # A live tag already on this commit's image was activated by an earlier
  # run of this deploy that failed later on: moving it to previous would
  # replace the rollback image with this commit's own.
  if [[ $fresh != *" ncc-worker:local "* ]] &&
    ! builder_same_commit ncc-worker:local ncc-worker:deploy; then
    builder_docker tag ncc-worker:local ncc-worker:previous
    builder_docker tag ncc-worker:deploy ncc-worker:local
  fi
  for tag in $tags; do
    if [[ $fresh != *" $tag "* ]] && ! builder_same_commit "$tag" "$tag-deploy"; then
      builder_docker tag "$tag" "$tag-previous"
      builder_docker tag "$tag-deploy" "$tag"
    fi
  done
  # The live tags have moved; warm the cache on the image builds will now use.
  builder_warm_nerves
  builder_activating=false
  builder_keep_paused=false
  builder_mark_paused draining || true
}

# Both registries get a fresh tag on every deploy that pulls an image, and
# nothing removed the old ones: a builder left with ten `ghcr.io/.../ncc-
# worker:<sha>` tags filled its disk, and its builds then deferred for "not
# enough disk" for a day. Called once the new release serves (deploy.sh,
# after the restart; set -e there means a failed activation never reaches
# this), it drops every registry-named tag of both repos except the one now
# live and the one kept for rollback, compared by image ID so a tag that
# still points to a kept image survives even under its registry name. It
# only ever lists and removes tags of $builder_registry_image and
# $builder_toolchain_registry: a local `ncc-worker:*` tag (live, candidate
# or previous) is a different repository locally and is never touched, and
# no other repository is either. Never fails the deploy: a removal error, a
# call that timed out, or docker refusing a listing, is logged and ignored.
builder_prune_old_images() {
  local keep=' ' tag live repo entries image_id
  builder_prune_stuck=false
  builder_prune_deadline=$((SECONDS + ${NCC_DEPLOY_PRUNE_TOTAL_SECONDS:-600}))

  for live in ncc-worker:local ncc-worker:previous; do
    builder_prune_docker image inspect --format '{{.Id}}' "$live" || continue
    keep+="$builder_prune_out "
  done
  for tag in $(builder_toolchain_tags); do
    for live in "$tag" "$tag-previous"; do
      builder_prune_docker image inspect --format '{{.Id}}' "$live" || continue
      keep+="$builder_prune_out "
    done
  done

  for repo in "$builder_registry_image" "$builder_toolchain_registry"; do
    builder_prune_docker images --no-trunc "$repo" \
      --format '{{.Repository}}:{{.Tag}} {{.ID}}' || continue
    entries=$builder_prune_out
    while read -r tag image_id; do
      [[ -n $tag ]] || continue
      case $keep in
        *" $image_id "*) continue ;;
      esac
      if builder_prune_docker rmi "$tag"; then
        echo "pruned old registry image: $tag"
      else
        echo "warning: could not prune old registry image $tag" >&2
      fi
    done <<<"$entries"
  done

  builder_prune_docker image prune -f ||
    echo 'warning: docker image prune failed' >&2
  return 0
}

# One docker call of the prune, its output in builder_prune_out. Bounded: on
# 2026-11-29 a `docker rmi` of an old tag never returned, and the deploy sat
# in it for 2 h 16 min. A call that times out (124; 137 once -k kills it)
# fails like any other, and every later call of the prune then fails at
# once: a daemon that stopped answering one call is no quicker with the
# next. The whole prune has 10 min, so a daemon slow on every call does not
# hold the deploy lock for long either; past them, the rest is skipped the
# same way. NCC_DEPLOY_PRUNE_SECONDS and NCC_DEPLOY_PRUNE_TOTAL_SECONDS are
# for the tests.
builder_prune_docker() {
  local status=0 limit=${NCC_DEPLOY_PRUNE_SECONDS:-120} left=$((builder_prune_deadline - SECONDS))
  builder_prune_out=
  [[ $builder_prune_stuck == false ]] || return 124
  if ((left <= 0)); then
    builder_prune_stuck=true
    echo "warning: the image prune used up its ${NCC_DEPLOY_PRUNE_TOTAL_SECONDS:-600}s; the rest of the prune is skipped" >&2
    return 124
  fi
  ((left >= limit)) || limit=$left
  builder_prune_out=$(timeout -k 10 "$limit" docker "$@" 2>/dev/null) || status=$?
  if ((status == 124 || status == 137)); then
    builder_prune_stuck=true
    echo "warning: docker $1 gave no answer within ${limit}s; the rest of the prune is skipped" >&2
  fi
  return "$status"
}
