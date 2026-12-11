defmodule Portal.Precompiled.ManifestsFormatTest do
  # The manifest format the portal writes is config: 2 until client 1.0 is
  # published, then 3 (`config :portal, Portal.Precompiled.Manifests,
  # format:`). The test env writes 3; tests of format 2 set it themselves.
  use ExUnit.Case, async: false

  alias Portal.Precompiled.Manifests

  @key Portal.Precompiled.Manifests

  setup do
    previous = Application.fetch_env(:portal, @key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:portal, @key, value)
        :error -> Application.delete_env(:portal, @key)
      end
    end)
  end

  test "format/0 reads the config, 2 or 3" do
    for format <- [2, 3] do
      Application.put_env(:portal, @key, format: format)
      assert Manifests.format() == format
    end
  end

  test "any other value raises, naming the config key" do
    for value <- [nil, 1, 4, "2", 2.0, :two] do
      Application.put_env(:portal, @key, format: value)

      error = assert_raise ArgumentError, fn -> Manifests.format() end
      assert error.message =~ "Portal.Precompiled.Manifests", inspect(value)
      assert error.message =~ "format", inspect(value)
    end

    Application.delete_env(:portal, @key)
    assert_raise ArgumentError, fn -> Manifests.format() end
  end

  # Client 0.10.6, the newest on Hex, reads format 2 only: production writes
  # it until client 1.0 is published.
  test "the prod and dev config write format 2, the test config 3" do
    config = Path.expand("../../../config/config.exs", __DIR__)

    for {env, format} <- [prod: 2, dev: 2, test: 3] do
      read = Config.Reader.read!(config, env: env, target: :host)
      assert read[:portal][@key][:format] == format, inspect(env)
    end
  end
end
