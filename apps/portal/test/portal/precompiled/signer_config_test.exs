defmodule Portal.Precompiled.SignerConfigTest do
  # Reads `config/runtime.exs` with the signer env vars set, so it changes the
  # process environment and cannot run alongside other tests.
  use ExUnit.Case, async: false
  alias Portal.Precompiled.Signer

  @runtime Path.expand("../../../../../config/runtime.exs", __DIR__)
  @vars ~w(PRECOMPILED_LOCAL_SIGNING_KEY PRECOMPILED_BREAK_GLASS SECRET_KEY_BASE)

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

  test "config/runtime.exs applies the rule: in :prod the key only on the break-glass date" do
    today = Date.utc_today() |> Date.to_iso8601()
    yesterday = Date.utc_today() |> Date.add(-1) |> Date.to_iso8601()
    tomorrow = Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

    assert runtime(:prod, "/k", today)[:local_key_path] == "/k"
    assert runtime(:prod, "/k", today)[:break_glass] == today

    for date <- [nil, "", yesterday, tomorrow, "today", today <> " "] do
      assert runtime(:prod, "/k", date)[:local_key_path] == nil, "accepted #{inspect(date)}"
    end

    assert runtime(:dev, "/k", nil)[:local_key_path] == "/k"
    assert runtime(:dev, "/k", nil)[:env] == :dev
    assert runtime(:prod, "/k", today)[:env] == :prod
  end

  test "config/runtime.exs states the rule itself: no call into the portal decides the key path" do
    {:ok, ast} = @runtime |> File.read!() |> Code.string_to_quoted()

    {_, [opts]} =
      Macro.prewalk(ast, [], fn
        {:config, _, [:portal, {:__aliases__, _, [:Portal, :Precompiled, :Signer]}, opts]} = node,
        acc ->
          {node, [opts | acc]}

        node, acc ->
          {node, acc}
      end)

    {_, calls} =
      Macro.prewalk(opts, [], fn
        {{:., _, [{:__aliases__, _, [top | _] = mod}, fun]}, _, _} = node, acc
        when top in [:Portal, :Code] ->
          {node, [{Module.concat(mod), fun} | acc]}

        node, acc ->
          {node, acc}
      end)

    assert calls == []
  end

  test "NCC_PRECOMPILED_BETA=0 turns the beta stream off; unset leaves no key" do
    assert beta_config("0") == [enabled: false]
    assert beta_config(nil) == nil
    assert beta_config("1") == nil
  end

  defp beta_config(value) do
    previous = {System.get_env("NCC_PRECOMPILED_BETA"), System.get_env("SECRET_KEY_BASE")}

    try do
      set("NCC_PRECOMPILED_BETA", value)
      set("SECRET_KEY_BASE", String.duplicate("s", 64))
      @runtime |> Config.Reader.read!(env: :prod) |> get_in([:portal, Portal.Precompiled.Beta])
    after
      {beta, secret} = previous
      set("NCC_PRECOMPILED_BETA", beta)
      set("SECRET_KEY_BASE", secret)
    end
  end

  defp runtime(env, key, date) do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})

    try do
      set("PRECOMPILED_LOCAL_SIGNING_KEY", key)
      set("PRECOMPILED_BREAK_GLASS", date)
      set("SECRET_KEY_BASE", String.duplicate("s", 64))
      @runtime |> Config.Reader.read!(env: env) |> get_in([:portal, Signer])
    after
      Enum.each(previous, fn {k, v} -> set(k, v) end)
    end
  end

  defp set(name, nil), do: System.delete_env(name)
  defp set(name, value), do: System.put_env(name, value)
end
