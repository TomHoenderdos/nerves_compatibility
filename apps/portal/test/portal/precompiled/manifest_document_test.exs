defmodule Portal.Precompiled.ManifestDocumentTest do
  # The format-3 writer (manifest format 3 design, 4.1): the order of a
  # version's entries, and the invariants of 2.3 it holds every entry to.
  # An entry that breaks one is left out with `Logger.error`, never listed
  # in another place: I1, I2 and I6 are safety-bearing (a client cannot see
  # the break), I3-I5 keep a client's miss reasons.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Portal.{ManifestGolden, ManifestV3}
  alias Portal.Precompiled.ManifestDocument

  @at ~U[2026-12-01 10:00:00Z]
  @relocation %{"deps" => "d", "build" => "b", "second" => %{}, "third" => %{}, "files" => []}
  @foreign [%{"app" => "kino", "path" => "priv/x", "sha256" => "f", "size" => 1, "mode" => 420}]

  # A rendered build as `Portal.Catalog` tags it; `id` names it by its ebin.
  defp build(id, opts \\ []) do
    entry = %{
      "target" => Keyword.get(opts, :target, "pure_elixir"),
      "ebin" => [%{"path" => "ebin/m.beam", "sha256" => id, "mode" => 33_188}],
      "priv" => [],
      "build" => %{
        "elixir" => Keyword.get(opts, :elixir, "1.20.5"),
        "otp" => "28",
        "run_id" => "run-#{id}",
        "deps" => %{},
        "compile_env" => [],
        "package_checksum" => "c"
      }
    }

    {Keyword.get(opts, :version, "1.0.0"), Keyword.get(opts, :at, @at),
     Map.merge(entry, Keyword.get(opts, :put, %{}))}
  end

  defp put_build({version, at, entry}, key, value),
    do: {version, at, put_in(entry, ["build", key], value)}

  defp put({version, at, entry}, key, value), do: {version, at, Map.put(entry, key, value)}

  defp plan(fields),
    do:
      Map.merge(%{package: "p", builds: [], host_native: [], deterministic: []}, Map.new(fields))

  defp sibling(id), do: id |> build() |> put_build("erl_compiler_options", ["deterministic"])

  defp ids(nil), do: []

  defp ids(manifest),
    do: for({_v, v} <- manifest["versions"], e <- v["builds"], do: hd(e["ebin"])["sha256"])

  # Renders `plan`; the manifest and the error log.
  defp render(plan) do
    {manifest, log} = with_log(fn -> ManifestDocument.render(plan) end)
    {manifest, log}
  end

  describe "order" do
    test "every place in the order of design 3.3, each sorted as its format-2 list was" do
      tags = [:plain, :checked, :closure]

      # Two builds per place, given in reverse sort order.
      pair = fn prefix, opts ->
        [
          build("#{prefix}2", [elixir: "1.20.5"] ++ opts),
          build("#{prefix}1", [elixir: "1.19.5"] ++ opts)
        ]
      end

      closure = &put(&1, :closure_only, true)
      foreign = &put(&1, "foreign_priv", @foreign)
      relocated = &put(&1, "relocation", @relocation)

      tagged = fn kind, wrap, prefix, sibling? ->
        for tag <- tags,
            b <- pair.("#{prefix}#{tag}", []),
            b = wrap.(b),
            b = if(tag == :closure, do: closure.(b), else: b),
            b = if(sibling?, do: put_build(b, "erl_compiler_options", ["deterministic"]), else: b),
            do: {if(kind, do: {kind, tag}, else: tag), b}
      end

      host_native =
        for {triple, id} <- [{"x86_64-linux-gnu", "h2"}, {"aarch64-linux-gnu", "h1"}] do
          id
          |> build(target: "host_native")
          |> put_build("triple", triple)
        end

      plan =
        plan(
          builds:
            tagged.(nil, & &1, "r", false) ++
              tagged.(:foreign, foreign, "f", false) ++ tagged.(:relocated, relocated, "x", false),
          host_native: host_native,
          deterministic: tagged.(nil, & &1, "d", true) ++ tagged.(:foreign, foreign, "df", true)
        )

      {manifest, log} = render(plan)
      assert log == ""
      assert manifest == plan |> ManifestGolden.V2.render() |> ManifestV3.from_v2()

      assert ids(manifest) ==
               ~w(rplain1 rplain2 rchecked1 rchecked2 rclosure1 rclosure2 h1 h2
                  fplain1 fplain2 fchecked1 fchecked2 fclosure1 fclosure2
                  xplain1 xplain2 xchecked1 xchecked2 xclosure1 xclosure2
                  dplain1 dplain2 dchecked1 dchecked2 dclosure1 dclosure2
                  dfplain1 dfplain2 dfchecked1 dfchecked2 dfclosure1 dfclosure2)
    end

    test "a plan with nothing renders nil; versions and updated_at as the format-2 writer's" do
      assert ManifestDocument.render(plan([])) == nil

      plan =
        plan(
          builds: [{:plain, build("a", at: ~U[2026-12-02 10:00:00Z])}],
          host_native: [build("h", target: "host_native", version: "2.0.0", at: nil)],
          deterministic: [
            {:plain,
             build("s", version: "3.0.0") |> put_build("erl_compiler_options", ["deterministic"])}
          ]
        )

      {manifest, ""} = render(plan)
      assert manifest == plan |> ManifestGolden.V2.render() |> ManifestV3.from_v2()
      assert manifest["format"] == 3
      assert Map.keys(manifest["versions"]) == ["1.0.0", "2.0.0", "3.0.0"]
      assert manifest["updated_at"] == "2026-12-02T10:00:00Z"
    end
  end

  # Design 7.2, F1: a sibling without a valid options list would be read as
  # a regular build, which a project without the option would take.
  describe "I2: every sibling carries a valid erl_compiler_options list" do
    test "a sibling whose options are not exactly the known options is left out" do
      for options <- [
            nil,
            [],
            ["deterministic", "bogus"],
            ["bogus"],
            ["deterministic", "deterministic"],
            "deterministic",
            %{}
          ] do
        bad = "bad" |> build() |> put_build("erl_compiler_options", options)

        {manifest, log} =
          render(plan(builds: [{:plain, build("own")}], deterministic: [{:plain, bad}]))

        assert ids(manifest) == ["own"], inspect(options)
        assert log =~ "manifest entry left out", inspect(options)
        assert log =~ "reason=:sibling_options", inspect(options)
        assert log =~ "package=p version=1.0.0"
      end
    end

    test "a sibling with no options key at all is left out" do
      {manifest, log} =
        render(plan(builds: [{:plain, build("own")}], deterministic: [{:checked, build("bad")}]))

      assert ids(manifest) == ["own"]
      assert log =~ "reason=:sibling_options"
    end

    test "a valid sibling renders with its options, after the version's own builds" do
      {manifest, ""} =
        render(plan(builds: [{:plain, build("own")}], deterministic: [{:plain, sibling("det")}]))

      assert [own, det] = manifest["versions"]["1.0.0"]["builds"]
      refute Map.has_key?(own["build"], "erl_compiler_options")
      assert det["build"]["erl_compiler_options"] == ["deterministic"]
    end
  end

  describe "I1: a regular place carries no kind marker and no options" do
    test "a regular-tagged build with a relocation, foreign entries or target, or options is left out" do
      forced = [
        {"relocation", put(build("bad"), "relocation", @relocation)},
        {"foreign_priv", put(build("bad"), "foreign_priv", @foreign)},
        {"foreign_priv_target", put_build(build("bad"), "foreign_priv_target", "kino")},
        {"host_native", build("bad", target: "host_native")},
        {"options", put_build(build("bad"), "erl_compiler_options", ["deterministic"])},
        {"null options", put_build(build("bad"), "erl_compiler_options", nil)},
        {"malformed relocation", put(build("bad"), "relocation", nil)}
      ]

      for {label, bad} <- forced, tag <- [:plain, :checked, :closure] do
        bad = if tag == :closure, do: put(bad, :closure_only, true), else: bad

        {manifest, log} = render(plan(builds: [{:plain, build("own")}, {tag, bad}]))

        assert ids(manifest) == ["own"], "#{label} #{tag}"
        assert log =~ "manifest entry left out", "#{label} #{tag}"
      end
    end
  end

  # Design 7.2, F1: a closure build without the flag would be taken by a
  # device, which has no closure rule.
  describe "I6: closure_only exactly on the closure builds" do
    test "every closure-tagged build renders the flag and no other entry does" do
      {manifest, ""} =
        render(
          plan(
            builds: [
              {:plain, build("p")},
              {:checked, build("c")},
              {:closure, put(build("w"), :closure_only, true)},
              {{:foreign, :closure},
               build("f") |> put("foreign_priv", @foreign) |> put(:closure_only, true)}
            ],
            deterministic: [{:closure, sibling("d") |> put(:closure_only, true)}]
          )
        )

      flags =
        for e <- manifest["versions"]["1.0.0"]["builds"],
            do: {hd(e["ebin"])["sha256"], e["closure_only"]}

      assert flags == [{"p", nil}, {"c", nil}, {"w", true}, {"f", true}, {"d", true}]
    end

    test "an entry that carries the flag in any other place is left out" do
      for flag <- [true, false, "yes"], tag <- [:plain, :checked, {:foreign, :plain}] do
        bad = build("bad") |> put("closure_only", flag)
        bad = if match?({:foreign, _}, tag), do: put(bad, "foreign_priv", @foreign), else: bad

        {manifest, log} = render(plan(builds: [{:plain, build("own")}, {tag, bad}]))
        assert ids(manifest) == ["own"], inspect({flag, tag})
        assert log =~ "manifest entry left out", inspect({flag, tag})
      end

      {manifest, log} =
        render(
          plan(host_native: [build("bad", target: "host_native") |> put("closure_only", true)])
        )

      assert manifest["versions"]["1.0.0"]["builds"] == []
      assert log =~ "reason=:closure_only"
    end
  end

  describe "I3, I4, I5 and the tags" do
    test "a build of another kind than its tag, or of two kinds, is left out" do
      cases = [
        # I3: a foreign build with a relocation.
        {{:foreign, :plain},
         build("bad") |> put("foreign_priv", @foreign) |> put("relocation", @relocation)},
        # A foreign or relocated tag on a regular build.
        {{:foreign, :plain}, build("bad")},
        {{:relocated, :plain}, build("bad")},
        # I4: a relocated build with options.
        {{:relocated, :plain},
         build("bad")
         |> put("relocation", @relocation)
         |> put_build("erl_compiler_options", ["deterministic"])}
      ]

      for {tag, bad} <- cases do
        {manifest, log} = render(plan(builds: [{:plain, build("own")}, {tag, bad}]))
        assert ids(manifest) == ["own"], inspect(tag)
        assert log =~ "manifest entry left out", inspect(tag)
      end

      # I4: a relocated sibling; I5: a host-native build with a marker or options.
      for {fields, label} <- [
            {[
               deterministic: [
                 {{:relocated, :plain}, sibling("bad") |> put("relocation", @relocation)}
               ]
             ], "relocated sibling"},
            {[
               host_native: [build("bad", target: "host_native") |> put("foreign_priv", @foreign)]
             ], "host-native foreign"},
            {[
               host_native: [
                 build("bad", target: "host_native") |> put("relocation", @relocation)
               ]
             ], "host-native relocated"},
            {[
               host_native: [
                 build("bad", target: "host_native")
                 |> put_build("erl_compiler_options", ["deterministic"])
               ]
             ], "host-native options"},
            {[host_native: [build("bad")]], "host-native place, regular build"}
          ] do
        {manifest, log} = render(plan([{:builds, [{:plain, build("own")}]} | fields]))
        assert ids(manifest) == ["own"], label
        assert log =~ "manifest entry left out", label
      end
    end

    # Review L1: the error log reads the run id of a build that may not
    # be a map; such an entry is left out like any other, never a crash
    # of the whole manifest.
    test "an entry whose build is not a map is left out, at any place" do
      places = [
        {:builds, :plain},
        {:builds, {:foreign, :checked}},
        {:builds, {:relocated, :closure}},
        {:deterministic, :plain},
        {:host_native, nil}
      ]

      for value <- [[], "x", nil, 1], {source, tag} <- places do
        bad = put(build("bad"), "build", value)

        fields =
          case source do
            :host_native ->
              [builds: [{:plain, build("own")}], host_native: [bad]]

            source ->
              [builds: [{:plain, build("own")}]]
              |> Keyword.update(source, [{tag, bad}], &(&1 ++ [{tag, bad}]))
          end

        {manifest, log} = render(plan(fields))
        assert ids(manifest) == ["own"], inspect({value, source, tag})
        assert log =~ "manifest entry left out", inspect({value, source, tag})
        assert log =~ "reason=:malformed", inspect({value, source, tag})
        assert log =~ "run_id=nil", inspect({value, source, tag})
      end

      {manifest, log} =
        render(
          plan(builds: [{:plain, build("own")}, {:elsewhere, put(build("bad"), "build", [])}])
        )

      assert ids(manifest) == ["own"]
      assert log =~ "reason=:unknown_tag"
    end

    test "an entry with target \"host\" is left out with an error, at any place" do
      for {source, tag} <- [{:builds, :plain}, {:builds, :closure}, {:deterministic, :plain}] do
        bad = build("bad", target: "host")
        bad = if tag == :closure, do: put(bad, :closure_only, true), else: bad

        bad =
          if source == :deterministic,
            do: put_build(bad, "erl_compiler_options", ["deterministic"]),
            else: bad

        fields =
          Keyword.update(
            [builds: [{:plain, build("own")}]],
            source,
            [{tag, bad}],
            &(&1 ++ [{tag, bad}])
          )

        {manifest, log} = render(plan(fields))
        assert ids(manifest) == ["own"], inspect({source, tag})
        assert log =~ ~s(target="host"), inspect({source, tag})
        assert log =~ "reason=:malformed", inspect({source, tag})
      end
    end

    test "an unknown tag is left out" do
      {manifest, log} = render(plan(builds: [{:plain, build("own")}, {:elsewhere, build("bad")}]))
      assert ids(manifest) == ["own"]
      assert log =~ "reason=:unknown_tag"
    end

    test "a version whose every entry is left out keeps an empty builds list" do
      {manifest, log} =
        render(plan(builds: [{:plain, put(build("bad"), "relocation", @relocation)}]))

      assert manifest["versions"] == %{"1.0.0" => %{"builds" => []}}
      assert log =~ "manifest entry left out"
    end
  end
end
