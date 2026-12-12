defmodule Portal.Precompiled.SignerConfigTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.Signer

  test "outside :prod a local key path is taken as given" do
    assert Signer.local_key_path_for(:dev, "/k", nil) == "/k"
    assert Signer.local_key_path_for(:test, nil, nil) == nil
  end

  test "in :prod only with the break-glass date of today" do
    today = Date.utc_today() |> Date.to_iso8601()
    assert Signer.local_key_path_for(:prod, "/k", nil) == nil
    assert Signer.local_key_path_for(:prod, "/k", "2020-01-01") == nil
    assert Signer.local_key_path_for(:prod, "/k", today) == "/k"
    assert Signer.local_key_path_for(:prod, nil, today) == nil
  end

  test "config/runtime.exs states the same rule" do
    runtime = File.read!(Path.expand("../../../../../config/runtime.exs", __DIR__))
    assert runtime =~ "Portal.Precompiled.Signer.local_key_path_for/3"
    assert runtime =~ ~s|System.get_env("PRECOMPILED_BREAK_GLASS")|
    assert runtime =~ "Date.to_iso8601(Date.utc_today())"
  end
end
