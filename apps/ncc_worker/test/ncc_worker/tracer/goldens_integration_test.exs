defmodule NccWorker.Tracer.GoldensIntegrationTest do
  @moduledoc """
  Golden observations of the compile-time trace (precompiled portability
  spec, section 9) on the real packages the spec read call site by call
  site: each is built as a real toolchain run (`NccWorker.Worker.run/1`,
  mode "toolchain", both optional-dependency variants) on the toolchain this
  VM runs, which fetches the real Hex tarballs into the run's own verified
  Hex cache, takes the lock snapshot before any compile and runs the real
  tracer and judge (`NccWorker.Portability.run/3`).

  Under rule 2 the build's own status is the trace's verdict joined with the
  static rules (`BuildSelection.static_rules/4`), so it is asserted too:
  `pass` exactly where `@expected` says `pass`, `skipped` elsewhere.
  `rule1_reason` records what rule 1 would have said. Also asserted are the
  trace verdict class (`@expected`), and that the normalised observations
  equal the committed golden under
  `test/fixtures/portability_goldens/<os>-elixir-<x.y.z>-otp-<n>/` in every
  part that repeats between identical runs (`stable/1`).
  A golden is compared only while the build resolved the same lock: Hex
  moves on, and a new lock is a reason to regenerate, not a failure. A
  toolchain without a golden of its own is only reported.
  Timings and call counts go to a report under
  `<tmp>/ncc-portability-goldens/`, never into a golden.

      mix test --include integration apps/ncc_worker/test/ncc_worker/tracer/goldens_integration_test.exs

  The same file holds the "no regression" goldens (`@hits`, tag
  `:no_regression`): packages published today that must still judge pass.

  Needs network access to Hex.pm. `NCC_PORTABILITY_GOLDENS_UPDATE=1` writes
  the goldens instead of comparing them, `NCC_PORTABILITY_GOLDENS_DIR`
  writes them elsewhere, and `NCC_PORTABILITY_GOLDENS_KEEP=1` keeps each
  run's work dir.
  """
  use ExUnit.Case, async: false

  alias Compatibility.Portability, as: Reasons
  alias NccWorker.Portability.{Guarded, Probes}

  @moduletag :integration
  @moduletag timeout: :infinity

  @goldens [
    {"phoenix", "1.8.16"},
    {"phoenix_live_view", "1.2.13"},
    {"phoenix_live_dashboard", "0.8.7"},
    {"swoosh", "1.29.3"},
    {"sentry", "14.0.1"}
  ]

  @variants ["exclude", "include"]

  # The trace verdict class each golden has. The spec expects every one to
  # be publishable under the trace ("pass"). Each refused entry names its
  # first refusal (the golden lists them all). These record what the rules
  # do today; they are not loosened here.
  #
  # A probe of an absent declared optional dependency's module passes
  # (round 2, ruling 1: jason's `Decimal`, mint's `CAStore`, swoosh's
  # `Plug`; recorded for the portal's module index, round 3, R2-1), and so
  # does a loaded-now probe right after a reviewed site's direct call
  # (ruling 2: LiveView's tag engine asking about its tag handler, reviewed
  # up to 1.2.16). websock_adapter's probe of `cowboy_websocket` (cowboy
  # comes only through plug_cowboy) is a reviewed guarded-module site (F4,
  # `NccWorker.Portability.Guarded`): a dependent that cannot see
  # `WebSockAdapter.CowboyAdapter` passes, and the waiver is listed in
  # `guarded_taint` (@guarded).
  @expected %{
    {"phoenix", "exclude"} => "pass",
    {"phoenix", "include"} => "pass",
    {"phoenix_live_view", "exclude"} => "pass",
    # fine (lazy_html's C++ headers dependency) bakes `deps/fine/c_include`
    # (R2 taint); lazy_html's elixir_make precompiled-NIF download reads the
    # host (open_port, system_info, its download cache).
    {"phoenix_live_view", "include"} => "refused",
    # `embed_templates` reads `:phoenix_view, :template_engines`, which
    # records a config_order input. The template directory LayoutView keeps
    # (`embed_templates "layouts/*"`) is held only by __mix_recompile__?/0,
    # which Mix never calls on a served build: observed, not an R2 refusal
    # (c35aede2). Its components' own `function_exported?(_, :__global__?,
    # 1)` probes are LiveView's reviewed warnings-only site (F2), so the
    # exclude variant passes. The include variant refuses on exqlite's host
    # reads.
    {"phoenix_live_dashboard", "exclude"} => "pass",
    {"phoenix_live_dashboard", "include"} => "refused",
    {"swoosh", "exclude"} => "pass",
    # quic's reviewed build_nif.sh compile hook is let through (6cc2fd1e),
    # and hackney's clean hooks never run under `rebar3 bare compile`
    # (1c270cc5), so neither taints the closure. The reads certifi_pt and
    # parse_trans made through OTP's own code loading (erl_prim_loader) no
    # longer refuse (judge refinements, item 5a).
    {"swoosh", "include"} => "pass",
    # sentry's mix.exs reads SENTRY_INTEGRATION for `test_paths` (line 17),
    # but project/0 ends `++ xref_options()`, an `if` on System.version(),
    # so it is not a keyword list literal (mix.exs rule); and
    # Sentry.OpenTelemetry.VersionChecker calls
    # Application.loaded_applications/0 at compile time.
    {"sentry", "exclude"} => "refused",
    # Outside every window first: a rebar.config.script (gproc's reads
    # os:getenv/1) that Mix evaluates with erl_eval while loading deps. Then
    # the exclude refusals and the closure's taint.
    {"sentry", "include"} => "refused"
  }

  @dep "compile-time probe of a dependency outside the closure: "

  # What each build the probe rules refuse refuses for first, on this
  # toolchain (Elixir 1.20, OTP 28 and 29: the closure's sources decide it).
  # LiveView's tag engine's `function_exported?` of its tag handler in a
  # dependent's window is a reviewed direct-call site (round 2, ruling 2)
  # and passes. None is left: phoenix_live_dashboard's own components'
  # loaded-now probes (round 3, R2-2) are LiveView's reviewed warnings-only
  # `__global__?/3` site (F2), and websock_adapter's is guarded (@guarded).
  # The rows that keep a refusal assert it in `@expected`.
  @probe_reasons %{}

  # The builds websock_adapter's reviewed guarded-module probe (F4) does
  # not taint: the waiver is listed, with the entry and the refusal it
  # waived. Each resolves websock_adapter 0.5.0 to 0.7.2 without cowboy.
  @guarded_websock %{
    "app" => "websock_adapter",
    "entries" => ["websock_adapter:cowboy_adapter"],
    "reasons" => [@dep <> "cowboy_websocket via Code.ensure_loaded?/1"]
  }
  @guarded MapSet.new([
             {"phoenix", "exclude"},
             {"phoenix_live_view", "exclude"},
             {"phoenix_live_dashboard", "exclude"},
             {"polymorphic_embed", "include"}
           ])

  # The applications of every reviewed probe site, with the newest release
  # reviewed (`Probes.reviewed_releases/0`: plug's pipeline, LiveView's tag
  # engine and `__global__?/3`; `Guarded.entries/0`: websock_adapter and the
  # others). A build that locks a newer release refuses at the site, so it
  # is a reason to review that release, not a refusal to record here.
  @reviewed_newest (Probes.reviewed_releases() ++
                      Enum.map(Guarded.entries(), &{&1.app, &1.range}))
                   |> Enum.group_by(&elem(&1, 0), fn {_app, {_oldest, newest}} -> newest end)
                   |> Map.new(fn {app, newest} ->
                     {app, Enum.min_by(newest, &Version.parse!/1)}
                   end)

  # Packages whose toolchain builds are published hits today (the
  # 2026-11-06 benchmark's Phoenix and library locks), built as published:
  # with their optional dependencies. The trace must not take any of them
  # away: each must judge pass, observations allowed. A refusal or
  # could-not-judge here is a regression, reported, never loosened here;
  # but for the ones the probe rules refuse (@probe_reasons), which must
  # refuse for exactly that.
  @hits [
    {"telemetry", "1.4.2"},
    {"jason", "1.4.5"},
    {"plug", "1.20.3"},
    {"plug_crypto", "2.2.1"},
    {"mime", "2.0.7"},
    {"mint", "1.11.0"},
    {"hpax", "1.1.0"},
    {"finch", "0.24.0"},
    {"nimble_options", "1.2.0"},
    {"nimble_pool", "1.1.0"},
    {"decimal", "3.2.0"},
    {"idna", "7.1.0"},
    {"thousand_island", "1.6.0"},
    {"websock", "0.5.3"},
    {"phoenix_pubsub", "2.4.1"},
    {"phoenix_template", "1.1.0"},
    {"gettext", "1.0.2"},
    {"expo", "1.1.1"},
    {"telemetry_metrics", "1.2.0"},
    {"telemetry_poller", "1.3.0"},
    {"dns_cluster", "0.2.0"},
    # Could not be judged on 1.20 for the type checker's warning colouring
    # read until it was reviewed; served on 1.19.
    {"polymorphic_embed", "5.0.6"}
  ]

  @env_vars ~w(HEX_HOME NERVES_ARTIFACTS_DIR NERVES_DL_DIR XDG_DATA_HOME)

  # The judge's caps on observation lists (`NccWorker.Portability`).
  @caps %{
    "refusals" => 100,
    "config_reads" => 200,
    "elixir_version" => 50,
    "native_calls" => 50,
    "mix_exs_allowed" => 50,
    "build_root_source_path" => 50
  }

  setup_all do
    # The real path: on macOS the tmp dir sits behind the /var symlink, and
    # Mix's relative priv links, computed from the unresolved path, would
    # dangle (the worker's /work is a real path).
    # As the worker runs: the judge fetches declared-absent dependencies.
    previous = System.get_env("NCC_DECLARED_FETCH")
    System.put_env("NCC_DECLARED_FETCH", "1")

    on_exit(fn ->
      if previous,
        do: System.put_env("NCC_DECLARED_FETCH", previous),
        else: System.delete_env("NCC_DECLARED_FETCH")
    end)

    root = Path.join(real(System.tmp_dir!()), "ncc-portability-goldens")
    seed = Path.join(root, "hex-cache")
    File.mkdir_p!(Path.join([seed, "packages", "hexpm"]))
    %{root: root, seed: seed, tag: platform_tag()}
  end

  for {package, version} <- @goldens, variant <- @variants do
    @tag package: package, version: version, variant: variant
    test "#{package} #{version}, optional deps #{variant}", ctx do
      %{package: package, version: version, variant: variant} = ctx
      {golden, stats} = build(ctx, package, version, variant)

      report(ctx, golden, stats)
      compare(ctx.tag, golden)
      assert_reviewed_releases(golden)

      assert golden["trace_verdict"] == Map.fetch!(@expected, {package, variant}),
             "#{package} #{version} (#{variant}): " <>
               inspect(Map.take(golden, ["reason", "trace_verdict", "observations"]),
                 pretty: true,
                 limit: :infinity
               )

      expected_status = if @expected[{package, variant}] == "pass", do: "pass", else: "skipped"
      assert golden["status"] == expected_status, inspect(Map.take(golden, ["status", "reason"]))

      if reason = @probe_reasons[{package, variant}] do
        assert golden["reason"] == reason, inspect(golden["reason"])
      end

      assert_guarded(golden, {package, variant})

      if package in ["phoenix", "phoenix_live_view", "swoosh"] do
        assert golden["rule1_reason"] in ["calls System.cmd/2", "calls erlang:open_port/2"],
               inspect(golden["rule1_reason"])
      end

      if {package, variant} == {"phoenix_live_view", "exclude"} and golden["status"] == "pass" do
        assert ~s(phoenix_live_view ["root_tag_attribute"] = :error) in golden["compile_env"],
               inspect(golden["compile_env"])
      end
    end
  end

  for {package, version} <- @hits do
    @tag package: package, version: version, variant: "include", no_regression: true
    test "no regression: #{package} #{version}, published today, still judges pass", ctx do
      %{package: package, version: version} = ctx
      {golden, stats} = build(ctx, package, version, "include")

      report(ctx, golden, stats)
      compare(ctx.tag, golden)
      assert_reviewed_releases(golden)

      expected = if r = @probe_reasons[{package, "include"}], do: r, else: nil
      assert golden["reason"] == expected, inspect(golden["reason"])

      assert golden["trace_verdict"] == if(expected, do: "refused", else: "pass"),
             "regression: #{package} #{version} (#{golden["trace_verdict"]}): " <>
               "#{golden["reason"]}\n" <>
               inspect(Map.take(golden["observations"], ["refusals", "taint", "problems"]),
                 pretty: true,
                 limit: :infinity
               )

      assert_guarded(golden, {package, "include"})
    end
  end

  # Natively built packages whose own compile embeds a file of their own
  # priv, read through Mix's link from the build priv (judge revision 23):
  # rustler's `Mix.Tasks.Rustler.New` embeds its templates. Every rustler
  # build was refused for it, and so was every package with rustler in its
  # closure. Built with item 1 on, as the fleet builds: under rule 1 the
  # static rules count rustler's own name in its mix.exs as a native tool.
  @own_priv_reads [{"rustler", "0.38.0"}]

  for {package, version} <- @own_priv_reads do
    @tag package: package, version: version, variant: "include"
    # Its closure's jason now refuses rustler (@probe_reasons); rustler's own
    # priv reads are still let through.
    test "own priv reads: #{package} #{version} are let through", ctx do
      %{package: package, version: version} = ctx
      {golden, stats} = build(ctx, package, version, "include", %{makefile_rule2: true})
      report(ctx, golden, stats)
      compare(ctx.tag, golden)

      assert golden["reason"] == @probe_reasons[{package, "include"}],
             inspect(Map.take(golden, ["reason", "observations"]), pretty: true, limit: :infinity)

      assert golden["status"] == "pass", inspect(Map.take(golden, ["status", "reason"]))

      assert Enum.any?(
               golden["observations"]["own_priv_reads"],
               &(&1["owner"] == package and String.starts_with?(&1["source"], "priv/"))
             ),
             inspect(golden["observations"]["own_priv_reads"])
    end
  end

  # Packages rebar3 builds whose only platform_define regex sees nothing
  # but the OTP major (judge refinements, item 3): poolboy's `"^R"` decides
  # the same on every host of one OTP major, so it passes under rule 2. A
  # regex that sees past the major keeps refusing; rebar_platform_define_test
  # pins that.
  @platform_define_major_only [{"poolboy", "1.5.2"}]

  for {package, version} <- @platform_define_major_only do
    @tag package: package, version: version, variant: "include"
    test "platform_define on the OTP major only: #{package} #{version} passes", ctx do
      %{package: package, version: version} = ctx
      {golden, stats} = build(ctx, package, version, "include")
      report(ctx, golden, stats)

      assert golden["status"] == "pass", inspect(Map.take(golden, ["status", "reason"]))
    end
  end

  # Kino.JS writers (foreign priv spec, rule kino_js_v1): their compile packs
  # each module's assets into kino's build priv. With the job's flag they
  # pass, and the archives they wrote are listed. kino must resolve to
  # 0.19.1, the reviewed release (rule 6 of the lead's rulings): a newer
  # kino needs its own review first. kino_vega_lite 0.1.13 was the other
  # one; its closure's vega_lite now taints it (below).
  @foreign_priv [
    {"kino_maplibre", "0.1.13", ["KinoMapLibre_MapCell", "Kino_MapLibre"]}
  ]

  for {package, version, dirs} <- @foreign_priv do
    @tag package: package, version: version, variant: "include", dirs: dirs
    # kino's probe of nx's Nx.Heatmap now refuses it (@probe_reasons); the
    # writer's own archive writes are still accepted.
    test "foreign priv: #{package} #{version}'s archive writes are accepted", ctx do
      %{package: package, version: version, dirs: dirs} = ctx
      {golden, stats} = build(ctx, package, version, "include", %{foreign_priv: true})
      report(ctx, golden, stats)

      assert golden["reason"] == @probe_reasons[{package, "include"}],
             inspect(Map.take(golden, ["status", "reason", "observations"]),
               pretty: true,
               limit: :infinity
             )

      assert golden["status"] == "pass"

      observed = Enum.map_join(golden["observations"]["foreign_priv"], &inspect/1)
      assert Enum.all?(dirs, &String.contains?(observed, &1)), observed
      refute Enum.any?(golden["observations"]["refusals"], &(&1["owner"] == package))
    end
  end

  # vega_lite's wx probe (below) used to refuse in its window and taint
  # every package with vega_lite in its closure (R3). Since S10 it is a
  # `probe_inputs` compile input of the build that has vega_lite in its
  # closure, which client 0.10 checks against the user's project before it
  # installs (wx must be off every path there too), so kino_vega_lite
  # passes and carries vega_lite's input.
  @tag package: "kino_vega_lite", version: "0.1.13", variant: "include"
  test "foreign priv: kino_vega_lite 0.1.13 carries vega_lite's wx probe input", ctx do
    {golden, stats} = build(ctx, "kino_vega_lite", "0.1.13", "include", %{foreign_priv: true})
    report(ctx, golden, stats)

    assert golden["status"] == "pass", inspect(Map.take(golden, ["status", "reason"]))

    assert_probe_input(golden, "vega_lite", "otp_app", "wx", "Code.ensure_loaded?/1")
  end

  # A compile-time probe of an installed OTP application off the package's
  # code path: vega_lite 0.1.11's `VegaLite.WxViewer` picks its body by
  # `Code.ensure_loaded?(:wx)` in its module body, and vega_lite lists no
  # wx. Mix prunes the code path of a dependency's compile, Mix.install
  # does not, so a Mix project builds the stub that raises and Mix.install
  # the `:wx_object` viewer: the build was served to Mix.install users
  # (a false hit, revoked 2026-11-20). Since S10 the builder's "absent" is
  # a `probe_inputs` compile input (`"of" => "otp_app"`) that client 0.10
  # checks against the user's project, so the build passes with it. The
  # worker images carry wx; an OTP without it answers `false` either way,
  # which this test cannot show.
  @otp_probe [{"vega_lite", "0.1.11", "wx", "Code.ensure_loaded?/1"}]

  for {package, version, app, via} <- @otp_probe do
    @tag package: package, version: version, variant: "include", app: app, via: via
    test "OTP application probe: #{package} #{version} records it as a probe input", ctx do
      %{package: package, version: version, app: app, via: via} = ctx
      {golden, stats} = build(ctx, package, version, "include")
      report(ctx, golden, stats)

      # Not `:code.lib_dir/1`: this test's own path is pruned too.
      assert Path.wildcard(Path.join([:code.lib_dir(), app <> "-*", "ebin", app <> ".beam"])) !=
               [],
             "#{app} is not installed in this OTP: the probe answers the same pruned or not"

      assert golden["status"] == "pass", inspect(Map.take(golden, ["status", "reason"]))
      assert_probe_input(golden, package, "otp_app", app, via)
    end
  end

  # A package's probe of a module no dependency of its closure defines
  # (round-1 review, F3): jose 1.11.12 has no dependencies and compiles
  # `JOSE.Poison` only `if Code.ensure_loaded?(Poison)`. A Mix project with
  # poison prunes jose's code path and builds without it; Mix.install with
  # poison leaves poison's ebin on the path and builds `JOSE.Poison` (both
  # checked 2026-11-21 on Elixir 1.20.5). The build was served to Mix.install
  # users with poison. Since S10 the builder's "absent" is a `probe_inputs`
  # compile input (`"of" => "module"`) that client 0.10 checks against the
  # user's project, so the build passes with it and is never served where
  # the project can supply Poison.
  @dependency_probe [
    {"jose", "1.11.12", "Elixir.Poison", "Code.ensure_loaded?/1"}
  ]

  for {package, version, module, via} <- @dependency_probe do
    @tag package: package, version: version, variant: "exclude", probed: module, via: via
    test "dependency probe: #{package} #{version} records it as a probe input", ctx do
      %{package: package, version: version, probed: module, via: via} = ctx
      {golden, stats} = build(ctx, package, version, "exclude")
      report(ctx, golden, stats)

      assert golden["status"] == "pass", inspect(Map.take(golden, ["status", "reason"]))
      refute Enum.any?(golden["observations"]["refusals"] || [], &(&1["reason"] =~ module))
      assert_probe_input(golden, package, "module", module, via)
    end
  end

  # Round-2 ruling 1: a probe of a module of a dependency a closure member
  # declares and the build lacks is no false hit on the host, so it passes:
  # ecto's `Jason.Encoder` impls (jason optional) and jason's `Decimal`
  # encoder (decimal optional), each in its exclude variant. The modules are
  # known from the dependency's tarball in the run's Hex cache, so the
  # include builds run first and seed it.
  @tag package: "ecto", version: "3.13.5", variant: "exclude", declared: true
  test "declared optional: ecto and jason exclude pass with their absent optional dependencies",
       ctx do
    for {package, version} <- [{"jason", "1.4.5"}, {"ecto", "3.13.5"}],
        do: build(ctx, package, version, "include")

    for {package, version, module} <- [
          {"ecto", "3.13.5", "Elixir.Jason"},
          {"jason", "1.4.5", "Elixir.Decimal"}
        ] do
      {golden, stats} = build(ctx, package, version, "exclude")
      report(ctx, golden, stats)
      refusals = Enum.map(golden["observations"]["refusals"] || [], & &1["reason"])

      refute Enum.any?(refusals, &(&1 =~ "outside the closure: " <> module)),
             inspect(refusals)

      assert golden["status"] == "pass",
             inspect(Map.take(golden, ["status", "reason", "observations"]), pretty: true)
    end
  end

  # The trace's size against the report's read budget (64 MiB; past it a
  # build is a transient could-not-judge). Round 2 (R1-E): the toolchain's
  # own probes are not written, and its code:ensure_loaded/1 is written once
  # per process, module and window without frames. ash_admin, one of the
  # largest closures served, was 49.0 MB before that and 16.6 MB after it
  # (Elixir 1.20.5, OTP 28): its trace must stay under half the budget.
  @tag package: "ash_admin", version: "1.4.0", variant: "include", trace_size: true
  test "trace size: ash_admin 1.4.0 stays well under the read budget", ctx do
    {golden, stats} = build(ctx, "ash_admin", "1.4.0", "include")
    report(ctx, golden, stats)
    assert stats["report_over_budget"] == false
    assert stats["trace_bytes"] < div(64 * 1024 * 1024, 2), inspect(stats["trace_bytes"])
    assert is_integer(stats["dropped_probes"]) and stats["dropped_probes"] > 0
  end

  # --- evidence ----------------------------------------------------------------

  # S10: the probe the builder answered "absent" is a `probe_inputs`
  # observation of the build, owned by the probing package (the
  # observation drops the refusal text it would otherwise have been), and a
  # `probe` compile input of the passing build, which is what the client
  # checks against the user's project; nothing refuses or taints for it.
  defp assert_probe_input(golden, owner, of, name, via) do
    obs = golden["observations"]
    inputs = obs["probe_inputs"] || []

    observed = %{"owner" => owner, "of" => of, "name" => name, "via" => via}

    assert Enum.any?(inputs, &(Map.take(&1, Map.keys(observed)) == observed)),
           inspect(inputs, pretty: true, limit: :infinity)

    input = %{"kind" => "probe", "of" => of, "name" => name, "answer" => "absent"}

    assert Enum.any?(golden["compile_inputs"] || [], &(Map.take(&1, Map.keys(input)) == input)),
           inspect(golden["compile_inputs"], pretty: true, limit: :infinity)

    refute Enum.any?(obs["refusals"] || [], &(&1["reason"] =~ "#{name} via #{via}")),
           inspect(obs["refusals"])

    refute Map.has_key?(obs["taint"] || %{}, owner), inspect(obs["taint"])
  end

  # F4: websock_adapter's guarded-module refusal is waived and listed, and
  # it taints nothing.
  defp assert_guarded(golden, key) do
    guarded = golden["observations"]["guarded_taint"] || []

    if MapSet.member?(@guarded, key) do
      assert @guarded_websock in guarded, inspect(guarded, pretty: true, limit: :infinity)
      refute Map.has_key?(golden["observations"]["taint"] || %{}, "websock_adapter")
    end
  end

  # A build must lock, of every application a reviewed probe site belongs
  # to, a release no newer than the newest reviewed (@reviewed_newest), the
  # package under test included; past it the verdict says nothing about
  # these expectations.
  defp assert_reviewed_releases(golden) do
    locked = Map.put(golden["deps_lock"], golden["package"], golden["version"])

    for {app, newest} <- @reviewed_newest, version = locked[app] do
      assert Version.compare(version, newest) != :gt,
             "#{app} #{version} is newer than the newest reviewed #{newest}: review its " <>
               "probe sites (NccWorker.Portability.Probes, NccWorker.Portability.Guarded)"
    end
  end

  # --- the run -----------------------------------------------------------------

  defp build(ctx, package, version, variant, judge \\ nil) do
    work = Path.join(ctx.root, "run-#{System.os_time(:millisecond)}-#{package}-#{variant}")
    saved = Map.new(@env_vars, &{&1, System.get_env(&1)})
    System.put_env("HEX_HOME", ctx.seed)
    started = System.monotonic_time(:millisecond)

    try do
      {:ok, result} = NccWorker.Worker.run(input(work, package, version, variant, judge))
      total_ms = System.monotonic_time(:millisecond) - started
      result = result |> JSON.encode!() |> JSON.decode!()
      tb = result["toolchain_build"]
      assert is_map(tb), "#{package}: no toolchain_build in #{inspect(result, limit: 30)}"
      assert tb["status"] != "error", "#{package}: host compile failed: #{tb["reason"]}"
      keep_tarballs(work, ctx.seed)

      golden =
        result
        |> golden(tb, package, version, variant, ctx.tag)
        |> normalise(roots(work))

      {golden, tb |> stats(total_ms) |> Map.put("trace_bytes", trace_bytes(work))}
    after
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      unless System.get_env("NCC_PORTABILITY_GOLDENS_KEEP") == "1", do: remove(work)
    end
  end

  defp input(work, package, version, variant, judge) do
    input = %{
      run_id: "golden-#{package}-#{variant}",
      image: %{name: "golden", digest: "sha256:golden"},
      package: %{name: package, version: version},
      mode: "toolchain",
      optional_deps: variant,
      paths: %{work_dir: Path.join(work, "work"), output_dir: Path.join(work, "out")}
    }

    if judge, do: Map.put(input, :judge, judge), else: input
  end

  defp golden(result, tb, package, version, variant, tag) do
    obs = tb["compile_observations"] || %{}

    %{
      "package" => package,
      "version" => version,
      "optional_deps_variant" => variant,
      "platform" => tag,
      "status" => tb["status"],
      "reason" => tb["reason"],
      "rule1_reason" => tb["rule1_reason"],
      "compile_env" => decoded_compile_env(tb["compile_env"]),
      "compile_env_rule" => tb["compile_env_rule"],
      "trace_verdict" => trace_verdict(tb),
      "judge_compile" => get_in(obs, ["trace_stats", "judge_compile"]),
      "deps_lock" => lock_versions(tb["deps_lock"]),
      # What the client matches; asserted, never part of a golden (`compare/2`).
      "compile_inputs" => tb["compile_inputs"],
      "optional_deps" => Map.take(result["optional_deps"] || %{}, ["added", "dropped", "reason"]),
      "observations" => Map.delete(obs, "trace_stats")
    }
    |> put_present("foreign_priv", tb["foreign_priv"])
    |> put_present("foreign_priv_rule", tb["foreign_priv_rule"])
  end

  # nil adds nothing, so every committed golden stays as it is.
  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # The trace's own verdict, read back through `Worker.combine/2`: a trace
  # refusal always wins the reason (a refusal ordered before an unreadable
  # closure beam keeps that beam's problem in the observations), and
  # could-not-judge leaves problems.
  defp trace_verdict(tb) do
    obs = tb["compile_observations"] || %{}

    cond do
      obs == %{} -> "not_traced"
      Reasons.refusal?(tb["reason"]) -> "refused"
      (obs["problems"] || []) != [] -> "could_not_judge"
      tb["reason"] == Reasons.could_not_judge() -> "could_not_judge"
      true -> "pass"
    end
  end

  defp lock_versions(lock) when is_map(lock),
    do: Map.new(lock, fn {name, entry} -> {name, entry["version"]} end)

  defp lock_versions(_lock), do: %{}

  # The items as `app [path] = value`, values decoded, so a golden shows
  # what a client is matched on.
  defp decoded_compile_env(items) when is_list(items) do
    for %{"app" => app, "path" => path, "value" => value} <- items do
      decoded = value |> Base.url_decode64!(padding: false) |> :erlang.binary_to_term()
      "#{app} #{inspect(path)} = #{inspect(decoded)}"
    end
  end

  defp decoded_compile_env(_items), do: nil

  defp trace_bytes(work) do
    work
    |> Path.join("work/trace/*.jsonl")
    |> Path.wildcard()
    |> Enum.map(&File.stat!(&1).size)
    |> Enum.sum()
  end

  defp stats(tb, total_ms) do
    stats = get_in(tb, ["compile_observations", "trace_stats"]) || %{}
    Map.put(stats, "total_run_ms", total_ms)
  end

  # Tarballs this run downloaded seed the next run's cache (Hex checks
  # each against the registry before using it).
  defp keep_tarballs(work, seed) do
    dir = Path.join([work, "work", "hex-home", "packages", "hexpm"])

    for name <- File.ls!(dir),
        String.ends_with?(name, ".tar"),
        path = Path.join(dir, name),
        File.lstat!(path).type == :regular,
        do: File.cp!(path, Path.join([seed, "packages", "hexpm", name]))
  end

  defp remove(work) do
    System.cmd("chmod", ["-R", "u+w", work], stderr_to_stdout: true)
    File.rm_rf(work)
  end

  # --- normalising ---------------------------------------------------------------

  defp roots(work) do
    elixir = :code.lib_dir(:elixir) |> to_string() |> Path.dirname() |> Path.dirname()

    [
      {work, "<work>"},
      {System.tmp_dir!(), "<tmp>"},
      {elixir, "<elixir>"},
      {to_string(:code.root_dir()), "<otp>"},
      {System.user_home!(), "<home>"}
    ]
    |> Enum.flat_map(fn {path, name} -> [{real(path), name}, {path, name}] end)
    |> Enum.uniq()
    |> Enum.sort_by(fn {path, _} -> -byte_size(path) end)
  end

  defp real(path) do
    case System.cmd("realpath", [path], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> path
    end
  end

  defp normalise(term, roots) when is_map(term),
    do: Map.new(term, fn {k, v} -> {normalise(k, roots), normalise(v, roots)} end)

  defp normalise(term, roots) when is_list(term),
    do: term |> Enum.map(&normalise(&1, roots)) |> Enum.sort_by(&canonical/1)

  # Elixir numbers the modules it evaluates (`elixir_compiler_<n>`) in
  # compile order, which parallel compilation does not fix.
  defp normalise(term, roots) when is_binary(term) do
    roots
    |> Enum.reduce(term, fn {path, name}, acc -> String.replace(acc, path, name) end)
    |> String.replace(~r/elixir_compiler_\d+/, "elixir_compiler_N")
  end

  defp normalise(term, _roots), do: term

  # --- goldens and the report ------------------------------------------------------

  defp compare(tag, golden) do
    golden = Map.delete(golden, "compile_inputs")
    path = golden_path(tag, golden)
    body = canonical(golden) <> "\n"
    refute body =~ System.user_home!(), "an unnormalised path in #{path}"

    cond do
      System.get_env("NCC_PORTABILITY_GOLDENS_UPDATE") == "1" ->
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, body)

      not File.exists?(path) ->
        IO.puts(
          "no golden #{path} for this toolchain; NCC_PORTABILITY_GOLDENS_UPDATE=1 writes it"
        )

      true ->
        compare_file(path, body, golden)
    end
  end

  defp compare_file(path, body, golden) do
    old = JSON.decode!(File.read!(path))
    new = JSON.decode!(body)
    full = full_kinds(old) ++ full_kinds(new)

    if old["deps_lock"] == golden["deps_lock"],
      do: assert(stable(old, full) == stable(new, full), "#{path} differs:\n#{body}"),
      else: IO.puts("#{path}: Hex resolved a different lock, not compared (regenerate)")
  end

  # The part of a golden that repeats run after run. The golden keeps all of
  # it for review, but three parts vary between identical runs:
  #
  #   * a list the judge capped (`@caps`) keeps whichever entries came
  #     first, so a kind that is full in either golden is not compared;
  #   * reads a rebar3 child makes through erl_prim_loader with a truncated
  #     stack come and go with code loading order (grpcbox, certifi), so
  #     refusals with a truncated stack are left out;
  #   * a tainted dependency's reason is its first refusal, which can be one
  #     of those, so taint compares by dependency only, and a dependency
  #     whose only refusals are such truncated-stack reads is left out
  #     (it is tainted in one run and clean in the next, grpcbox via sentry).
  defp stable(golden, full) do
    obs = golden["observations"]

    lists =
      for {kind, _cap} <- @caps,
          kind not in full,
          into: %{},
          do: {kind, stable_list(kind, obs[kind] || [])}

    golden
    |> Map.delete("observations")
    |> Map.merge(lists)
    |> Map.merge(%{
      "taint" => stable_taint(obs["taint"], obs["refusals"] || []),
      "problems" => obs["problems"],
      "native_libs" => obs["native_libs"],
      "nif_check" => obs["nif_check"]
    })
  end

  defp stable_taint(taint, refusals) do
    firm =
      for r <- refusals,
          not (r["reason"] =~ "(truncated stack"),
          into: MapSet.new(),
          do: r["owner"]

    taint
    |> Enum.reject(fn {dep, reason} ->
      reason =~ "(truncated stack" and not MapSet.member?(firm, dep)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp full_kinds(golden),
    do: for({kind, cap} <- @caps, length(golden["observations"][kind] || []) >= cap, do: kind)

  defp stable_list("refusals", list),
    do: Enum.reject(list, &(&1["reason"] =~ "(truncated stack"))

  defp stable_list(_kind, list), do: list

  defp golden_path(tag, golden) do
    dir =
      System.get_env("NCC_PORTABILITY_GOLDENS_DIR") ||
        Path.expand("../../fixtures/portability_goldens", __DIR__)

    name = "#{golden["package"]}-#{golden["version"]}-#{golden["optional_deps_variant"]}.json"
    Path.join([dir, tag, name])
  end

  defp report(ctx, golden, stats) do
    dir = Path.join([ctx.root, "report", ctx.tag])
    File.mkdir_p!(dir)

    row =
      Map.put(
        Map.take(golden, ~w(package version optional_deps_variant status reason trace_verdict)),
        "trace_stats",
        stats
      )

    name = "#{golden["package"]}-#{golden["optional_deps_variant"]}.json"
    File.write!(Path.join(dir, name), canonical(row) <> "\n")

    IO.puts(
      "golden #{ctx.tag} #{golden["package"]} #{golden["optional_deps_variant"]}: " <>
        "trace=#{golden["trace_verdict"]} status=#{golden["status"]} reason=#{golden["reason"]} " <>
        "calls=#{stats["calls"]} wall_ms=#{stats["wall_ms"]} total_ms=#{stats["total_run_ms"]}"
    )
  end

  defp platform_tag do
    {_, os} = :os.type()
    "#{os}-elixir-#{System.version()}-otp-#{System.otp_release()}"
  end

  # JSON with sorted keys, one entry per line: the same term always gives
  # the same bytes.
  defp canonical(term), do: term |> pretty("") |> IO.iodata_to_binary()

  defp pretty(map, _indent) when is_map(map) and map_size(map) == 0, do: "{}"

  defp pretty(map, indent) when is_map(map) do
    inner = indent <> "  "

    entries =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [inner, JSON.encode!(to_string(k)), ": ", pretty(v, inner)] end)
      |> Enum.intersperse(",\n")

    ["{\n", entries, "\n", indent, "}"]
  end

  defp pretty([], _indent), do: "[]"

  defp pretty(list, indent) when is_list(list) do
    inner = indent <> "  "
    entries = list |> Enum.map(&[inner, pretty(&1, inner)]) |> Enum.intersperse(",\n")
    ["[\n", entries, "\n", indent, "]"]
  end

  defp pretty(term, _indent), do: JSON.encode!(term)
end
