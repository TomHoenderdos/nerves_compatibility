defmodule Portal.Precompiled.NoRootWriterTest do
  use ExUnit.Case, async: true

  # The batch signer can produce no root. Roots come from the offline
  # ceremony (ops/precompiled-root.exs) as committed files.
  @lib Path.expand("../../../lib", __DIR__)

  test "Root builds no payload and the rotate task is gone" do
    Code.ensure_loaded!(Portal.Precompiled.Root)
    refute function_exported?(Portal.Precompiled.Root, :payload, 1)
    refute function_exported?(Portal.Precompiled.Root, :payload, 3)
    refute Code.ensure_loaded?(Mix.Tasks.Portal.Precompiled.RootRotate)
  end

  test "under Portal.Precompiled only root.ex names the roles key" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "portal/precompiled/**/*.ex")),
          Path.basename(file) != "root.ex",
          File.read!(file) =~ ~s("roles"),
          do: Path.relative_to(file, @lib)

    assert offenders == []
  end

  test "no code under lib calls Root.payload" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          File.read!(file) =~ ~r/Root\.payload\(/,
          do: Path.relative_to(file, @lib)

    assert offenders == []
  end
end
