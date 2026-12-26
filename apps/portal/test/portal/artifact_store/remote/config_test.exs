defmodule Portal.ArtifactStore.Remote.ConfigTest do
  # Changes application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Portal.ArtifactStore.Remote.Config

  @env [
    endpoint: "http://store.example:9000",
    bucket: "bucket-placeholder",
    region: "region-placeholder",
    access_key: "access-placeholder",
    secret_key: "secret-placeholder"
  ]

  setup do
    saved =
      for key <- [Portal.ArtifactStore.Remote, :precompiled_content_origins],
          do: {key, Application.fetch_env(:portal, key)}

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:portal, key, value)
        {key, :error} -> Application.delete_env(:portal, key)
      end)
    end)
  end

  defp put(env), do: Application.put_env(:portal, Portal.ArtifactStore.Remote, env)
  defp origins(value), do: Application.put_env(:portal, :precompiled_content_origins, value)

  # The test log level would drop the info line, and with it anything it leaked.
  defp log_info do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "no endpoint is :off" do
    assert Config.config([]) == :off
    assert Config.config(Keyword.put(@env, :endpoint, "  ")) == :off
  end

  test "a full environment builds the struct with defaults" do
    assert {:ok, cfg} = Config.config(Keyword.delete(@env, :region))
    assert cfg.endpoint == "http://store.example:9000"
    assert cfg.region == "us-east-1"
    assert cfg.read_secret_key == nil
    assert cfg.max_rps == 100
    assert {:ok, %{max_rps: 7}} = Config.config(@env ++ [max_rps: 7])
  end

  test "an endpoint without the secret key is an error naming NCC_ARTIFACT_S3_SECRET_KEY and not the endpoint" do
    assert {:error, msg} = Config.config(Keyword.delete(@env, :secret_key))
    assert msg =~ "NCC_ARTIFACT_S3_SECRET_KEY"
    refute msg =~ "store.example"
  end

  test "a missing bucket or access key names its variable" do
    assert {:error, bucket} = Config.config(Keyword.delete(@env, :bucket))
    assert bucket =~ "NCC_ARTIFACT_S3_BUCKET"
    assert {:error, access} = Config.config(Keyword.delete(@env, :access_key))
    assert access =~ "NCC_ARTIFACT_S3_ACCESS_KEY"
  end

  test "an endpoint with credentials, a path, a query or a fragment is refused unechoed" do
    for bad <- [
          "http://user:pw@store.example",
          "http://store.example/path",
          "http://store.example?q=1",
          "http://store.example#f",
          "ftp://store.example",
          "store.example"
        ] do
      assert {:error, msg} = Config.config(Keyword.put(@env, :endpoint, bad))
      assert msg =~ "NCC_ARTIFACT_S3_ENDPOINT"
      refute msg =~ "store.example"
    end
  end

  test "parse_level accepts off upload serve evict and nil, refuses anything else" do
    assert Config.parse_level(nil) == {:ok, :off}

    for level <- [:off, :upload, :serve, :evict],
        do: assert(Config.parse_level(Atom.to_string(level)) == {:ok, level})

    for bad <- ["", "on", "Serve", "evict "], do: assert(Config.parse_level(bad) == :error)
  end

  test "level defaults to off" do
    assert Config.level([]) == :off
    assert Config.level(level: nil) == :off
    assert Config.level(level: :serve) == :serve
  end

  test "uploading? needs an endpoint and level upload or above" do
    put(@env)
    refute Config.uploading?()

    for level <- [:upload, :serve, :evict] do
      put(@env ++ [level: level])
      assert Config.uploading?()
    end

    put(level: :evict)
    refute Config.uploading?()
    put(Keyword.delete(@env, :secret_key) ++ [level: :upload])
    refute Config.uploading?()
  end

  test "serving? needs level serve and a valid content origin" do
    origins("https://cdn.example")

    put(@env ++ [level: :upload])
    refute Config.serving?()

    for level <- [:serve, :evict] do
      put(@env ++ [level: level])
      assert Config.serving?()
    end

    put(level: :serve)
    refute Config.serving?()

    put(@env ++ [level: :serve])

    for bad <- [nil, "", "http://bad"] do
      origins(bad)
      assert capture_log(fn -> refute Config.serving?() end) == ""
    end
  end

  test "evicting? is true at evict without an endpoint" do
    put(level: :evict)
    assert Config.evicting?()
    put(@env ++ [level: :serve])
    refute Config.evicting?()
  end

  test "read_conn uses the read secret when set" do
    {:ok, cfg} = Config.config(@env)
    assert Config.read_conn(cfg) == cfg

    {:ok, cfg} = Config.config(@env ++ [read_secret_key: "read-placeholder"])
    assert Config.read_conn(cfg) == %{cfg | secret_key: "read-placeholder"}
  end

  test "inspect hides both secrets" do
    {:ok, cfg} = Config.config(@env ++ [read_secret_key: "read-placeholder"])
    shown = inspect(cfg)

    for value <- ["secret-placeholder", "read-placeholder", "store.example", "bucket-"],
        do: refute(shown =~ value)
  end

  test "log_state never prints the endpoint or bucket" do
    log_info()
    origins("https://cdn.example")

    for env <- [
          @env ++ [level: :serve],
          Keyword.delete(@env, :secret_key) ++ [level: :serve],
          [level: :off]
        ] do
      put(env)
      log = capture_log(fn -> assert Config.log_state() == :ok end)
      assert log =~ "artifact remote: level="
      for value <- Keyword.values(@env), do: refute(log =~ value)
    end
  end

  test "log_state reports level, endpoint, a half config and a level that cannot serve" do
    log_info()
    origins(nil)

    put(level: :off)
    log = capture_log(fn -> Config.log_state() end)
    assert log =~ "artifact remote: level=off endpoint=unset"
    refute log =~ "[warning]"

    put(Keyword.delete(@env, :secret_key) ++ [level: :upload])
    log = capture_log(fn -> Config.log_state() end)
    assert log =~ "level=upload endpoint=set"
    assert log =~ "[error]"
    assert log =~ "NCC_ARTIFACT_S3_SECRET_KEY"

    put(@env ++ [level: :serve])
    assert capture_log(fn -> Config.log_state() end) =~ "[warning]"
  end

  test "log_state is only the info line for a node at evict without an endpoint" do
    log_info()
    origins("https://cdn.example")
    put(level: :evict)

    log = capture_log(fn -> Config.log_state() end)
    assert log =~ "artifact remote: level=evict endpoint=unset"
    refute log =~ "[warning]"
    refute log =~ "[error]"
  end
end
