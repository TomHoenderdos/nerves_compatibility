defmodule Portal.Precompiled.ManifestEntryTest do
  # The kind of a format-3 entry and the writer's invariants (manifest
  # format 3 design, 2.3).
  use ExUnit.Case, async: true

  alias Portal.Precompiled.ManifestEntry

  @build %{"elixir" => "1.20.5", "otp" => "28", "run_id" => "r1"}
  @base %{"target" => "pure_elixir", "ebin" => [], "priv" => [], "build" => @build}
  @foreign [%{"app" => "kino", "path" => "priv/x", "sha256" => "s", "size" => 1, "mode" => 420}]
  @relocation %{"deps" => "d", "build" => "b", "second" => %{}, "third" => %{}, "files" => []}

  defp put_build(entry, key, value), do: put_in(entry, ["build", key], value)

  defp markers do
    %{
      host_native: &Map.put(&1, "target", "host_native"),
      foreign_entries: &Map.put(&1, "foreign_priv", @foreign),
      foreign_target: &put_in(&1, ["build", "foreign_priv_target"], "kino"),
      relocated: &Map.put(&1, "relocation", @relocation)
    }
  end

  defp kind_of(marker) do
    case marker do
      :host_native -> :host_native
      :relocated -> :relocated
      _foreign -> :foreign
    end
  end

  describe "kind/1" do
    test "no marker is regular, and each marker alone is its kind" do
      assert ManifestEntry.kind(@base) == :regular

      for {marker, put} <- markers(),
          do: assert(ManifestEntry.kind(put.(@base)) == kind_of(marker), inspect(marker))
    end

    test "markers of two or three kinds are malformed, counted rather than matched in order" do
      kinds = [:host_native, :foreign_entries, :relocated]

      for a <- kinds, b <- kinds, a < b do
        entry = @base |> markers()[a].() |> markers()[b].()
        assert ManifestEntry.kind(entry) == :malformed, inspect({a, b})
      end

      for target <- [:foreign_entries, :foreign_target],
          other <- [:host_native, :relocated] do
        entry = @base |> markers()[target].() |> markers()[other].()
        assert ManifestEntry.kind(entry) == :malformed, inspect({target, other})
      end

      all = Enum.reduce(Map.values(markers()), @base, fn put, entry -> put.(entry) end)
      assert ManifestEntry.kind(all) == :malformed
    end

    test "both foreign markers are one kind" do
      entry = @base |> markers().foreign_entries.() |> markers().foreign_target.()
      assert ManifestEntry.kind(entry) == :foreign
    end

    test "relocation counts only as a map; any other value is malformed" do
      for value <- [nil, [], ["x"], "x", 1] do
        assert ManifestEntry.kind(Map.put(@base, "relocation", value)) == :malformed,
               inspect(value)
      end
    end

    test "foreign_priv counts as a non-empty list; absent, null or empty is no marker" do
      assert ManifestEntry.kind(Map.put(@base, "foreign_priv", nil)) == :regular
      assert ManifestEntry.kind(Map.put(@base, "foreign_priv", [])) == :regular

      for value <- [%{}, %{"app" => "kino"}, "x", 1, true] do
        assert ManifestEntry.kind(Map.put(@base, "foreign_priv", value)) == :malformed,
               inspect(value)
      end
    end

    test "build.foreign_priv_target counts as a string; any other value is malformed" do
      for value <- [nil, 1, ["kino"], %{}, true] do
        assert ManifestEntry.kind(put_build(@base, "foreign_priv_target", value)) == :malformed,
               inspect(value)
      end
    end

    test "closure_only is absent or a boolean; anything else is malformed" do
      for value <- [true, false],
          do: assert(ManifestEntry.kind(Map.put(@base, "closure_only", value)) == :regular)

      for value <- ["yes", "true", 1, nil, [], %{}] do
        assert ManifestEntry.kind(Map.put(@base, "closure_only", value)) == :malformed,
               inspect(value)
      end
    end

    test "a build that is not a map is malformed, and so is an entry that is not a map" do
      for value <- [nil, [], "x", 1] do
        assert ManifestEntry.kind(Map.put(@base, "build", value)) == :malformed, inspect(value)
      end

      assert ManifestEntry.kind(Map.delete(@base, "build")) == :malformed
      assert ManifestEntry.kind(nil) == :malformed
      assert ManifestEntry.kind([@base]) == :malformed
    end

    test "a target that is not a string is no marker" do
      for value <- [nil, 1, ["host_native"], %{}],
          do: assert(ManifestEntry.kind(Map.put(@base, "target", value)) == :regular)
    end

    # As the client's kind/1 (precompiled 561d3b9): "host" is a host
    # project's own system name, no build target; as a regular build it
    # would pass the target rule on any host.
    test "target \"host\" is malformed, whatever else the entry carries" do
      host = Map.put(@base, "target", "host")
      assert ManifestEntry.kind(host) == :malformed

      for {marker, put} <- markers(), marker != :host_native do
        assert ManifestEntry.kind(put.(host)) == :malformed, inspect(marker)
      end

      assert ManifestEntry.kind(Map.put(host, "closure_only", true)) == :malformed

      assert ManifestEntry.kind(put_build(host, "erl_compiler_options", ["deterministic"])) ==
               :malformed

      for target <- ["Host", "host_native", "hosts", "pure_elixir", "nerves_system_rpi4"],
          do: refute(ManifestEntry.kind(Map.put(@base, "target", target)) == :malformed)
    end
  end

  describe "sibling?/1" do
    test "an entry is a sibling when its build has erl_compiler_options that are not null" do
      assert ManifestEntry.sibling?(put_build(@base, "erl_compiler_options", ["deterministic"]))
      assert ManifestEntry.sibling?(put_build(@base, "erl_compiler_options", []))
      refute ManifestEntry.sibling?(put_build(@base, "erl_compiler_options", nil))
      refute ManifestEntry.sibling?(@base)
      refute ManifestEntry.sibling?(Map.put(@base, "build", nil))
    end
  end

  describe "check/2 and render/2" do
    @regular %{kind: :regular, sibling: false, closure: false}

    defp place(fields), do: Map.merge(@regular, Map.new(fields))

    test "render drops the writer's atom keys and marks a closure build" do
      build = Map.merge(@base, %{closure_only: true, foreign: false, relocated: false})

      assert ManifestEntry.render(@regular, build) == {:ok, @base}

      assert ManifestEntry.render(place(closure: true), build) ==
               {:ok, Map.put(@base, "closure_only", true)}
    end

    test "I1: a regular place refuses any kind marker and any erl_compiler_options" do
      for {marker, put} <- markers() do
        assert {:error, {:kind, _}} = ManifestEntry.render(@regular, put.(@base)), inspect(marker)
      end

      for options <- [["deterministic"], nil, []] do
        assert ManifestEntry.render(@regular, put_build(@base, "erl_compiler_options", options)) ==
                 {:error, :options}
      end
    end

    test "I2: a sibling needs exactly the known erl_compiler_options" do
      sibling = place(sibling: true)

      # Review N1: exactly `DeterministicBeams.options()`, as the client's
      # `deterministic_ok/2` takes it; a repeat is a miss there, so none here.
      for options <- [
            nil,
            [],
            ["deterministic", "bogus"],
            ["bogus"],
            ["deterministic", "deterministic"],
            "deterministic",
            %{}
          ] do
        entry = put_build(@base, "erl_compiler_options", options)

        assert ManifestEntry.render(sibling, entry) == {:error, :sibling_options},
               inspect(options)
      end

      assert ManifestEntry.render(sibling, @base) == {:error, :sibling_options}

      good = put_build(@base, "erl_compiler_options", ["deterministic"])
      assert ManifestEntry.render(sibling, good) == {:ok, good}

      foreign = markers().foreign_target.(good)
      assert ManifestEntry.render(%{sibling | kind: :foreign}, foreign) == {:ok, foreign}
    end

    test "I6: closure_only is true on a closure build and absent on any other" do
      assert ManifestEntry.check(place(closure: true), @base) == {:error, :closure_only}

      assert ManifestEntry.check(place(closure: true), Map.put(@base, "closure_only", false)) ==
               {:error, :closure_only}

      assert ManifestEntry.check(place(closure: true), Map.put(@base, "closure_only", true)) ==
               :ok

      for flag <- [true, false] do
        assert ManifestEntry.render(@regular, Map.put(@base, "closure_only", flag)) ==
                 {:error, :closure_only}
      end

      for flag <- ["yes", 1, nil] do
        assert ManifestEntry.render(place(closure: true), Map.put(@base, "closure_only", flag)) ==
                 {:ok, Map.put(@base, "closure_only", true)}

        assert ManifestEntry.check(place(closure: true), Map.put(@base, "closure_only", flag)) ==
                 {:error, :malformed}
      end
    end

    test "I3, I4, I5: each kind's place refuses another kind's fields" do
      foreign = markers().foreign_entries.(@base)
      relocated = markers().relocated.(@base)
      host_native = markers().host_native.(@base)

      assert ManifestEntry.render(place(kind: :foreign), foreign) == {:ok, foreign}
      assert ManifestEntry.render(place(kind: :relocated), relocated) == {:ok, relocated}
      assert ManifestEntry.render(place(kind: :host_native), host_native) == {:ok, host_native}

      assert ManifestEntry.render(place(kind: :foreign), markers().relocated.(foreign)) ==
               {:error, :malformed}

      assert ManifestEntry.render(
               place(kind: :relocated),
               put_build(relocated, "erl_compiler_options", ["deterministic"])
             ) == {:error, :options}

      assert ManifestEntry.render(
               place(kind: :relocated, sibling: true),
               put_build(relocated, "erl_compiler_options", ["deterministic"])
             ) == {:error, :sibling_kind}

      for put <- [markers().foreign_entries, markers().foreign_target, markers().relocated] do
        assert ManifestEntry.render(place(kind: :host_native), put.(host_native)) ==
                 {:error, :malformed}
      end

      assert ManifestEntry.render(
               place(kind: :host_native),
               put_build(host_native, "erl_compiler_options", ["deterministic"])
             ) == {:error, :options}

      assert ManifestEntry.render(place(kind: :foreign), @base) == {:error, {:kind, :regular}}
      assert ManifestEntry.render(place(kind: :host_native), @base) == {:error, {:kind, :regular}}
    end
  end
end
