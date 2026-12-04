# Off-host archive of the portal's signed batches, for detection: a batch
# signed with a stolen batch key, a served root that is not committed, a
# sequence pushed far ahead. Run it hourly on a machine that runs no portal
# node, with an up-to-date clone of this repository (`git pull --ff-only`
# first):
#
#   elixir ops/precompiled-batch-archive.exs fetch --source URL \
#     --roots-dir CLONE/apps/portal/priv/precompiled/roots --archive DIR
#   elixir ops/precompiled-batch-archive.exs check --roots-dir DIR --batch FILE \
#     [--root FILE] [--archive DIR] [--now ISO]
#
# --expect-extra-keyid HEX (repeatable, both commands): a keyid expected to
# co-sign batches while a batch key is being replaced; its signature is not
# reported. Drop it once the replacement is done.
#
# `fetch` gets <source>/root.json and <source>/batch.json, checks them,
# keeps the batch as <archive>/<sequence>.json (never replacing other bytes)
# and appends one line to <archive>/log. It detects; it prevents nothing.
# Exit 0 clean, 1 with findings (one line each on stderr), 64 usage.

System.put_env("PRECOMPILED_ROOT_LIB", "1")
Code.require_file("precompiled-root.exs", __DIR__)
System.delete_env("PRECOMPILED_ROOT_LIB")

defmodule PrecompiledBatchArchive do
  @slot_seconds 900
  @slack 4
  @stall_seconds 7200
  @skew_seconds 300
  @max_lifetime_seconds 24 * 3600 + 60
  @max_bytes 16 * 1_048_576
  @line ~r/\A(\S+) seq=(\d+) /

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

  def findings(
        %{batch: batch, root: root, now: now},
        {v, committed_bytes, committed_root},
        state,
        expected_extra \\ []
      ) do
    root_findings(root, v, committed_bytes) ++
      batch_findings(batch, committed_root, v, now, state, expected_extra)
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

  defp batch_findings(bytes, root, v, now, state, expected_extra) do
    {:ok, {keys, t}} = PrecompiledRoot.role_keys(root, "batch")

    case PrecompiledRoot.decode(bytes) do
      {:ok, %{"signatures" => sigs} = env} when is_list(sigs) ->
        unexpected =
          for %{"keyid" => id} <- sigs,
              not Map.has_key?(keys, id),
              id not in expected_extra,
              do: "batch signed also by keyid #{id}, which root v#{v}'s batch role does not name"

        case PrecompiledRoot.verify(env, keys, t) do
          {:ok, payload} -> unexpected ++ payload_findings(payload, now, state)
          _ -> ["batch.json does not verify under root v#{v}'s batch role" | unexpected]
        end

      _ ->
        ["batch.json is not an envelope"]
    end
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
              "batch #{seq} is issued in the future (#{i})",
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

  def store(archive, seq, bytes) do
    File.mkdir_p!(archive)
    path = Path.join(archive, "#{seq}.json")

    case File.read(path) do
      {:ok, ^bytes} -> :ok
      {:ok, _other} -> {:finding, "batch sequence #{seq} was served before with other bytes"}
      {:error, :enoent} -> File.write!(path, bytes, [:exclusive])
    end
  end

  def log(archive, now, seq, bytes, findings) do
    File.mkdir_p!(archive)
    verdict = if findings == [], do: "clean", else: "FINDINGS " <> Enum.join(findings, " | ")

    line =
      "#{PrecompiledRoot.iso(now)} seq=#{seq} sha256=#{PrecompiledRoot.sha256(bytes)} #{verdict}\n"

    File.write!(Path.join(archive, "log"), line, [:append])
  end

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
             expect_extra_keyid: :keep
           ]
         ) do
      {opts, [], []} ->
        with source when is_binary(source) <- opts[:source],
             dir when is_binary(dir) <- opts[:roots_dir],
             archive when is_binary(archive) <- opts[:archive] do
          now = DateTime.utc_now() |> DateTime.truncate(:second)
          source = String.trim_trailing(source, "/")

          with {:ok, committed} <- committed(dir, now),
               {:ok, root} <- http_get(source <> "/root.json"),
               {:ok, batch} <- http_get(source <> "/batch.json") do
            state = last_state(archive)

            fs =
              findings(
                %{batch: batch, root: root, now: now},
                committed,
                state,
                Keyword.get_values(opts, :expect_extra_keyid)
              )

            seq = sequence_of(batch)

            fs =
              case seq && store(archive, seq, batch) do
                {:finding, f} -> fs ++ [f]
                _ -> fs
              end

            log(archive, now, seq || 0, batch, fs)
            report(fs)
          else
            {:error, why} -> report(["cannot check: " <> why])
          end
        else
          _ -> usage()
        end

      _ ->
        usage()
    end
  end

  defp check(args) do
    case OptionParser.parse(args,
           strict: [
             roots_dir: :string,
             batch: :string,
             root: :string,
             archive: :string,
             now: :string,
             expect_extra_keyid: :keep
           ]
         ) do
      {opts, [], []} ->
        with dir when is_binary(dir) <- opts[:roots_dir],
             batch_path when is_binary(batch_path) <- opts[:batch] do
          now =
            case opts[:now] && PrecompiledRoot.instant(opts[:now]) do
              {:ok, dt} -> dt
              _ -> DateTime.utc_now() |> DateTime.truncate(:second)
            end

          with {:ok, committed} <- committed(dir, now),
               {:ok, batch} <- File.read(batch_path) do
            root = if opts[:root], do: File.read!(opts[:root])
            state = if opts[:archive], do: last_state(opts[:archive])

            report(
              findings(
                %{batch: batch, root: root, now: now},
                committed,
                state,
                Keyword.get_values(opts, :expect_extra_keyid)
              )
            )
          else
            {:error, why} -> report(["cannot check: #{inspect(why)}"])
          end
        else
          _ -> usage()
        end

      _ ->
        usage()
    end
  end

  defp sequence_of(bytes) do
    with {:ok, %{"payload" => p}} <- PrecompiledRoot.decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{"sequence" => seq}} when is_integer(seq) <- PrecompiledRoot.decode(payload) do
      seq
    else
      _ -> nil
    end
  end

  defp http_get(url) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [ssl: ssl, timeout: 30_000, connect_timeout: 10_000, autoredirect: false],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _headers, body}} when byte_size(body) <= @max_bytes -> {:ok, body}
      {:ok, {{_, status, _}, _headers, _body}} -> {:error, "#{url} answered #{status}"}
      {:error, reason} -> {:error, "#{url}: #{inspect(reason)}"}
    end
  end

  defp report([]) do
    IO.puts("clean")
    0
  end

  defp report(findings) do
    Enum.each(findings, &IO.puts(:stderr, "FINDING: " <> &1))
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
