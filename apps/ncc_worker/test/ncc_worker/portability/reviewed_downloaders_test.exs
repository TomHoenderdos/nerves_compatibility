defmodule NccWorker.Portability.ReviewedDownloadersTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.ReviewedDownloaders

  @rp "0efa66bc2a4206aec64a2c422ca0b1d69bdc411c7b359ec928feb889357b4abb"

  test "the reviewed releases, by version and outer checksum" do
    pinned =
      for {app, releases} <- ReviewedDownloaders.reviewed(),
          %{version: version, checksum: sum} <- releases,
          do: {app, version, sum}

    assert Enum.sort(pinned) ==
             Enum.sort([
               {"cc_precompiler", "0.1.10",
                "f6e046254e53cd6b41c6bacd70ae728011aa82b2742a80d6e2214855c6e06b22"},
               {"cc_precompiler", "0.1.11",
                "3427232caf0835f94680e5bcf082408a70b48ad68a5f5c0b02a3bea9f3a075b9"},
               {"elixir_make", "0.10.1",
                "ce1eaa234bc87f0279718e793fd6f8ad35b4e8ee8d412329e3879eee8d40adba"},
               {"rustler_precompiled", "0.8.2",
                "63d1bd5f8e23096d1ff851839923162096364bac8656a4a3c00d1fff8e83ee0a"},
               {"rustler_precompiled", "0.9.0",
                "471d97315bd3bf7b64623418b3693eedd8e47de3d1cb79a0ac8f9da7d770d94c"},
               {"rustler_precompiled", "0.10.1", @rp}
             ])

    assert ReviewedDownloaders.apps() == ["cc_precompiler", "elixir_make", "rustler_precompiled"]
  end

  test "only the exact locked release: name, version and outer checksum" do
    locked = %{name: "rustler_precompiled", version: "0.10.1", checksum: @rp}
    assert %{version: "0.10.1"} = ReviewedDownloaders.release("rustler_precompiled", locked)

    for other <- [
          %{locked | checksum: String.duplicate("0", 64)},
          %{locked | version: "0.10.0"},
          %{locked | name: "rustler_precompiled_fork"},
          nil
        ] do
      assert ReviewedDownloaders.release("rustler_precompiled", other) == nil, inspect(other)
    end
  end

  test "every review lists the triple's overrides as inputs, never as sources" do
    for {app, releases} <- ReviewedDownloaders.reviewed(), review <- releases do
      overrides =
        if app == "elixir_make", do: [], else: ~w(TARGET_ARCH TARGET_OS TARGET_ABI)

      for name <- overrides do
        assert name in review.env_inputs, inspect({app, review.version, name})
      end

      assert MapSet.disjoint?(MapSet.new(review.env_inputs), MapSet.new(review.env_sources))
    end

    # 0.8.2 reads neither the IP family nor NO_PROXY.
    [old | _] = ReviewedDownloaders.reviewed()["rustler_precompiled"]
    refute "RUSTLER_PRECOMPILED_IPFAMILY" in old.env_sources
  end
end
