defmodule NccWorker.FirmwareJudgeTest do
  use ExUnit.Case, async: true

  alias NccWorker.FirmwareJudge

  describe "classes/1" do
    test "a compile-time probe, in any of its shapes" do
      for text <- [
            "compile-time probe of a module the trace loaded: httpc (inets)",
            "compile-time probe of an OTP application outside the closure: wx",
            "compile-time probe of whether a module is loaded: Jason",
            "pkg: compile-time call into a module the trace loaded: crypto:info/0 (crypto)",
            "compile-time list of the loaded modules: code:all_loaded/0"
          ] do
        assert FirmwareJudge.classes([text]) == ["probe"], text
      end
    end

    test "a rebar3 rule or plugin" do
      for text <- [
            "rebar3 build runs plugins",
            "rebar3 build runs pre_hooks",
            "rebar3 build evaluates rebar.config.script",
            "rebar3 build uses platform_define",
            "rebar3 build runs plugin rebar3_dirs 0.1.0, a release not reviewed",
            "yamerl: rebar3 plugin rebar3_hex 7.0.8: no cached Hex tarball"
          ] do
        assert FirmwareJudge.classes([text]) == ["plugins_hooks"], text
      end
    end

    test "a dependency's taint counts only when its own reason is a probe or a rebar3 rule" do
      assert FirmwareJudge.classes([
               "closure dependency observed the host: crc32cer (rebar3 build runs pre_hooks)"
             ]) == ["taint"]

      assert FirmwareJudge.classes([
               "closure dependency observed the host: x (compile-time probe of a module the trace loaded: httpc (inets))"
             ]) == ["taint"]

      for text <- [
            "closure dependency observed the host: muontrap (compile-time host read: Mix.target/0)",
            "closure dependency observed the host: membrane_core (bakes the build path: X)"
          ] do
        assert FirmwareJudge.classes([text]) == [], text
      end
    end

    # Review N5: an unreadable probe event is a probe nobody could judge.
    test "an unreadable probe event is a probe" do
      assert FirmwareJudge.classes(["unreadable probe event: \"code:which/1\""]) == ["probe"]
    end

    test "every other refusal is no class, and classes are sorted and unique" do
      assert FirmwareJudge.classes([
               "compile-time host read: os:getenv/1 (HOME)",
               "portability could not be judged",
               "calls a NIF or port driver"
             ]) == []

      assert FirmwareJudge.classes([
               "rebar3 build runs plugins",
               "compile-time probe of whether a module is loaded: Jason",
               "rebar3 build runs pre_hooks"
             ]) == ["plugins_hooks", "probe"]
    end
  end

  # S8 review R5 and N9: a probe or rebar3 text whose owner is a dependency
  # is that dependency's taint (its own system's), not the package's probe
  # (every system of the version); an unowned or `outside` one stays the
  # package's.
  describe "classes/2" do
    test "a text another app owns is a taint, the package's own or an unowned one is not" do
      probe = "compile-time probe of a module the trace loaded: httpc (inets)"
      assert FirmwareJudge.classes(["dep: " <> probe], "pkg") == ["taint"]
      assert FirmwareJudge.classes(["pkg: " <> probe], "pkg") == ["probe"]
      assert FirmwareJudge.classes(["outside: " <> probe], "pkg") == ["probe"]
      assert FirmwareJudge.classes([probe], "pkg") == ["probe"]
      assert FirmwareJudge.classes(["dep: rebar3 build runs plugins"], "pkg") == ["taint"]
      assert FirmwareJudge.classes(["dep: compile-time host read: os:getenv/1"], "pkg") == []
    end
  end

  # Stream S12: a taint refusal is scoped by the portal to the closures that
  # hold the tainting dependency at the same release, so the record names it.
  describe "taints/2" do
    test "the closure dependencies whose taint gives the class, sorted and once each" do
      probe = "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"

      assert FirmwareJudge.taints(
               [
                 "closure dependency observed the host: nerves_motd (#{probe})",
                 "nerves_motd: " <> probe,
                 "crc32cer: rebar3 build runs pre_hooks",
                 "closure dependency observed the host: muontrap (compile-time host read: x)",
                 "membrane_core: bakes the build path: X",
                 "pkg: " <> probe,
                 "outside: " <> probe,
                 probe
               ],
               "pkg"
             ) == ["crc32cer", "nerves_motd"]
    end

    test "no taint gives none" do
      assert FirmwareJudge.taints(["rebar3 build runs plugins"], "pkg") == []
      assert FirmwareJudge.taints([], "pkg") == []
    end
  end

  describe "texts/1" do
    test "the verdict's reason, refusals, problems and taint, each taint as the refusal names it" do
      verdict = %{
        reason: "portability could not be judged",
        observations: %{
          "refusals" => [%{"owner" => "pkg", "reason" => "rebar3 build runs plugins"}, "odd"],
          "problems" => ["pkg: compile-time probe of whether a module is loaded: X", 7],
          "taint" => %{"crc32cer" => "rebar3 build runs pre_hooks"}
        }
      }

      assert FirmwareJudge.texts(verdict) == [
               "portability could not be judged",
               "pkg: rebar3 build runs plugins",
               "pkg: compile-time probe of whether a module is loaded: X",
               "closure dependency observed the host: crc32cer (rebar3 build runs pre_hooks)"
             ]
    end

    # Review S1 and N5: the target verdict's uncut `refusal_texts` and the
    # rebar3 record count too, so a host read listed first, or a probe past
    # the problems' cut, hides nothing.
    test "the uncut refusal texts and every recorded rebar3 refusal" do
      verdict = %{
        reason: "compile-time host read: os:getenv/1 (HOME)",
        refusal_texts: [
          "compile-time host read: os:getenv/1 (HOME)",
          "pkg: compile-time probe of whether a module is loaded: X"
        ],
        observations: %{"rebar" => %{"pkg" => "rebar3 build runs plugins", "dep" => 7}}
      }

      texts = FirmwareJudge.texts(verdict)
      assert "pkg: compile-time probe of whether a module is loaded: X" in texts
      assert "pkg: rebar3 build runs plugins" in texts
      assert FirmwareJudge.classes(texts) == ["plugins_hooks", "probe"]
    end

    # S12 fix round 1, review W3: a probe the trace kept as an observation
    # (`probe_inputs`) never became an item on a refused verdict, so it is a
    # refusal text again, whatever the verdict's own reason.
    test "the probes the trace kept as observations, each as its owner's refusal" do
      probe = "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"

      verdict = %{
        reason: "portability could not be judged",
        observations: %{},
        probe_refusals: ["pkg: " <> probe, "dep: " <> probe, 7]
      }

      texts = FirmwareJudge.texts(verdict)
      assert texts == ["portability could not be judged", "pkg: " <> probe, "dep: " <> probe]
      assert FirmwareJudge.classes(texts, "pkg") == ["probe", "taint"]
      assert FirmwareJudge.taints(texts, "pkg") == ["dep"]
    end

    test "a verdict without observations has only its reason" do
      assert FirmwareJudge.texts(%{reason: "rebar3 build runs plugins"}) == [
               "rebar3 build runs plugins"
             ]

      assert FirmwareJudge.texts(%{reason: nil, observations: nil}) == []
    end
  end

  # Stream S17 (nerves_motd 0.1.18): nerves_time_zones' make writes into its
  # own source dir, so the native output check refuses every closure that
  # holds it. Its class "probe" comes only from the Igniter probe the trace
  # kept for a compile input (W3), which a pass records as an item.
  describe "causes/2" do
    @tree "natively built dependency's source tree is not its verified tarball's: "
    @igniter "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"
    @ntz %{app: "nerves_time_zones", version: "0.3.11"}

    defp tree_refusal(extra \\ %{}) do
      Map.merge(
        %{
          status: :skip,
          reason: @tree <> "nerves_time_zones",
          observations: %{},
          refusal_texts: [@tree <> "nerves_time_zones"],
          probe_refusals: ["pkg: " <> @igniter],
          native_causes: [@ntz]
        },
        extra
      )
    end

    test "a tree refusal whose class comes only from the kept probes names its releases" do
      assert FirmwareJudge.causes(tree_refusal(), "pkg") == [@ntz]

      zoneinfo = %{app: "zoneinfo", version: "0.1.8"}

      assert FirmwareJudge.causes(tree_refusal(%{native_causes: [@ntz, zoneinfo]}), "pkg") ==
               [@ntz, zoneinfo]

      # The reason names the first release.
      assert FirmwareJudge.causes(tree_refusal(%{native_causes: [zoneinfo, @ntz]}), "pkg") == nil
    end

    test "a probe refused on its merits, a rebar3 rule or a taint names none" do
      for texts <- [
            ["pkg: compile-time probe of whether a module is loaded: Jason"],
            ["rebar3 build runs plugins"],
            ["closure dependency observed the host: crc32cer (rebar3 build runs pre_hooks)"]
          ] do
        verdict = tree_refusal(%{refusal_texts: [@tree <> "nerves_time_zones" | texts]})
        assert FirmwareJudge.causes(verdict, "pkg") == nil, inspect(texts)
      end

      problems = %{"problems" => ["pkg: compile-time list of the loaded modules"]}
      assert FirmwareJudge.causes(tree_refusal(%{observations: problems}), "pkg") == nil
    end

    test "a dependency's kept probe is its taint and names none" do
      verdict = tree_refusal(%{probe_refusals: ["dep: " <> @igniter]})
      assert FirmwareJudge.classes(FirmwareJudge.texts(verdict), "pkg") == ["taint"]
      assert FirmwareJudge.causes(verdict, "pkg") == nil

      both = tree_refusal(%{probe_refusals: ["pkg: " <> @igniter, "dep: " <> @igniter]})
      assert FirmwareJudge.causes(both, "pkg") == nil
    end

    test "no kept probe, another reason, a pass or no package names none" do
      assert FirmwareJudge.causes(tree_refusal(%{probe_refusals: []}), "pkg") == nil

      for reason <- ["portability could not be judged", @tree <> "zoneinfo", nil] do
        assert FirmwareJudge.causes(tree_refusal(%{reason: reason}), "pkg") == nil
      end

      for causes <- [nil, [], [%{app: "Bad", version: "1"}], [%{app: "ntz"}], ["ntz"]] do
        assert FirmwareJudge.causes(tree_refusal(%{native_causes: causes}), "pkg") == nil
      end

      pass = %{status: :pass, reason: nil, probe_refusals: ["pkg: " <> @igniter]}
      assert FirmwareJudge.causes(pass, "pkg") == nil
      assert FirmwareJudge.causes(tree_refusal(), nil) == nil
    end
  end
end
