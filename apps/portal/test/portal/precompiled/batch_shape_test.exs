defmodule Portal.Precompiled.BatchShapeTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.BatchShape

  @shapes Path.expand("../../fixtures/precompiled/batch_shapes.json", __DIR__)
          |> File.read!()
          |> JSON.decode!()

  test "every valid shape passes" do
    for doc <- @shapes["valid"], do: assert({:ok, _} = BatchShape.check(JSON.encode!(doc)))
  end

  test "every invalid shape is refused, naming its field" do
    for %{"why" => why, "doc" => doc} <- @shapes["invalid"] do
      assert {:error, msg} = BatchShape.check(JSON.encode!(doc))
      assert msg =~ why, "#{why}: #{msg}"
    end
  end

  test "over 8 MiB, or not JSON" do
    assert {:error, "batch payload over 8 MiB"} = BatchShape.check(:binary.copy("a", 8_388_609))
    assert {:error, _} = BatchShape.check("{")
    assert {:error, _} = BatchShape.check("[]")
    assert {:error, _} = BatchShape.check(nil)
  end

  test "the decoded document is returned" do
    [doc | _] = @shapes["valid"]
    assert {:ok, ^doc} = BatchShape.check(JSON.encode!(doc))
  end
end
