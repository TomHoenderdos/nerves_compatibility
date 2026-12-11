defmodule Portal.Precompiled.ManifestDocumentFormat2Test do
  # The format-2 writer (`config :portal, Portal.Precompiled.Manifests,
  # format: 2`), which production runs until client 1.0 is published: the
  # same plan and the same entry invariants as format 3, laid out as the
  # lists the portal wrote before format 3, with no `closure_only` marker.
  # It lists every build format 3 lists, whatever the compiler floor.
  #
  # The test env writes format 3, so every test here sets format 2 and
  # restores the config on exit: async: false.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Portal.Precompiled.ManifestDocument

  @key Portal.Precompiled.Manifests
  @at ~U[2026-12-01 10:00:00Z]
  @relocation %{"deps" => "d", "build" => "b", "second" => %{}, "third" => %{}, "files" => []}
  @foreign [%{"app" => "kino", "path" => "priv/x", "sha256" => "f", "size" => 1, "mode" => 420}]
  @fixed "28.5.0.10"

  setup do
    previous = Application.fetch_env(:portal, @key)
    Application.put_env(:portal, @key, format: 2)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:portal, @key, value)
        :error -> Application.delete_env(:portal, @key)
      end
    end)
  end

  # A rendered build as `Portal.Catalog` tags it; `id` names it by its ebin.
  # Its compiler is the fixed OTP 28 release unless `:otp_compiler` says.
  defp build(id, opts \\ []) do
    host_native? = Keyword.get(opts, :target) == "host_native"

    compiler =
      if host_native?,
        do: %{"otp_full" => Keyword.get(opts, :otp_full, @fixed)},
        else: %{"otp_compiler" => Keyword.get(opts, :otp_compiler, @fixed)}

    entry = %{
      "target" => Keyword.get(opts, :target, "pure_elixir"),
      "ebin" => [%{"path" => "ebin/m.beam", "sha256" => id, "mode" => 33_188}],
      "priv" => [],
      "build" =>
        Map.merge(
          %{
            "elixir" => Keyword.get(opts, :elixir, "1.20.5"),
            "otp" => Keyword.get(opts, :otp, "28"),
            "run_id" => "run-#{id}",
            "deps" => %{},
            "compile_env" => [],
            "package_checksum" => "c"
          },
          compiler
        )
    }

    {Keyword.get(opts, :version, "1.0.0"), Keyword.get(opts, :at, @at),
     Map.merge(entry, Keyword.get(opts, :put, %{}))}
  end

  defp put_build({version, at, entry}, key, value),
    do: {version, at, put_in(entry, ["build", key], value)}

  defp drop_build({version, at, entry}, key),
    do: {version, at, update_in(entry, ["build"], &Map.delete(&1, key))}

  defp put({version, at, entry}, key, value), do: {version, at, Map.put(entry, key, value)}

  defp plan(fields),
    do:
      Map.merge(%{package: "p", builds: [], host_native: [], deterministic: []}, Map.new(fields))

  defp sibling(id, opts \\ []),
    do: id |> build(opts) |> put_build("erl_compiler_options", ["deterministic"])

  defp render(plan), do: with_log(fn -> ManifestDocument.render(plan) end)

  # Every entry of every list of `manifest`, as `{path, id}`.
  defp listed(manifest) do
    for {v, version} <- manifest["versions"],
        {path, entries} <- lists(version, [v]),
        entry <- entries,
        do: {path, hd(entry["ebin"])["sha256"]}
  end

  defp lists(object, path) do
    Enum.flat_map(object, fn
      {key, entries} when is_list(entries) -> [{path ++ [key], entries}]
      {key, %{} = nested} -> lists(nested, path ++ [key])
    end)
  end

  defp ids(manifest), do: manifest |> listed() |> Enum.map(&elem(&1, 1)) |> Enum.sort()

  # A plan with a build in every place, two per place in reverse sort
  # order, over three versions: one with everything, one with host-native
  # builds alone, one with siblings alone.
  defp full_plan do
    foreign = &put(&1, "foreign_priv", @foreign)
    relocated = &put(&1, "relocation", @relocation)

    tagged = fn kind, wrap, prefix, sibling? ->
      for tag <- [:plain, :checked, :closure],
          {elixir, n} <- [{"1.20.5", 2}, {"1.19.5", 1}] do
        b =
          "#{prefix}#{tag}#{n}"
          |> build(elixir: elixir)
          |> wrap.()
          |> closure_tag(tag)
          |> sibling_tag(sibling?)

        {if(kind, do: {kind, tag}, else: tag), b}
      end
    end

    host_native = fn version ->
      for {triple, id} <- [{"x86_64-linux-gnu", "h2"}, {"aarch64-linux-gnu", "h1"}] do
        "#{id}-#{version}"
        |> build(target: "host_native", version: version)
        |> put_build("triple", triple)
      end
    end

    plan(
      builds:
        tagged.(nil, & &1, "r", false) ++
          tagged.(:foreign, foreign, "f", false) ++
          tagged.(:relocated, relocated, "x", false),
      host_native: host_native.("1.0.0") ++ host_native.("2.0.0"),
      deterministic:
        tagged.(nil, & &1, "d", true) ++
          tagged.(:foreign, foreign, "df", true) ++
          [{:plain, sibling("s3", version: "3.0.0", at: ~U[2026-12-03 10:00:00Z])}]
    )
  end

  describe "the lists of the writer before format 3" do
    test "a plan renders what that writer rendered from it, byte for byte" do
      plan = full_plan()

      {manifest, log} = render(plan)
      assert log == ""
      assert manifest == golden(plan)
      assert JSON.encode!(manifest) == JSON.encode!(golden(plan))
      assert manifest["format"] == 2
      assert manifest["updated_at"] == "2026-12-03T10:00:00Z"
    end

    test "every list in its place, each sorted by target, Elixir, OTP and run id" do
      {manifest, ""} = render(full_plan())
      v1 = manifest["versions"]["1.0.0"]

      assert Map.keys(v1) |> Enum.sort() ==
               ~w(builds builds_closure builds_host_native builds_with_inputs deterministic
                  foreign_priv relocated)

      ids = fn list -> Enum.map(list, &hd(&1["ebin"])["sha256"]) end

      assert ids.(v1["builds"]) == ~w(rplain1 rplain2)
      assert ids.(v1["builds_with_inputs"]) == ~w(rchecked1 rchecked2)
      assert ids.(v1["builds_closure"]) == ~w(rclosure1 rclosure2)
      assert ids.(v1["builds_host_native"]) == ~w(h1-1.0.0 h2-1.0.0)

      for {object, prefix} <- [{"foreign_priv", "f"}, {"relocated", "x"}] do
        assert ids.(v1[object]["builds"]) == ["#{prefix}plain1", "#{prefix}plain2"]

        assert ids.(v1[object]["builds_with_inputs"]) == [
                 "#{prefix}checked1",
                 "#{prefix}checked2"
               ]

        assert ids.(v1[object]["builds_closure"]) == ["#{prefix}closure1", "#{prefix}closure2"]
      end

      det = v1["deterministic"]

      assert Map.keys(det) |> Enum.sort() ==
               ~w(builds builds_closure builds_with_inputs foreign_priv)

      assert ids.(det["builds"]) == ~w(dplain1 dplain2)
      assert ids.(det["foreign_priv"]["builds_closure"]) == ~w(dfclosure1 dfclosure2)

      assert manifest["versions"]["2.0.0"] == %{
               "builds" => [],
               "builds_host_native" => host_native_of_2_0_0(manifest)
             }

      assert %{"builds" => [], "deterministic" => %{"builds" => [s3]}} =
               manifest["versions"]["3.0.0"]

      assert s3["build"]["erl_compiler_options"] == ["deterministic"]
    end

    test "no entry carries closure_only; siblings keep their erl_compiler_options" do
      {manifest, ""} = render(full_plan())

      for {v, version} <- manifest["versions"],
          {path, entries} <- lists(version, [v]),
          e <- entries do
        refute Map.has_key?(e, "closure_only"), inspect(path)

        assert Map.has_key?(e["build"], "erl_compiler_options") ==
                 "deterministic" in path,
               inspect(path)
      end
    end

    test "a list without builds is left out, but every version keeps builds" do
      {manifest, ""} = render(plan(builds: [{:plain, build("a")}]))
      assert Map.keys(manifest["versions"]["1.0.0"]) == ["builds"]

      {manifest, ""} =
        render(
          plan(builds: [{{:foreign, :closure}, build("f") |> put("foreign_priv", @foreign)}])
        )

      assert manifest["versions"]["1.0.0"]["builds"] == []
      assert Map.keys(manifest["versions"]["1.0.0"]["foreign_priv"]) == ~w(builds builds_closure)
      assert manifest["versions"]["1.0.0"]["foreign_priv"]["builds"] == []

      {manifest, ""} = render(plan(builds: [{:checked, build("c")}]))
      assert manifest["versions"]["1.0.0"]["builds"] == []
      assert length(manifest["versions"]["1.0.0"]["builds_with_inputs"]) == 1
    end

    test "a plan with nothing renders nil" do
      assert ManifestDocument.render(plan([])) == nil
    end
  end

  # Client 0.10.6 knows no compiler floor (CVE-2026-133560) and matches a
  # build by OTP major alone. Format 2 still lists every build format 3
  # lists, whatever its compiler's side of the floor: a filter would empty
  # the manifests whose builds all predate `otp_compiler` or the fix. The
  # residual ends when client 1.0 ships.
  describe "the OTP compiler floor" do
    @sides [
      {"with", [otp_compiler: "28.5.0.10"]},
      {"descendant", [otp_compiler: "28.5.0.11"]},
      {"otp29", [otp: "29", otp_compiler: "29.2"]},
      {"before", [otp_compiler: "28.5.0.9"]},
      {"before29", [otp: "29", otp_compiler: "29.1.2"]},
      {"branch", [otp_compiler: "28.5.1"]},
      {"bare", [otp_compiler: "28"]},
      {"nil", [otp_compiler: nil]},
      {"other_major", [otp_compiler: "27.3.4.21"]},
      {"nofloor", [otp: "26", otp_compiler: nil]}
    ]

    test "builds below the floor and of unknown side are listed, in every place" do
      for {source, wrap} <- [
            {:builds, & &1},
            {:deterministic, &put_build(&1, "erl_compiler_options", ["deterministic"])}
          ],
          tag <- [:plain, :checked, :closure, {:foreign, :plain}, {:relocated, :plain}],
          not (source == :deterministic and match?({:relocated, _}, tag)) do
        items =
          for {id, opts} <- @sides do
            b = build(id, opts) |> wrap.() |> kind_tag(tag) |> closure_tag(tag)
            {tag, b}
          end

        {manifest, log} = render(plan([{source, items}]))
        assert log == "", inspect({source, tag})
        assert ids(manifest) == @sides |> Enum.map(&elem(&1, 0)) |> Enum.sort(), inspect(tag)
      end
    end

    test "a build with no otp_compiler key at all is listed" do
      {manifest, ""} =
        render(
          plan(builds: [{:plain, build("a")}, {:plain, drop_build(build("b"), "otp_compiler")}])
        )

      assert ids(manifest) == ["a", "b"]
    end

    test "host-native builds are listed whatever their otp_full" do
      host_native =
        for {id, full} <- [
              {"with", "28.5.0.10"},
              {"before", "28.4.1"},
              {"branch", "28.6"},
              {"nil", nil}
            ] do
          build(id, target: "host_native", otp_full: full)
          |> put_build("triple", "x86_64-linux-gnu-#{id}")
        end

      {manifest, ""} = render(plan(host_native: host_native))
      assert ids(manifest) == ~w(before branch nil with)
    end

    test "format 2 lists exactly format 3's entries, only without closure_only" do
      plan =
        Map.update!(full_plan(), :builds, fn builds ->
          builds ++
            [
              {:plain, build("old", otp_compiler: "28.4", at: ~U[2026-12-09 10:00:00Z])},
              {:checked, drop_build(build("unknown"), "otp_compiler")}
            ]
        end)

      {format_2, ""} = render(plan)

      Application.put_env(:portal, Portal.Precompiled.Manifests, format: 3)
      {format_3, ""} = render(plan)

      entries_3 =
        for {_v, version} <- format_3["versions"],
            e <- version["builds"],
            do: Map.delete(e, "closure_only")

      entries_2 =
        for {v, version} <- format_2["versions"],
            {_path, entries} <- lists(version, [v]),
            e <- entries,
            do: e

      assert Enum.sort(entries_2) == Enum.sort(entries_3)
      assert format_2["updated_at"] == "2026-12-09T10:00:00Z"
      assert format_2["updated_at"] == format_3["updated_at"]
    end
  end

  # The invariants of `Portal.Precompiled.ManifestEntry` hold in format 2
  # too: a break leaves the entry out with an error, never in another list.
  describe "entry invariants" do
    test "a sibling without the options, or a regular build with a kind marker, is left out" do
      cases = [
        {[deterministic: [{:plain, build("bad")}]], "reason=:sibling_options"},
        {[builds: [{:plain, put(build("bad"), "relocation", @relocation)}]], "reason={:kind"},
        {[builds: [{:checked, put(build("bad"), "foreign_priv", @foreign)}]], "reason={:kind"},
        {[builds: [{:plain, put(build("bad"), "closure_only", true)}]], "reason=:closure_only"},
        {[
           deterministic: [{{:relocated, :plain}, put(sibling("bad"), "relocation", @relocation)}]
         ], "reason=:sibling_kind"},
        {[host_native: [build("bad")]], "reason={:kind"}
      ]

      for {fields, reason} <- cases do
        own = {:plain, build("own")}
        fields = Keyword.update(fields, :builds, [own], &[own | &1])
        {manifest, log} = render(plan(fields))

        assert ids(manifest) == ["own"], reason
        assert log =~ "manifest entry left out", reason
        assert log =~ reason, reason
      end
    end

    test "an unknown tag is left out" do
      {manifest, log} = render(plan(builds: [{:plain, build("own")}, {:elsewhere, build("bad")}]))
      assert ids(manifest) == ["own"]
      assert log =~ "reason=:unknown_tag"
    end
  end

  defp closure_tag(build, :closure), do: put(build, :closure_only, true)
  defp closure_tag(build, _tag), do: build

  defp kind_tag(build, {:foreign, _}), do: put(build, "foreign_priv", @foreign)
  defp kind_tag(build, {:relocated, _}), do: put(build, "relocation", @relocation)
  defp kind_tag(build, _tag), do: build

  defp sibling_tag(build, true), do: put_build(build, "erl_compiler_options", ["deterministic"])
  defp sibling_tag(build, false), do: build

  defp host_native_of_2_0_0(manifest), do: manifest["versions"]["2.0.0"]["builds_host_native"]

  # The writer of `Portal.Catalog` before format 3 (`git show
  # 687601fd^:apps/portal/lib/portal/catalog.ex`, `render_manifest/1` and
  # the `put_*` functions it calls), copied verbatim: the golden of the
  # shape. It knew no entry invariants, so it is only compared on plans
  # whose every build keeps them.
  defp golden(%{builds: [], host_native: [], deterministic: []}), do: nil

  defp golden(%{builds: builds, host_native: host_native, deterministic: deterministic}) do
    %{
      "format" => 2,
      "versions" =>
        builds
        |> Enum.group_by(fn {_list, {version, _at, _build}} -> version end)
        |> Map.new(fn {version, list} -> {version, version_builds(list)} end)
        |> put_host_native(host_native)
        |> put_deterministic(deterministic),
      "updated_at" =>
        (builds ++ deterministic ++ Enum.map(host_native, &{:host_native, &1}))
        |> Enum.map(fn {_list, {_version, at, _build}} -> at end)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)
        |> iso8601()
    }
  end

  defp put_deterministic(versions, deterministic) do
    deterministic
    |> Enum.group_by(fn {_list, {version, _at, _build}} -> version end)
    |> Enum.reduce(versions, fn {version, list}, acc ->
      lists = version_builds(list)

      Map.update(
        acc,
        version,
        %{"builds" => [], "deterministic" => lists},
        &Map.put(&1, "deterministic", lists)
      )
    end)
  end

  defp version_builds(list) do
    pick = fn tag ->
      for(
        {^tag, {_version, _at, build}} <- list,
        do: Map.drop(build, [:closure_only, :foreign, :relocated])
      )
      |> Enum.sort_by(&build_order/1)
    end

    %{"builds" => pick.(:plain)}
    |> put_list("builds_with_inputs", pick.(:checked))
    |> put_list("builds_closure", pick.(:closure))
    |> put_foreign_lists(pick)
    |> put_relocated_lists(pick)
  end

  defp put_relocated_lists(version, pick) do
    case {pick.({:relocated, :plain}), pick.({:relocated, :checked}),
          pick.({:relocated, :closure})} do
      {[], [], []} ->
        version

      {plain, checked, closure} ->
        lists =
          %{"builds" => plain}
          |> put_list("builds_with_inputs", checked)
          |> put_list("builds_closure", closure)

        Map.put(version, "relocated", lists)
    end
  end

  defp put_foreign_lists(version, pick) do
    case {pick.({:foreign, :plain}), pick.({:foreign, :checked}), pick.({:foreign, :closure})} do
      {[], [], []} ->
        version

      {plain, checked, closure} ->
        lists =
          %{"builds" => plain}
          |> put_list("builds_with_inputs", checked)
          |> put_list("builds_closure", closure)

        Map.put(version, "foreign_priv", lists)
    end
  end

  defp put_host_native(versions, host_native) do
    host_native
    |> Enum.group_by(fn {version, _at, _build} -> version end)
    |> Enum.reduce(versions, fn {version, list}, acc ->
      entries = list |> Enum.map(&elem(&1, 2)) |> Enum.sort_by(&host_native_order/1)

      Map.update(
        acc,
        version,
        %{"builds" => [], "builds_host_native" => entries},
        &Map.put(&1, "builds_host_native", entries)
      )
    end)
  end

  defp host_native_order(%{"build" => build}),
    do: {build["triple"], build["elixir"], build["otp"], build["run_id"] || ""}

  defp put_list(version, _key, []), do: version
  defp put_list(version, key, builds), do: Map.put(version, key, builds)

  defp build_order(%{"target" => target, "build" => build}),
    do: {target, build["elixir"], build["otp"], build["run_id"] || ""}

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
end
