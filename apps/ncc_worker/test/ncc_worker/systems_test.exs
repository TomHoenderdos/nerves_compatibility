defmodule NccWorker.SystemsTest do
  use ExUnit.Case, async: true

  alias NccWorker.Systems

  describe "default/0" do
    # Architecture per default system. Duplicated from
    # Portal.Catalog.Architecture on purpose -- ncc_worker does not depend on
    # portal, and this test is about the worker's own choice of systems rather
    # than about how the portal labels them.
    @arch %{
      "nerves_system_bbb" => "arm32",
      "nerves_system_mangopi_mq_pro" => "riscv64",
      "nerves_system_qemu_aarch64" => "arm64",
      "nerves_system_rpi" => "arm32",
      "nerves_system_rpi0" => "arm32",
      "nerves_system_rpi0_2" => "arm64",
      "nerves_system_rpi2" => "arm32",
      "nerves_system_rpi3" => "arm32",
      "nerves_system_rpi3a" => "arm32",
      "nerves_system_rpi4" => "arm64",
      "nerves_system_rpi5" => "arm64",
      "nerves_system_trellis" => "arm32",
      "nerves_system_x86_64" => "x86_64"
    }

    test "covers every architecture" do
      # A package missing a precompiled NIF for one architecture has to show up
      # somewhere. Dropping the last system of an architecture fails here.
      arches = Enum.map(Systems.default(), &Map.fetch!(@arch, &1.name))

      assert Enum.sort(Enum.uniq(arches)) == ["arm32", "arm64", "riscv64", "x86_64"]
    end

    test "includes rpi0 and rpi, the armv6 systems" do
      names = Enum.map(Systems.default(), & &1.name)
      assert "nerves_system_rpi0" in names
      assert "nerves_system_rpi" in names
    end

    test "includes rpi2, rpi3 and rpi3a, so older Raspberry Pi users get a hit" do
      names = Enum.map(Systems.default(), & &1.name)

      for name <- ~w(nerves_system_rpi2 nerves_system_rpi3 nerves_system_rpi3a) do
        assert name in names
      end
    end

    test "includes rpi0_2, aarch64 like rpi4, so Zero 2 W users get a hit" do
      names = Enum.map(Systems.default(), & &1.name)
      assert "nerves_system_rpi0_2" in names
    end

    test "leaves out grisp2 while its release still rejects Nerves 2" do
      # nerves_system_grisp2 0.18.0 requires `nerves ~> 1.11`. Every default
      # system shares one generated mix.exs, so it would break resolution for
      # the whole run, not just the grisp2 target.
      names = Enum.map(Systems.default(), & &1.name)
      refute "nerves_system_grisp2" in names
    end

    test "includes trellis, the Nerves Starter Kit board" do
      names = Enum.map(Systems.default(), & &1.name)
      assert "nerves_system_trellis" in names
    end

    test "every default is a member of all/0" do
      assert Enum.all?(Systems.default(), &(&1 in Systems.all()))
    end

    test "every system but grisp2 is a default" do
      assert Enum.map(Systems.all() -- Systems.default(), & &1.name) == ["nerves_system_grisp2"]
    end
  end

  describe "all/0" do
    test "is in alphabetical order, the order results come back in" do
      names = Enum.map(Systems.all(), & &1.name)
      assert names == Enum.sort(names)
    end
  end

  describe "select/1" do
    test "nil falls back to the defaults" do
      assert Systems.select(nil) == Systems.default()
    end

    test "filters all/0 by system package name" do
      assert Systems.select(["nerves_system_bbb", "nerves_system_trellis"]) == [
               %{name: "nerves_system_bbb", target: "bbb"},
               %{name: "nerves_system_trellis", target: "trellis"}
             ]
    end

    test "returns all/0 order regardless of how the caller ordered the filter" do
      forward = Systems.select(["nerves_system_bbb", "nerves_system_x86_64"])
      reversed = Systems.select(["nerves_system_x86_64", "nerves_system_bbb"])

      assert forward == reversed
    end

    test "drops names that match no known system" do
      assert Systems.select(["nerves_system_not_a_thing"]) == []
    end

    test "an empty filter selects nothing rather than everything" do
      assert Systems.select([]) == []
    end
  end

  describe "targets/1" do
    test "maps systems to the target names mix nerves.new expects" do
      assert Systems.targets(Systems.select(["nerves_system_trellis"])) == ["trellis"]
    end

    test "every system's target is the name minus the nerves_system_ prefix" do
      # mix nerves.new's own target->package mapping follows this convention.
      # A system that breaks it would generate a mix.exs missing that dep.
      for %{name: name, target: target} <- Systems.all() do
        assert String.replace_prefix(name, "nerves_system_", "") == target
      end
    end
  end
end
