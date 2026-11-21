defmodule Portal.BuilderJudgeInputTest do
  # Not async: swaps the `Portal.Builder` application env. A data case: the
  # judge options read the `foreign_priv_enabled` setting.
  use Portal.DataCase, async: false

  alias Portal.Builder

  setup do
    previous = Application.get_env(:portal, Builder, [])
    on_exit(fn -> Application.put_env(:portal, Builder, previous) end)
    %{previous: previous}
  end

  @job %{
    run_id: "r1",
    image_name: "ncc-worker",
    image_digest: "sha256:x",
    package: %{"name" => "jason", "version" => "1.4.4", "source" => "hex"},
    systems_filter: nil,
    mode: "toolchain"
  }

  test "off by default: no judge options for any build", %{previous: previous} do
    Application.put_env(:portal, Builder, Keyword.delete(previous, :judge_makefile_rule2))

    for mode <- ["toolchain", nil, "argus_only", "warm_nerves"],
        do: assert(Builder.judge_input(mode) == nil, inspect(mode))
  end

  test "NCC_JUDGE_GLEAM on: toolchain builds are asked to build Gleam packages",
       %{previous: previous} do
    Application.put_env(
      :portal,
      Builder,
      previous |> Keyword.delete(:judge_makefile_rule2) |> Keyword.put(:judge_gleam, true)
    )

    assert Builder.judge_input("toolchain") == %{"gleam" => true}

    for mode <- [nil, "argus_only", "warm_nerves"],
        do: assert(Builder.judge_input(mode) == nil, inspect(mode))
  end

  test "on: toolchain builds only", %{previous: previous} do
    Application.put_env(:portal, Builder, Keyword.put(previous, :judge_makefile_rule2, true))
    assert Builder.judge_input("toolchain") == %{"makefile_rule2" => true}

    for mode <- [nil, "argus_only", "warm_nerves"],
        do: assert(Builder.judge_input(mode) == nil, inspect(mode))
  end

  # Foreign priv spec 3.1, gate 1: the flag goes to toolchain builds (pinned
  # toolchain builds are `mode: "toolchain"` too) while the setting is on,
  # never from a host env var.
  test "foreign_priv: toolchain builds only, and only with the setting on", %{previous: previous} do
    Application.put_env(:portal, Builder, Keyword.delete(previous, :judge_makefile_rule2))
    {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: false})
    assert Builder.judge_input("toolchain") == nil

    {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: true})
    assert Builder.judge_input("toolchain") == %{"foreign_priv" => true}

    for mode <- [nil, "argus_only", "warm_nerves", "host_native"],
        do: assert(Builder.judge_input(mode) == nil, inspect(mode))

    Application.put_env(:portal, Builder, Keyword.put(previous, :judge_makefile_rule2, true))

    assert Builder.judge_input("toolchain") == %{
             "foreign_priv" => true,
             "makefile_rule2" => true
           }
  end

  test "worker_input carries judge only when set" do
    input = Builder.worker_input(Map.put(@job, :judge, %{"makefile_rule2" => true}))
    assert input["judge"] == %{"makefile_rule2" => true}
    refute Map.has_key?(Builder.worker_input(@job), "judge")
  end
end
