defmodule Portal.ToolchainsTest do
  # Not async: the `images/0` tests swap the application environment.
  use ExUnit.Case, async: false

  alias Portal.Toolchains

  describe "parse/1" do
    test "reads `toolchain=image` pairs in order" do
      assert Toolchains.parse("1.20/29=ncc-worker:local,1.19/28=ncc-worker:elixir-1.19-otp-28") ==
               [
                 %{toolchain: "1.20/29", image: "ncc-worker:local"},
                 %{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}
               ]
    end

    test "tolerates whitespace and a trailing comma" do
      assert Toolchains.parse(" 1.19/28 = ncc-worker:elixir-1.19-otp-28 ,") ==
               [%{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}]
    end

    test "an image tag with a registry port keeps everything after the first `=`" do
      assert Toolchains.parse("1.19/28=registry:5000/ncc:1.19") ==
               [%{toolchain: "1.19/28", image: "registry:5000/ncc:1.19"}]
    end

    test "a pair without `=` raises naming the pair" do
      assert_raise ArgumentError, ~r/"1\.19\/28"/, fn ->
        Toolchains.parse("1.20/29=ncc-worker:local,1.19/28")
      end
    end

    test "a pair with an empty image raises naming the pair" do
      assert_raise ArgumentError, ~r/"1\.19\/28="/, fn ->
        Toolchains.parse("1.19/28=")
      end
    end

    test "a malformed toolchain raises naming the pair" do
      for bad <- ["1.19=img", "1.19/28.1=img", "v1.19/28=img", "1/28=img"] do
        assert_raise ArgumentError, ~r/#{Regex.escape(inspect(bad))}/, fn ->
          Toolchains.parse(bad)
        end
      end
    end

    test "a toolchain listed twice raises" do
      assert_raise ArgumentError, ~r/1\.19\/28/, fn ->
        Toolchains.parse("1.19/28=a,1.19/28=b")
      end
    end

    test "an empty list raises" do
      assert_raise ArgumentError, fn -> Toolchains.parse(" , ") end
    end
  end

  describe "config readers" do
    setup do
      original = Application.get_env(:portal, Toolchains)
      on_exit(fn -> Application.put_env(:portal, Toolchains, original) end)
      :ok
    end

    test "the shipped config lists both toolchains" do
      assert Toolchains.images() == [
               %{toolchain: "1.20/29", image: "ncc-worker:elixir-1.20-otp-29"},
               %{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}
             ]

      assert Toolchains.max_per_run() == 1000
    end

    # The test env runs at builder_version 1 (config/test.exs); the release
    # ships 2, the first on the OTP compiler fix, with the floor guard on.
    test "the shipped config is builder_version 2 with the compiler-floor guard from 2" do
      shipped =
        Path.expand("../../config/config.exs", __DIR__)
        |> Config.Reader.read!(env: :prod, target: :host)
        |> Keyword.fetch!(:portal)
        |> Keyword.fetch!(Toolchains)

      assert shipped[:builder_version] == 2
      assert shipped[:fixed_compiler_from] == 2
    end

    # The compiler-floor guard (`Portal.Catalog.Ingestion`) is off unless the
    # key is configured: without it, the first version it applies to is the
    # one after the current.
    test "fixed_compiler_from/0 defaults to the version after the current one" do
      Application.put_env(:portal, Toolchains, images: [], builder_version: 3)
      assert Toolchains.fixed_compiler_from() == 4

      Application.put_env(:portal, Toolchains,
        images: [],
        builder_version: 3,
        fixed_compiler_from: 2
      )

      assert Toolchains.fixed_compiler_from() == 2
    end

    test "images/0 and builder_version/0 read the application environment" do
      Application.put_env(:portal, Toolchains,
        images: [%{toolchain: "1.18/27", image: "x:y"}],
        builder_version: 4
      )

      assert Toolchains.images() == [%{toolchain: "1.18/27", image: "x:y"}]
      assert Toolchains.builder_version() == 4
    end

    test "config_variants/0: all by default, a subset in pinned order, none" do
      assert Toolchains.parse_config_variants("all") == :all
      assert Toolchains.parse_config_variants(" ") == :all
      assert Toolchains.parse_config_variants("none") == []
      assert Toolchains.parse_config_variants("phx_dev, phx_prod") == ["phx_dev", "phx_prod"]

      assert_raise ArgumentError, ~r/phx_staging/, fn ->
        Toolchains.parse_config_variants("phx_staging")
      end

      with_toolchains_config([config_variants: ["phx_dev", "phx_prod"]], fn ->
        assert Toolchains.config_variants() == ["phx_prod", "phx_dev"]
      end)

      with_toolchains_config([config_variants: []], fn ->
        assert Toolchains.config_variants() == []
      end)

      with_toolchains_config([], fn ->
        assert Toolchains.config_variants() == Compatibility.ConfigVariants.names()
      end)
    end

    test "max_per_run/0 defaults to 300 when unset" do
      Application.put_env(:portal, Toolchains, images: [], builder_version: 1)
      assert Toolchains.max_per_run() == 300

      Application.put_env(:portal, Toolchains, images: [], builder_version: 1, max_per_run: 7)
      assert Toolchains.max_per_run() == 7
    end
  end

  # Merges `overrides` into the `Portal.Toolchains` config while `fun` runs.
  defp with_toolchains_config(overrides, fun) do
    original = Application.get_env(:portal, Toolchains)
    Application.put_env(:portal, Toolchains, Keyword.merge(original, overrides))

    try do
      fun.()
    after
      Application.put_env(:portal, Toolchains, original)
    end
  end
end
