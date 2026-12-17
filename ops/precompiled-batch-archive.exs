# Off-host archive of the portal's signed batches, for detection: a batch
# signed with a stolen or revoked key, a served root that is not committed, a
# signing key list naming a key nobody expected, a sequence pushed far ahead.
# Run it hourly on a machine that runs no portal node, with an up-to-date
# clone of this repository (`git pull --ff-only` first):
#
#   elixir ops/precompiled-batch-archive.exs fetch --source URL \
#     --roots-dir CLONE/apps/portal/priv/precompiled/roots --archive DIR \
#     [--expected-keys FILE] [--packages-api URL]
#   elixir ops/precompiled-batch-archive.exs check --roots-dir DIR --batch FILE \
#     [--root FILE] [--list FILE] [--expected-keys FILE] [--archive DIR] [--now ISO]
#
# The checks follow the newest committed root. Under a tiered root (an
# intermediate role) `fetch` also gets <source>/keys/signing.json, which
# must verify under that root's intermediate keys and pass the client's list
# rules; its active keys must equal --expected-keys (default
# <roots-dir>/../signing-keys.expected: one keyid per line, `#` comments),
# and the batch must verify, with the batch prefix, under a key the list
# marks active that the root does not name. Every other signature on the
# batch is reported. Under a legacy root (a batch role) the batch must
# verify under the root's batch role, unprefixed.
#
# --expect-extra-keyid HEX (repeatable, both commands; legacy roots only): a
# keyid expected to co-sign batches while a batch key is being replaced;
# its signature is not reported. Drop it once the replacement is done.
#
# --packages-api URL (fetch): for each package whose manifest sha changed
# since the last run, GET <URL>/<name> and compare its newest run id; a sha
# that changed while the run id did not is a warning (the archive reads both
# from one origin, so it can raise suspicion, never clear it). State in
# <archive>/runs.json. It runs after the findings are logged and printed:
# at most 100 lookups and 5 minutes a run, the least recently tried
# package first, so a stalled lookup goes to the back; an unread package
# with a run id is compared again on the next run.
#
# `fetch` keeps the batch as <archive>/<sequence>.json and a verified list as
# <archive>/lists/<version>.json (never replacing other bytes) and appends
# one line to <archive>/log (a second one for the heuristic's warnings).
# A kept list version more than 2 above the newest kept one is a finding.
# Each request gets 60 s; a 200 body stops at its cap, any other answer is
# read whole within those 60 s. It detects; it prevents nothing.
# Exit 0 clean (warnings on stderr), 1 with findings (one line each on
# stderr), 64 usage.

System.put_env("PRECOMPILED_ROOT_LIB", "1")
Code.require_file("precompiled-root.exs", __DIR__)
System.delete_env("PRECOMPILED_ROOT_LIB")

defmodule PrecompiledBatchArchive do
  @slot_seconds 900
  @slack 4
  @stall_seconds 7200
  @skew_seconds 300
  @max_lifetime_seconds 24 * 3600 + 60
  # Fetch caps; the batch cap is above the client's so an oversize batch is reported.
  @max_bytes 16 * 1_048_576
  @max_root_bytes 1_048_576
  @max_package_bytes 1_048_576
  @max_batch_bytes 8_388_608
  @max_list_bytes 65_536
  @max_list_keys 32
  @max_list_version 9_223_372_036_854_775_807
  @max_list_ahead 35 * 86_400
  @max_signatures 16
  @max_package_fetches 100
  @max_run_id_bytes 128
  @max_json_int 9_007_199_254_740_991
  @fetch_seconds 60
  @heuristic_seconds 300
  @line ~r/\A(\S+) seq=(\d+) /
  @package ~r/\A[a-z][a-z0-9_]*\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/
  @list_file ~r/\A(0|[1-9][0-9]{0,18})\.json\z/
  @known_types ~w(ed25519 ecdsa-p256-sha256)

  @doc false
  def committed(dir, now) do
    with {:ok, entries} <- PrecompiledRoot.load_dir(dir) do
      case PrecompiledRoot.fold(entries, now) do
        {:ok, _lines, final} ->
          {v, bytes, _env} = List.last(entries)
          {:ok, {v, bytes, final}}

        {:error, lines} ->
          {:error, "the committed chain does not verify: " <> List.last(lines)}
      end
    end
  end

  # `expected`: the keyids signing-keys.expected names, nil when none was read.
  def findings(snap, committed, state, expected_extra \\ [], expected \\ nil),
    do: evaluate(snap, committed, state, expected_extra, expected).findings

  @doc false
  # Findings, and what verified: the batch's well-formed manifests and the list.
  def evaluate(snap, {v, committed_bytes, root}, state, expected_extra, expected) do
    result =
      case PrecompiledRoot.shape(root) do
        :tiered -> tiered(snap, v, root, state, expected)
        _legacy -> legacy(snap, v, root, state, expected_extra)
      end

    %{
      result
      | findings: root_findings(Map.get(snap, :root), v, committed_bytes) ++ result.findings
    }
  end

  defp legacy(%{batch: bytes, now: now}, v, root, state, expected_extra) do
    {fs, payload} = legacy_batch(bytes, root, v, expected_extra)
    {pfs, manifests} = payload_part(payload, now, state)
    %{findings: fs ++ pfs, manifests: manifests, list: nil}
  end

  defp tiered(%{batch: bytes, now: now} = snap, v, root, state, expected) do
    {list_fs, list} = list_findings(Map.get(snap, :list), root, v, now)
    keys = if list, do: usable_keys(list.keys, root), else: %{}
    diff = if list, do: expected_findings(list.keys, expected), else: []
    {batch_fs, payload} = tiered_batch(bytes, keys)
    {pfs, manifests} = payload_part(payload, now, state)

    %{
      findings: list_fs ++ diff ++ batch_fs ++ pfs,
      manifests: manifests,
      list: list && {list.version, list.bytes}
    }
  end

  defp root_findings(nil, _v, _bytes), do: []
  defp root_findings(bytes, _v, bytes), do: []

  defp root_findings(served, v, _committed) do
    served_version =
      with {:ok, %{"payload" => p}} <- PrecompiledRoot.decode(served),
           {:ok, payload} <- Base.url_decode64(p, padding: false),
           {:ok, %{"version" => n}} when is_integer(n) <- PrecompiledRoot.decode(payload) do
        n
      else
        _ -> nil
      end

    cond do
      is_integer(served_version) and served_version > v ->
        [
          "served root.json is version #{served_version}, newer than the newest committed root v#{v}: a root that is not in git"
        ]

      true ->
        [
          "served root.json (version #{inspect(served_version)}) is not the newest committed root v#{v}"
        ]
    end
  end

  # --- the legacy era: the root's batch role, unprefixed

  defp legacy_batch(bytes, root, v, expected_extra) do
    {:ok, {keys, t}} = PrecompiledRoot.role_keys(root, "batch")

    case PrecompiledRoot.decode(bytes) do
      {:ok, %{"signatures" => sigs} = env} when is_list(sigs) ->
        unexpected =
          for id <- signer_ids(sigs),
              not Map.has_key?(keys, id),
              id not in expected_extra,
              do:
                "batch signed also by keyid #{safe_id(id)}, which root v#{v}'s batch role does not name"

        # A pre-1.0 client has no signature cap: padding must not hide a signer.
        padded =
          if length(sigs) > @max_signatures,
            do: [
              "batch.json carries #{length(sigs)} signature entries, more than #{@max_signatures}; " <>
                "signers past the #{@max_signatures + 1}th are not listed"
            ],
            else: []

        case PrecompiledRoot.verify(env, keys, t) do
          {:ok, payload} ->
            {padded ++ unexpected, payload}

          _ ->
            {["batch.json does not verify under root v#{v}'s batch role" | padded ++ unexpected],
             nil}
        end

      _ ->
        {["batch.json is not an envelope"], nil}
    end
  end

  # The keyids of the first entries only: a hostile batch may carry millions.
  defp signer_ids(sigs) do
    sigs
    |> Enum.take(@max_signatures + 1)
    |> Enum.flat_map(fn
      %{"keyid" => id} -> [id]
      _ -> []
    end)
    |> Enum.uniq()
  end

  # --- the tiered era: the served signing key list

  defp list_findings(list, root, v, now) do
    case verified_list(list, root) do
      {:ok, parsed} ->
        {list_rules(parsed, root, now), parsed}

      {:error, why} ->
        {["signing key list does not verify under the committed root v#{v}: #{why}"], nil}
    end
  end

  defp verified_list(nil, _root), do: {:error, "no list was served or given"}
  defp verified_list({:error, why}, _root), do: {:error, why}

  defp verified_list(bytes, _root) when byte_size(bytes) > @max_list_bytes,
    do: {:error, "it exceeds #{@max_list_bytes} bytes"}

  defp verified_list(bytes, root) do
    with {:ok, %{} = env} <- PrecompiledRoot.decode(bytes),
         {:ok, {keys, t}} <- PrecompiledRoot.own_keys(root, "intermediate"),
         {:ok, payload, _ids} <-
           PrecompiledRoot.verify_prefixed(env, PrecompiledRoot.prefix(:signing_keys), keys, t) do
      parse_list(payload, bytes)
    else
      {:error, :too_many_signatures} -> {:error, "more than 16 signature entries"}
      {:error, :below_threshold} -> {:error, "not signed to its intermediate role's threshold"}
      _ -> {:error, "it is not a signed envelope"}
    end
  end

  # As the client: a known key type must carry a key that gives its keyid.
  defp parse_list(payload, bytes) do
    with {:ok, %{"version" => ver, "issued" => i, "expires" => e, "keys" => keys}}
         when is_integer(ver) and ver >= 0 and is_map(keys) <- PrecompiledRoot.decode(payload),
         true <- ver <= @max_list_version || {:error, "its version is too large"},
         true <- map_size(keys) <= @max_list_keys || {:error, "it lists more than 32 keys"},
         {:ok, issued} <- PrecompiledRoot.instant(i),
         {:ok, expires} <- PrecompiledRoot.instant(e),
         :ok <- keys_well_formed(keys) do
      {:ok, %{version: ver, issued: issued, expires: expires, keys: keys, bytes: bytes}}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "its payload is malformed"}
    end
  end

  defp keys_well_formed(keys) do
    Enum.find_value(keys, :ok, fn
      {id, %{"type" => t} = entry} when t in @known_types ->
        if PrecompiledRoot.from_entry(entry, id) == :error,
          do: {:error, "key #{safe_id(id)} does not give its keyid"}

      {_id, %{}} ->
        nil

      {id, _entry} ->
        {:error, "key #{safe_id(id)} is not an object"}
    end)
  end

  # Exact instants, as the client compares them.
  defp list_rules(list, root, now) do
    min = PrecompiledRoot.min_version(root)
    ahead = DateTime.add(now, @max_list_ahead)

    Enum.reject(
      [
        list.version < min &&
          "signing key list version #{list.version} is below the committed root's min_signing_keys_version #{min}",
        after?(list.issued, DateTime.add(now, @skew_seconds)) &&
          "signing key list version #{list.version} is issued in the future (#{iso(list.issued)})",
        not after?(list.expires, now) &&
          "signing key list version #{list.version} expired at #{iso(list.expires)}",
        (after?(list.expires, ahead) or
           after?(list.expires, DateTime.add(list.issued, @max_list_ahead))) &&
          "signing key list version #{list.version} expires too far ahead (#{iso(list.expires)})"
      ],
      &(&1 == false)
    )
  end

  defp after?(a, b), do: DateTime.compare(a, b) == :gt
  defp iso(dt), do: DateTime.to_iso8601(dt)

  # As the client: active, a known type with its own key, and no role of the root names it.
  defp usable_keys(keys, root) do
    named = PrecompiledRoot.keyids(root)

    for {id, %{"status" => "active"} = entry} <- keys,
        id not in named,
        {:ok, key} <- [PrecompiledRoot.from_entry(entry, id)],
        into: %{},
        do: {id, key}
  end

  defp expected_findings(_keys, nil),
    do: ["signing-keys.expected was not read: the list's active keys are unchecked"]

  # Every entry marked active counts, usable or not: any change is reported.
  defp expected_findings(keys, expected) do
    active = for {id, %{"status" => "active"}} <- keys, do: id
    added = Enum.sort(active -- expected)
    missing = Enum.sort(Enum.uniq(expected) -- active)

    if added == [] and missing == [],
      do: [],
      else: [
        "signing key list active keys differ from signing-keys.expected: " <>
          "+#{Enum.map_join(added, ",", &safe_id/1)} -#{Enum.map_join(missing, ",", &safe_id/1)}"
      ]
  end

  defp tiered_batch(bytes, _keys) when byte_size(bytes) > @max_batch_bytes,
    do: {["batch.json is #{byte_size(bytes)} bytes, over the 8 MiB a client reads"], nil}

  defp tiered_batch(bytes, keys) do
    case PrecompiledRoot.decode(bytes) do
      {:ok, %{"signatures" => sigs} = env} when is_list(sigs) ->
        others =
          for id <- signer_ids(sigs),
              not (is_binary(id) and Map.has_key?(keys, id)),
              do:
                "batch signed also by keyid #{safe_id(id)}, which is not an active key of the served signing key list"

        case PrecompiledRoot.verify_prefixed(env, PrecompiledRoot.prefix(:batch), keys, 1) do
          {:ok, payload, _ids} ->
            {others, payload}

          {:error, :too_many_signatures} ->
            {[
               "batch not signed by an active key of the served list: more than 16 signature entries"
             ], nil}

          _ ->
            {["batch not signed by an active key of the served list" | others], nil}
        end

      _ ->
        {["batch.json is not an envelope"], nil}
    end
  end

  # --- the verified payload

  defp payload_part(nil, _now, _state), do: {[], nil}

  defp payload_part(payload, now, state) do
    {mfs, manifests} = manifest_findings(payload)
    {payload_findings(payload, now, state) ++ mfs, manifests}
  end

  # Names and shas of the client's shape; any other is reported, never used.
  defp manifest_findings(payload) do
    case PrecompiledRoot.decode(payload) do
      {:ok, %{"manifests" => %{} = m}} ->
        good = for {n, sha} <- m, package?(n), hex64?(sha), into: %{}, do: {n, sha}

        case map_size(m) - map_size(good) do
          0 -> {[], good}
          1 -> {["batch manifests carry 1 entry with a malformed package name or sha"], good}
          n -> {["batch manifests carry #{n} entries with a malformed package name or sha"], good}
        end

      _ ->
        {["batch payload manifests is not an object"], nil}
    end
  end

  defp package?(name), do: is_binary(name) and Regex.match?(@package, name)
  defp hex64?(s), do: is_binary(s) and Regex.match?(@hex64, s)

  # Fetched keyids are printed only when they are 64 hex digits.
  defp safe_id(id) do
    if hex64?(id),
      do: id,
      else:
        "(malformed #{String.slice(PrecompiledRoot.sha256(:erlang.term_to_binary(id)), 0, 16)})"
  end

  defp payload_findings(payload, now, state) do
    with {:ok, %{"sequence" => seq, "issued" => i, "expires" => e}} when is_integer(seq) <-
           PrecompiledRoot.decode(payload),
         {:ok, issued} <- PrecompiledRoot.instant(i),
         {:ok, expires} <- PrecompiledRoot.instant(e) do
      dates =
        Enum.reject(
          [
            DateTime.diff(issued, now) > @skew_seconds &&
              "batch #{seq} is issued in the future (#{iso(issued)})",
            DateTime.diff(expires, issued) > @max_lifetime_seconds &&
              "batch #{seq} lives #{DateTime.diff(expires, issued)} s, more than 24 hours"
          ],
          &(&1 == false)
        )

      dates ++ sequence_findings(seq, now, state)
    else
      _ -> ["batch payload lacks sequence, issued or expires"]
    end
  end

  defp sequence_findings(_seq, _now, nil), do: []

  defp sequence_findings(seq, now, %{sequence: last, at: at}) do
    elapsed = max(DateTime.diff(now, at), 0)

    cond do
      seq < last ->
        ["sequence regression: #{seq} after #{last}"]

      seq == last and elapsed > @stall_seconds ->
        ["no new batch in #{div(elapsed, 60)} minutes (still #{seq})"]

      seq - last > div(elapsed, @slot_seconds) + @slack ->
        ["sequence jumped by #{seq - last} in #{elapsed} s"]

      true ->
        []
    end
  end

  # --- expected keys

  def expected_keys(path) do
    with {:ok, text} <- PrecompiledRoot.read_doc(path) do
      text
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, fn {line, n}, {:ok, acc} -> expected_line(line, n, acc) end)
      |> case do
        {:ok, ids} -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
        {:error, n} -> {:error, "#{path} line #{n} is not a keyid of 64 lowercase hex digits"}
      end
    end
  end

  defp expected_line(line, n, acc) do
    case line |> String.split("#", parts: 2) |> hd() |> String.trim() do
      "" -> {:cont, {:ok, acc}}
      id -> if hex64?(id), do: {:cont, {:ok, [id | acc]}}, else: {:halt, {:error, n}}
    end
  end

  # --- the run-id heuristic

  def run_id_warnings(before, now) do
    for {name, {sha, run}} <- Enum.sort(now),
        {old_sha, old_run} <- [Map.get(before, name)],
        old_sha != sha and run != nil and run == old_run,
        do:
          "warning: #{name} manifest changed but its newest run id did not (same origin; suspicion only)"
  end

  # The one run id every system of `name` names in a /api/packages/:name document.
  def run_id_of(body, name) do
    with {:ok, %{"packages" => %{} = packages}} <- PrecompiledRoot.decode(body),
         %{"systems" => %{} = systems} <- Map.get(packages, name),
         [id] <- system_run_ids(systems) do
      id
    else
      _ -> nil
    end
  end

  defp system_run_ids(systems),
    do: for({_key, %{"run_id" => id}} <- systems, run_id?(id), uniq: true, do: id)

  defp run_id?(id) when is_integer(id), do: true

  defp run_id?(id) when is_binary(id),
    do: byte_size(id) <= @max_run_id_bytes and id =~ ~r/\A[ -~]+\z/

  defp run_id?(_id), do: false

  # runs.json: name => [sha, run id or null] or [sha, run, last attempt in unix seconds].
  def load_runs(archive) do
    for {name, [sha, run | rest]} <- runs_doc(archive),
        length(rest) <= 1,
        package?(name),
        hex64?(sha),
        into: %{},
        do: {name, {sha, if(run_id?(run), do: run)}}
  end

  @doc false
  def load_tried(archive) do
    for {name, [_sha, _run, at]} <- runs_doc(archive),
        package?(name),
        is_integer(at) and at >= 0 and at <= @max_json_int,
        into: %{},
        do: {name, at}
  end

  defp runs_doc(archive) do
    with {:ok, bytes} <- read_capped(Path.join(archive, "runs.json"), @max_bytes),
         {:ok, %{} = m} <- PrecompiledRoot.decode(bytes) do
      m
    else
      _ -> %{}
    end
  end

  def save_runs(archive, state, tried \\ %{}) do
    File.mkdir_p!(archive)
    path = Path.join(archive, "runs.json")

    doc =
      Map.new(state, fn {name, {sha, run}} ->
        entry = [sha, if(run == nil, do: :null, else: run)]
        {name, if(tried[name], do: entry ++ [tried[name]], else: entry)}
      end)

    File.write!(path <> ".tmp", PrecompiledRoot.encode(doc))
    File.rename!(path <> ".tmp", path)
  end

  @doc false
  # Packages to look up, the least recently tried first (then changed before
  # unknown): at most 100 GETs, none after `deadline`. A stalled one goes to the
  # back. An unread package keeps its old entry only while that has a run id.
  def heuristic(nil, _archive, _api, _deadline), do: []
  def heuristic(_manifests, _archive, nil, _deadline), do: []

  def heuristic(manifests, archive, api, deadline) do
    before = load_runs(archive)
    tried = load_tried(archive)
    at = System.os_time(:second)

    queue =
      manifests
      |> Enum.reject(fn {n, sha} -> match?({^sha, run} when run != nil, before[n]) end)
      |> Enum.sort_by(fn {n, sha} ->
        changed = before[n] != nil and elem(before[n], 0) != sha
        {Map.get(tried, n, 0), not changed, n}
      end)
      |> Enum.take(@max_package_fetches)

    {fetched, attempted} =
      Enum.reduce_while(queue, {%{}, []}, fn {n, _sha}, {acc, names} ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: {:halt, {acc, names}},
          else: {:cont, {lookup(acc, n, fetch_run_id(api, n, deadline)), [n | names]}}
      end)

    now =
      Map.new(manifests, fn {n, sha} ->
        cond do
          Map.has_key?(fetched, n) -> {n, {sha, fetched[n]}}
          match?({_, run} when run != nil, before[n]) -> {n, before[n]}
          true -> {n, {sha, nil}}
        end
      end)

    tried = tried |> Map.take(Map.keys(manifests)) |> Map.merge(Map.new(attempted, &{&1, at}))
    save_runs(archive, now, tried)
    run_id_warnings(before, now)
  end

  defp lookup(acc, name, {:ok, run}), do: Map.put(acc, name, run)
  defp lookup(acc, _name, :error), do: acc

  defp fetch_run_id(api, name, deadline) do
    case http_get(api <> "/" <> name, @max_package_bytes, deadline) do
      {:ok, body} -> {:ok, run_id_of(body, name)}
      _ -> :error
    end
  end

  # --- the archive

  def store(archive, seq, bytes) do
    File.mkdir_p!(archive)
    path = Path.join(archive, "#{seq}.json")

    case File.read(path) do
      {:ok, ^bytes} -> :ok
      {:ok, _other} -> {:finding, "batch sequence #{seq} was served before with other bytes"}
      {:error, :enoent} -> File.write!(path, bytes, [:exclusive])
    end
  end

  # A verified list, kept by version; findings for a conflict, a rollback or a jump.
  def store_list(archive, version, bytes) do
    dir = Path.join(archive, "lists")
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{version}.json")

    newest =
      for(
        name <- File.ls!(dir),
        [_, n] <- [Regex.run(@list_file, name)],
        do: String.to_integer(n)
      )
      |> Enum.max(fn -> nil end)

    older =
      if newest != nil and version < newest,
        do: [
          "signing key list version #{version} is older than version #{newest} archived before"
        ],
        else: []

    # The weekly job adds 1, a skipped stale list 2.
    jumped =
      if newest != nil and version > newest + 2,
        do: [
          "signing key list version jumped from #{newest} to #{version}: expected after an " <>
            "owner recovery run, otherwise the intermediate key signed outside the weekly job"
        ],
        else: []

    older ++
      jumped ++
      case File.read(path) do
        {:ok, ^bytes} ->
          []

        {:ok, _other} ->
          ["signing key list version #{version} was served before with other bytes"]

        {:error, :enoent} ->
          File.write!(path, bytes, [:exclusive])
          []
      end
  end

  def log(archive, now, seq, bytes, findings, warnings \\ []) do
    verdict = if findings == [], do: "clean", else: "FINDINGS " <> Enum.join(findings, " | ")
    append_log(archive, now, seq, bytes, Enum.join([verdict | warnings], " | "))
  end

  # The heuristic's warnings, on a line of their own after the run's verdict.
  def log_warnings(_archive, _now, _seq, _bytes, []), do: :ok

  def log_warnings(archive, now, seq, bytes, warnings),
    do: append_log(archive, now, seq, bytes, "WARNINGS " <> Enum.join(warnings, " | "))

  defp append_log(archive, now, seq, bytes, text) do
    File.mkdir_p!(archive)

    line =
      "#{PrecompiledRoot.iso(now)} seq=#{seq} sha256=#{PrecompiledRoot.sha256(bytes)} " <>
        one_line(text) <> "\n"

    File.write!(Path.join(archive, "log"), line, [:append])
  end

  # No fetched byte may start a log line of its own or reach a terminal raw.
  defp one_line(text),
    do: text |> String.replace(~r/[^\x20-\x7E]/, "?") |> String.slice(0, 4000)

  def last_state(archive) do
    with {:ok, text} <- File.read(Path.join(archive, "log")),
         line when is_binary(line) <- text |> String.split("\n", trim: true) |> List.last(),
         [_, at, seq] <- Regex.run(@line, line),
         {:ok, dt} <- PrecompiledRoot.instant(at) do
      %{sequence: String.to_integer(seq), at: dt}
    else
      _ -> nil
    end
  end

  # --- commands

  def main(argv) do
    case argv do
      ["fetch" | args] -> fetch(args)
      ["check" | args] -> check(args)
      _ -> usage()
    end
  end

  defp fetch(args) do
    case OptionParser.parse(args,
           strict: [
             source: :string,
             roots_dir: :string,
             archive: :string,
             expected_keys: :string,
             packages_api: :string,
             expect_extra_keyid: :keep
           ]
         ) do
      {opts, [], []} ->
        with source when is_binary(source) <- opts[:source],
             dir when is_binary(dir) <- opts[:roots_dir],
             archive when is_binary(archive) <- opts[:archive] do
          source = String.trim_trailing(source, "/")
          api = opts[:packages_api] && String.trim_trailing(opts[:packages_api], "/")
          fetch_run(source, dir, archive, api, opts)
        else
          _ -> usage()
        end

      _ ->
        usage()
    end
  end

  defp fetch_run(source, dir, archive, api, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    with {:ok, {_v, _bytes, root} = committed} <- committed(dir, now),
         {:ok, expected} <- expected_for(root, dir, opts),
         {:ok, served_root} <- http_get(source <> "/root.json", @max_root_bytes),
         {:ok, batch} <- http_get(source <> "/batch.json", @max_bytes) do
      list =
        if PrecompiledRoot.shape(root) == :tiered,
          do: ok_or_error(http_get(source <> "/keys/signing.json", @max_list_bytes))

      result =
        evaluate(
          %{batch: batch, root: served_root, list: list, now: now},
          committed,
          last_state(archive),
          Keyword.get_values(opts, :expect_extra_keyid),
          expected
        )

      seq = sequence_of(batch)

      stored =
        case seq && store(archive, seq, batch) do
          {:finding, f} -> [f]
          _ -> []
        end

      listed =
        case result.list do
          {version, bytes} -> store_list(archive, version, bytes)
          nil -> []
        end

      fs = result.findings ++ stored ++ listed
      # Findings first: a slow package API must not hold them back.
      log(archive, now, seq || 0, batch, fs)
      code = report(fs)
      deadline = System.monotonic_time(:millisecond) + @heuristic_seconds * 1000
      warnings = heuristic(result.manifests, archive, api, deadline)
      log_warnings(archive, now, seq || 0, batch, warnings)
      Enum.each(warnings, &IO.puts(:stderr, one_line(&1)))
      code
    else
      {:error, why} -> report(["cannot check: " <> why])
    end
  end

  defp ok_or_error({:ok, body}), do: body
  defp ok_or_error({:error, why}), do: {:error, why}

  # The expected set is read only under a tiered root, and then it is required.
  defp expected_for(root, dir, opts) do
    if PrecompiledRoot.shape(root) == :tiered do
      path =
        opts[:expected_keys] ||
          Path.join(Path.dirname(Path.expand(dir)), "signing-keys.expected")

      expected_keys(path)
    else
      {:ok, nil}
    end
  end

  defp check(args) do
    case OptionParser.parse(args,
           strict: [
             roots_dir: :string,
             batch: :string,
             root: :string,
             list: :string,
             expected_keys: :string,
             archive: :string,
             now: :string,
             expect_extra_keyid: :keep
           ]
         ) do
      {opts, [], []} ->
        with dir when is_binary(dir) <- opts[:roots_dir],
             batch_path when is_binary(batch_path) <- opts[:batch] do
          check_run(dir, batch_path, opts)
        else
          _ -> usage()
        end

      _ ->
        usage()
    end
  end

  defp check_run(dir, batch_path, opts) do
    now =
      case opts[:now] && PrecompiledRoot.instant(opts[:now]) do
        {:ok, dt} -> dt
        _ -> DateTime.utc_now() |> DateTime.truncate(:second)
      end

    with {:ok, {_v, _bytes, root} = committed} <- committed(dir, now),
         {:ok, expected} <- expected_for(root, dir, opts),
         {:ok, batch} <- File.read(batch_path) do
      root_bytes = if opts[:root], do: File.read!(opts[:root])
      list = if opts[:list], do: File.read!(opts[:list])
      state = if opts[:archive], do: last_state(opts[:archive])

      report(
        findings(
          %{batch: batch, root: root_bytes, list: list, now: now},
          committed,
          state,
          Keyword.get_values(opts, :expect_extra_keyid),
          expected
        )
      )
    else
      {:error, why} when is_binary(why) -> report(["cannot check: " <> why])
      {:error, why} -> report(["cannot check: #{inspect(why)}"])
    end
  end

  defp sequence_of(bytes) do
    with {:ok, %{"payload" => p}} <- PrecompiledRoot.decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{"sequence" => seq}} when is_integer(seq) and seq >= 0 <-
           PrecompiledRoot.decode(payload) do
      seq
    else
      _ -> nil
    end
  end

  defp read_capped(path, max) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: s}} when s <= max -> File.read(path)
      _ -> :error
    end
  end

  # Streams a 200/206 body and stops at `max` bytes: a hostile origin cannot fill
  # memory with it. httpc reads any other answer whole, bounded only by the
  # request's time (it has no option to cap it); the archive then reports the status.
  # At most 60 s a request, and none past `until` (monotonic ms) when given.
  defp http_get(url, max, until \\ nil) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    own = System.monotonic_time(:millisecond) + @fetch_seconds * 1000
    deadline = if until, do: min(own, until), else: own

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [
             ssl: ssl,
             timeout: max(deadline - System.monotonic_time(:millisecond), 1),
             connect_timeout: 10_000,
             autoredirect: false
           ],
           sync: false,
           stream: :self,
           body_format: :binary
         ) do
      {:ok, ref} -> receive_body(ref, url, max, deadline, [], 0)
      {:error, reason} -> {:error, "#{url}: #{inspect(reason)}"}
    end
  end

  defp receive_body(ref, url, max, deadline, acc, size) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:http, {^ref, :stream_start, _headers}} ->
        receive_body(ref, url, max, deadline, acc, size)

      {:http, {^ref, :stream, part}} when size + byte_size(part) > max ->
        :httpc.cancel_request(ref)
        {:error, "#{url} is larger than #{max} bytes"}

      {:http, {^ref, :stream, part}} ->
        receive_body(ref, url, max, deadline, [acc | part], size + byte_size(part))

      {:http, {^ref, :stream_end, _headers}} ->
        {:ok, IO.iodata_to_binary(acc)}

      {:http, {^ref, {{_, status, _}, _headers, _body}}} ->
        {:error, "#{url} answered #{status}"}

      {:http, {^ref, {:error, reason}}} ->
        {:error, "#{url}: #{inspect(reason)}"}
    after
      wait ->
        :httpc.cancel_request(ref)
        {:error, "#{url}: no full answer in time"}
    end
  end

  defp report([]) do
    IO.puts("clean")
    0
  end

  defp report(findings) do
    Enum.each(findings, &IO.puts(:stderr, "FINDING: " <> one_line(&1)))
    1
  end

  defp usage do
    IO.puts(:stderr, "usage: see the head of ops/precompiled-batch-archive.exs")
    64
  end
end

if System.get_env("PRECOMPILED_BATCH_ARCHIVE_LIB") != "1" do
  System.halt(PrecompiledBatchArchive.main(System.argv()))
end
