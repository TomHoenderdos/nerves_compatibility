defmodule Portal.Precompiled.StreamTest do
  use ExUnit.Case, async: false

  alias Portal.Precompiled.Stream

  test "format of each stream" do
    previous = Application.get_env(:portal, Portal.Precompiled.Manifests)
    Application.put_env(:portal, Portal.Precompiled.Manifests, format: 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, Portal.Precompiled.Manifests, previous),
        else: Application.delete_env(:portal, Portal.Precompiled.Manifests)
    end)

    assert Stream.format(:official) == 2
    assert Stream.format(:beta) == 3
  end
end
