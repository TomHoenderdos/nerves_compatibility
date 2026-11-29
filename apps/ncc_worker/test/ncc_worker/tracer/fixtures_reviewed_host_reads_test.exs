defmodule NccWorker.Tracer.FixturesReviewedHostReadsTest do
  # Judge revision 31 on a real compile: an oban-shaped path dependency
  # whose `Oban.Testing` body evaluates `Config.new([])`, as oban 2.15.4 to
  # 2.22.1 do, compiled once under the real tracer. Pins the four events
  # `ReviewedHostReads` names on the running toolchain, and that a release
  # it does not list keeps every refusal. Starts a real `elixir` VM: the
  # :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.ReviewedHostReads
  alias NccWorker.TracerFixtures

  @moduletag timeout: 600_000

  # oban's `Config.new/1`, `validate/1`, `node_name/1` and `normalize/1`,
  # cut down to what `Config.new([])` runs.
  @config """
  defmodule Oban.Config do
    defstruct node: nil, queues: [], plugins: []

    def new(opts) when is_list(opts) do
      opts = normalize(opts)

      with {:error, reason} <- validate(opts) do
        raise ArgumentError, reason
      end

      struct!(__MODULE__, opts)
    end

    def validate(opts) when is_list(opts) do
      opts = normalize(opts)
      if Regex.match?(~r/^\\S+$/, opts[:node]), do: :ok, else: {:error, "bad :node"}
    end

    def node_name(env \\\\ System.get_env()) do
      cond do
        Node.alive?() ->
          to_string(node())

        Map.has_key?(env, "DYNO") ->
          Map.get(env, "DYNO")

        true ->
          :inet.gethostname()
          |> elem(1)
          |> to_string()
      end
    end

    defp normalize(opts) do
      opts
      |> Keyword.put_new(:node, node_name())
      |> Keyword.update(:queues, [], & &1)
      |> Keyword.update(:plugins, [], & &1)
    end
  end
  """

  @testing """
  defmodule Oban.Testing do
    alias Oban.Config

    @conf_keys []
               |> Config.new()
               |> Map.from_struct()
               |> Map.keys()

    def conf_keys, do: @conf_keys
  end
  """

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-hostreads-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)

    hex_home = Path.join(root, "hex")
    release = TracerFixtures.hex_release(hex_home, "oban", ["lib", "mix.exs"])

    deps = %{
      "oban" => %{files: %{"lib/oban/config.ex" => @config, "lib/oban/testing.ex" => @testing}}
    }

    proj = TracerFixtures.project(root, ["oban"], deps)

    %{
      proj: proj,
      traced: TracerFixtures.trace(proj, ["oban"]),
      opts: [releases: Map.new([release]), hex_home: hex_home]
    }
  end

  # The fixture's own lines, as a reviewed release names them.
  defp fixture_release do
    lines = String.split(@config, "\n")
    line = fn text -> Enum.find_index(lines, &String.contains?(&1, text)) + 1 end
    %{def_line: line.("def node_name("), read_line: line.(":inet.gethostname()")}
  end

  defp oban_events(ctx) do
    for %{"user" => %{"module" => "Elixir.Oban." <> _}} = event <- ctx.traced.report.events,
        do: event
  end

  # `Node.alive?/0` and `to_string/1` may load `Node` and a `String.Chars`
  # implementation on the way: a code-loading probe, a beam read and an
  # `otp_release` read, which other rules allow and this one never takes.
  test "Config.new([]) makes exactly the four host reads ReviewedHostReads names", ctx do
    reviewed = %{"oban" => fixture_release()}

    {host, other} =
      Enum.split_with(oban_events(ctx), &(&1["channel"] in ~w(env network programs config)))

    assert host |> Enum.map(&{&1["channel"], &1["mfa"]}) |> Enum.uniq() |> Enum.sort() == [
             {"config", "application:get_env/2"},
             {"env", "os:env/0"},
             {"network", "inet:gethostname/0"},
             {"programs", "erlang:open_port/2"}
           ]

    for event <- host,
        do: assert(ReviewedHostReads.reviewed?("oban", event, reviewed), inspect(event))

    for event <- other do
      assert event["channel"] in ~w(probe file_read os_identity), inspect(event)
      refute ReviewedHostReads.reviewed?("oban", event, reviewed), inspect(event)
    end
  end

  test "a release the review does not list keeps every refusal and the env_all read", ctx do
    v = TracerFixtures.judge(ctx.proj, "oban", ctx.traced, [], ctx.opts)
    assert %{status: :skip, observations: obs} = v
    assert obs["problems"] == [], inspect(obs["problems"])
    refusals = for %{"owner" => "oban", "reason" => r} <- obs["refusals"], do: r

    expected = [
      "compile-time host read: inet:gethostname/0 in Oban.Config.node_name/1",
      "compile-time host read: erlang:open_port/2 via prim_inet:open/6 in Oban.Config",
      "(kernel) inet_default_udp_options is read by OTP's certificate, TLS or socket code"
    ]

    # Each refusal is one of the three, and each of the three is there.
    for r <- refusals, do: assert(Enum.any?(expected, &String.contains?(r, &1)), r)

    for text <- expected,
        do: assert(Enum.any?(refusals, &String.contains?(&1, text)), inspect(refusals))

    assert [%{"all" => true, "mfa" => "os:env/0"} | _] = obs["env_reads"]
  end
end
