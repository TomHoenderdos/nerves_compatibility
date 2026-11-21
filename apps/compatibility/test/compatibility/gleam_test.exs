defmodule Compatibility.GleamTest do
  use ExUnit.Case, async: true

  alias Compatibility.Gleam

  test "parses what gleam --version prints, and nothing else" do
    assert Gleam.parse_version("gleam 1.19.2\n") == {:ok, "1.19.2"}
    assert Gleam.parse_version("gleam 1.19.0-rc3") == {:ok, "1.19.0-rc3"}

    for output <- ["1.19.2", "gleam 1.19", "gleam 1.19.2 extra", "gleam v1.19.2", "", nil] do
      assert Gleam.parse_version(output) == :error, inspect(output)
    end
  end

  test "the compile input names the release" do
    assert Gleam.compile_input("1.19.2") == %{"kind" => "gleam", "version" => "1.19.2"}
  end

  test "every refusal starts with a refusal prefix" do
    for reason <- [
          Gleam.mixed("pgo"),
          Gleam.elixir("x"),
          Gleam.transform("x", "src/x.erl"),
          Gleam.differs("x/ebin/x.beam"),
          Gleam.unverified("x", "no tarball")
        ] do
      assert Gleam.refusal?(reason), reason
    end

    refute Gleam.refusal?("Package uses gleam build tool")
    refute Gleam.refusal?(nil)
  end
end
