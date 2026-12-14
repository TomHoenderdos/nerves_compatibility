defmodule NccWorker.Portability.ElixirVersion do
  @moduledoc """
  The Elixir-version rule of the compile-time trace (spec R1 step 4). A
  client takes a build made on Elixir x.y.N on any x.y.M with M >= N, so
  compile-time code may read the version only in a way that gives the same
  answer for every such patch.

  Per window (the package's, a dependency's, or outside every window), over
  the `elixir_version` observations of package or dependency code (not
  `first_kind` "toolchain"; a missing `first_kind` counts as the package's):

    * `System.build_info/0` refuses: it carries the build's revision and date;
    * `System.compiled_endianness/0` refuses: it is the byte order of the
      machine that built the Elixir install, which no client can check;
    * every `Version.match?/2` or `Version.compare/2` call with the built
      version as one argument must give the same result for every final
      x.y.P from the built patch to x.y.99 (at least the next patch). A
      `Version.match?/3` call, or one whose other argument is not a literal
      string that parses, never does;
    * there must be at least as many such calls as `System.version/0` reads,
      so a read used any other way refuses. The exception is a
      patch-invariant site (`NccWorker.Portability.PatchInvariant`): its
      reads need no comparison when every read at that file and line carries
      the same `"invariant"` mark, there are exactly `k` of them, and each
      form gives one value over every patch of the minor, `-dev` and
      `-rc.N` included.

  A comparison on a `mix.exs` line that `MixExsSlice.direct_version_line?/3`
  accepts (`"series"`) must also hold for every final x.y.0 to x.y.99: it
  picks the project's configuration, and the toolchain key is the minor.

  Reviewed reads (`@reviewed_reads`, `reviewed_apps/2`) pass only when the
  window's `System.version/0` reads are exactly the reviewed sites, each
  once, in a module body, with the reviewed frame kind, and the app's locked
  release has the reviewed checksum and a tree that matched the verified
  tarball (`NccWorker.Portability.Trees`). Each site's comparison is
  evaluated again over the built minor on every build.

  A refusal belongs to its window: it refuses the package or taints that
  dependency (R3). Reads with no usable Elixir version in the trace are a
  problem ("could not be judged"), never a pass.
  """

  alias NccWorker.Portability.PatchInvariant

  @prefix "compile-time Elixir patch dependence: "
  @judged ["Version.match?/2", "Version.compare/2"]
  @last_patch 99
  # Refused whatever the built version is.
  @install_reads ["System.build_info/0", "System.compiled_endianness/0"]
  @no_version "no Elixir version in the trace"

  # Reviewed `System.version/0` reads: each read whole from the tarball, every
  # other read in it runs only at runtime. Shapes the count rule cannot take
  # (`Version.parse!/1`, struct fields) are not safe in general: croma 0.13.0
  # and serum 1.5.1 bake the parsed version into a module attribute.
  #
  #   * toolshed 0.5.0: `System.version() >= "1.16"` picks an `into/1`; true
  #     for every 1.19/1.20 patch under term order (spliced into
  #     `lib/toolshed.ex:13` by `Toolshed.OneBeam`).
  #   * toml 0.7.0: `>= 1.9.0` decides `@behaviour Config.Provider`.
  #   * dialyxir 1.4.9: `>= 1.15` picks `app_dep_specs/1` and
  #     `check_dialyzer/0`.
  #   * benchee 1.5.1: `~> 1.7` picks `__STACKTRACE__` (a macro expanded at
  #     line 56, glue frame); `>= 1.17.0` adds `:tprof` to an attribute.
  #   * timex 3.1.25: `< 1.5.0-rc.1` defines an `Inspect` for `DateTime`.
  #   * moar 5.0.1: `< 1.17.0` picks a quote (expanded at line 70, glue
  #     frame); `>= 1.16.0` picks definitions.
  #   * wallaby 0.31.0: `minor >= 13` picks the `IO.binread/2` argument.
  @reviewed_reads %{
    "toolshed" => [
      %{
        version: "0.5.0",
        checksum: "44a39f384d813d1991c4637eca23f62e9f91135e496c868c400b42ed01eb51d2",
        sites: [%{file: "lib/toolshed.ex", line: 13, kind: "user", compare: {:term, :>=, "1.16"}}]
      }
    ],
    "toml" => [
      %{
        version: "0.7.0",
        checksum: "0690246a2478c1defd100b0c9b89b4ea280a22be9a7b313a8a058a2408a2fa70",
        sites: [%{file: "lib/provider.ex", line: 49, kind: "user", compare: {:match, ">= 1.9.0"}}]
      }
    ],
    "dialyxir" => [
      %{
        version: "1.4.9",
        checksum: "1c049c22b47680f4fff78ed0b0fe377073a762e96af153fdfe28bf00131de76d",
        sites: [
          %{
            file: "lib/dialyxir/project.ex",
            line: 467,
            kind: "user",
            compare: {:fields, major: 1, minor: 15}
          },
          %{
            file: "lib/mix/tasks/dialyzer.ex",
            line: 350,
            kind: "user",
            compare: {:match, ">= 1.15.0"}
          }
        ]
      }
    ],
    "benchee" => [
      %{
        version: "1.5.1",
        checksum: "a539301f8dfd4efc5c5123bfb9d47ebde20092a863a5b5b16c2a60d2243dfce7",
        sites: [
          %{
            file: "lib/benchee/benchmark/collect/memory.ex",
            line: 56,
            kind: "glue",
            compare: {:match, "~> 1.7"}
          },
          %{
            file: "lib/benchee/profile.ex",
            line: 31,
            kind: "user",
            compare: {:match, ">= 1.17.0"}
          }
        ]
      }
    ],
    "moar" => [
      %{
        version: "5.0.1",
        checksum: "f0448ac83d02ebd46b134faa22d6102f4a963f8bf285411dec94b3863a366a78",
        sites: [
          %{file: "lib/datetime.ex", line: 70, kind: "glue", compare: {:compare, "1.17.0"}},
          %{file: "lib/file.ex", line: 31, kind: "user", compare: {:compare, "1.16.0"}}
        ]
      }
    ],
    "wallaby" => [
      %{
        version: "0.31.0",
        checksum: "a3e7a5f13c1db49d32c17dafe8d4654fe556987efd12d422673b902455871c50",
        sites: [
          %{
            file: "lib/wallaby/selenium.ex",
            line: 382,
            kind: "user",
            compare: {:fields, minor: 13}
          }
        ]
      }
    ],
    "timex" => [
      %{
        version: "3.1.25",
        checksum: "218b5ac7fd7e6a6ced68d91e9d57de3ab79c5e57b0c677ed3f024ccbb0021391",
        sites: [
          %{
            file: "lib/datetime/inspect.ex",
            line: 15,
            kind: "user",
            compare: {:compare, "1.5.0-rc.1"}
          }
        ]
      }
    ]
  }

  @type result :: %{refusals: [{term(), {:refuse, String.t()}}], problems: [String.t()]}

  @doc """
  The refusals and problems of the `elixir_version` observations in
  `decided` (`{owner, decision}`, already limited to the package's closure)
  for a trace made on Elixir `built`.
  """
  @spec judge([{term(), term()}], String.t() | nil, %{String.t() => map()}) :: result()
  def judge(decided, built, reviewed \\ %{}) do
    decided
    |> Enum.flat_map(fn
      {owner, {:observe, "elixir_version", item}} when is_map(item) ->
        if item["first_kind"] == "toolchain", do: [], else: [{owner, item}]

      _other ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> judge_windows(built, versions(built), reviewed)
  end

  @doc """
  The apps whose reviewed reads (`@reviewed_reads`) may pass, each with its
  reviewed release: the locked release in `releases` (`%{app => %{name,
  version, checksum}}`) is a reviewed version with its reviewed outer
  checksum, and the tree in `trees` (`NccWorker.Portability.Trees.snapshot/5`)
  matched that verified tarball before the compile. Anything else, none.
  """
  @spec reviewed_apps(map(), map()) :: %{String.t() => map()}
  def reviewed_apps(releases, trees) when is_map(releases) and is_map(trees) do
    for {app, reviewed} <- @reviewed_reads,
        %{version: version, checksum: sum} = release <- reviewed,
        match?(%{name: ^app, version: ^version, checksum: ^sum}, releases[app]),
        match?({:ok, %{}}, trees[app]),
        into: %{},
        do: {app, release}
  end

  def reviewed_apps(_releases, _trees), do: %{}

  # An `@install_reads` window refuses even when the version is unknown.
  defp judge_windows(by_owner, built, versions, reviewed) do
    results =
      for {owner, items} <- Enum.sort(by_owner),
          do: {owner, window(items, owner, built, versions, reviewed)}

    %{
      refusals: for({owner, {:refuse, reason}} <- results, do: {owner, {:refuse, reason}}),
      problems: if(Enum.any?(results, &match?({_, :unjudged}, &1)), do: [@no_version], else: [])
    }
  end

  defp window(items, owner, built, versions, reviewed) do
    case Enum.find(items, &(&1["mfa"] in @install_reads)) do
      nil -> items |> unreviewed(owner, versions, reviewed) |> compared(built, versions)
      info -> {:refuse, @prefix <> info["mfa"] <> where(info)}
    end
  end

  defp unreviewed(items, owner, {:ok, versions}, reviewed) when is_binary(owner) do
    with %{sites: sites} <- Map.get(reviewed, owner),
         reads = Enum.filter(items, &(&1["mfa"] == "System.version/0")),
         true <-
           Enum.sort(Enum.map(reads, &site_key/1)) ==
             Enum.sort(Enum.map(sites, &{&1.file, &1.line})),
         true <- Enum.all?(reads, &reviewed_read?(&1, sites, versions)) do
      keys = MapSet.new(sites, &{&1.file, &1.line})

      Enum.reject(items, fn item ->
        item["mfa"] in ["System.version/0" | @judged] and MapSet.member?(keys, site_key(item))
      end)
    else
      _ -> items
    end
  end

  defp unreviewed(items, _owner, _versions, _reviewed), do: items

  defp site_key(item), do: {item["file"], item["line"]}

  defp reviewed_read?(read, sites, versions) do
    case Enum.find(sites, &({&1.file, &1.line} == site_key(read))) do
      %{kind: kind, compare: compare} ->
        read["first_kind"] == kind and module_body?(read["module"]) and
          invariant_compare?(compare, versions)

      nil ->
        false
    end
  end

  defp module_body?("elixir_compiler_" <> n) when n != "", do: String.match?(n, ~r/^[0-9]+$/)
  defp module_body?(_module), do: false

  defp invariant_compare?(compare, [built | _]) do
    results = for v <- minor(built), uniq: true, do: reviewed_compare(compare, v)
    match?([{:ok, _}], results)
  end

  defp minor(built) do
    {:ok, %Version{major: major, minor: minor}} = Version.parse(built)

    candidates =
      for p <- 0..@last_patch,
          suffix <- ["", "-dev" | Enum.map(0..9, &"-rc.#{&1}")],
          do: "#{major}.#{minor}.#{p}#{suffix}"

    [built | candidates]
  end

  defp reviewed_compare(compare, v) do
    {:ok, evaluate(compare, v)}
  rescue
    _ -> :error
  end

  defp evaluate({:term, :>=, literal}, v), do: v >= literal
  defp evaluate({:match, requirement}, v), do: Version.match?(Version.parse!(v), requirement)

  defp evaluate({:compare, other}, v),
    do: Version.compare(Version.parse!(v), Version.parse!(other))

  defp evaluate({:fields, bounds}, v) do
    version = Version.parse!(v)
    Enum.all?(bounds, fn {field, bound} -> Map.fetch!(version, field) >= bound end)
  end

  defp compared(_items, _built, :error), do: :unjudged

  defp compared(items, built, {:ok, versions}) do
    all_reads = Enum.filter(items, &(&1["mfa"] == "System.version/0"))
    reads = Enum.reject(all_reads, &invariant_site?(&1, all_reads, built))
    calls = Enum.filter(items, &compares_built?(&1, built))

    cond do
      bad = Enum.find(calls, &(not invariant?(&1, built, versions))) ->
        {:refuse, @prefix <> bad["mfa"] <> " " <> args(bad) <> where(bad)}

      length(reads) > length(calls) ->
        {:refuse,
         @prefix <>
           "System.version/0 read without a patch-invariant Version comparison" <>
           where(hd(reads))}

      true ->
        :ok
    end
  end

  defp compares_built?(item, built), do: built in [arg(item, "left"), arg(item, "right")]

  # Exactly `k` reads: a callee's tail call or macro code on that line
  # would be one more.
  defp invariant_site?(%{"invariant" => mark} = read, reads, built) do
    with %{"reads" => k, "forms" => [_ | _] = forms} <- mark,
         site = Enum.filter(reads, &(site_key(&1) == site_key(read))),
         true <- length(site) == k and length(forms) == k,
         true <- Enum.all?(site, &(&1["invariant"] == mark)) do
      Enum.all?(forms, &invariant_form?(&1, built))
    else
      _ -> false
    end
  end

  defp invariant_site?(_read, _reads, _built), do: false

  defp invariant_form?(form, built) do
    results = for v <- minor(built), uniq: true, do: PatchInvariant.evaluate(form, v)
    match?([{:ok, _}], results)
  end

  defp invariant?(%{"mfa" => mfa} = item, built, versions) when mfa in @judged do
    left = arg(item, "left")
    right = arg(item, "right")
    versions = if item["series"] == true, do: series(built, versions), else: versions
    results = for v <- versions, do: call(mfa, swap(left, built, v), swap(right, built, v))
    Enum.all?(results, &match?({:ok, _}, &1)) and length(Enum.uniq(results)) == 1
  end

  defp invariant?(_item, _built, _versions), do: false

  defp swap(arg, built, version) when arg == built, do: version
  defp swap(arg, _built, _version), do: arg

  # A nil (non-literal) argument raises too: never invariant.
  defp call(mfa, a, b) do
    {:ok, apply_version(mfa, a, b)}
  rescue
    _ -> :error
  end

  defp apply_version("Version.match?/2", a, b), do: Version.match?(a, b)
  defp apply_version("Version.compare/2", a, b), do: Version.compare(a, b)

  # A pre-release build is also served to the final release.
  defp versions(built) when is_binary(built) do
    case Version.parse(built) do
      {:ok, %Version{major: major, minor: minor, patch: patch}} ->
        finals = for p <- patch..max(@last_patch, patch + 1)//1, do: "#{major}.#{minor}.#{p}"
        {:ok, Enum.uniq([built | finals])}

      :error ->
        :error
    end
  end

  defp versions(_built), do: :error

  # The toolchain key is the minor, so a `mix.exs` requirement that cuts
  # inside it refuses wherever the built patch is.
  defp series(built, versions) do
    {:ok, %Version{major: major, minor: minor}} = Version.parse(built)
    Enum.uniq(versions ++ for(p <- 0..@last_patch, do: "#{major}.#{minor}.#{p}"))
  end

  defp arg(%{"arg" => %{} = arg}, side), do: unquoted(arg[side])
  defp arg(_item, _side), do: nil

  defp unquoted("\"" <> rest) when byte_size(rest) > 0 do
    if String.ends_with?(rest, "\""), do: binary_part(rest, 0, byte_size(rest) - 1)
  end

  defp unquoted(_value), do: nil

  defp args(item), do: "(#{shown(item, "left")}, #{shown(item, "right")})"

  defp shown(item, side), do: arg(item, side) || "(not a literal string)"

  defp where(%{"module" => module, "file" => file, "line" => line}) when is_binary(module),
    do: " in #{display(module)} (#{file}:#{line})"

  defp where(_item), do: ""

  defp display("Elixir." <> name), do: name
  defp display(name), do: name
end
