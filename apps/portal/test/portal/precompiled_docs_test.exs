defmodule Portal.PrecompiledDocsTest do
  @moduledoc """
  Tests for `Portal.PrecompiledDocs`, the store of the rendered guides. Each
  test starts its own store over `Portal.Test.FakePrecompiledDocsSource`, so
  nothing reaches Hex and tests run side by side.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Portal.PrecompiledDocs
  alias Portal.PrecompiledDocs.Source
  alias Portal.Test.FakePrecompiledDocsSource, as: Fake

  @files %{
    "readme" => "# Precompiled\n\nInstall signed builds.\n",
    "setup" => "# Setup\n\n## Any Mix project\n\nAdd it.\n\n## Umbrella\n\nThe root.\n",
    "nerves" => "# Nerves\n\nFirmware.\n",
    "changelog" => "# Changelog\n\n## 0.10.6\n\nFixes.\n"
  }

  defp start_store(context, answers, opts \\ []) do
    {:ok, agent} = Fake.start_link(answers)

    start_supervised!(
      {PrecompiledDocs,
       [name: context.test, source: Fake, source_opts: [agent: agent], fetch_at_boot: false] ++
         opts}
    )

    %{store: context.test, agent: agent}
  end

  # Every cast the test sent before has been handled once this returns.
  defp sync(store), do: :sys.get_state(store)

  defp now, do: System.monotonic_time(:millisecond)

  # Makes the next check due now, without waiting for it: in the state, and
  # in the row readers see (the function runs in the store, the table's owner).
  defp make_due(store) do
    :sys.replace_state(store, fn state ->
      :ets.insert(state.table, {:docs, state.docs, now(), state.wait})
      %{state | next_check: now()}
    end)
  end

  # How far after a failing `current/1` the store put its next check, as the
  # range the call's start and end allow.
  defp next_check_after(store, fun) do
    started = now()
    fun.()
    ended = now()
    next = :sys.get_state(store).next_check
    (next - ended)..(next - started)//1
  end

  test "nav/0 lists every slug the source can provide, in its order, in the package's groups" do
    assert Enum.map(PrecompiledDocs.nav(), & &1.group) ==
             [
               "Overview",
               "Getting started",
               "Reference",
               "Explanation",
               "Troubleshooting",
               "Changelog"
             ]

    assert Enum.flat_map(PrecompiledDocs.nav(), & &1.slugs) == Source.slugs()
  end

  test "renders every file of the newest release once", context do
    %{store: store, agent: agent} = start_store(context, files: {:ok, @files})

    assert {:ok, %{version: "0.10.6", pages: pages}} = PrecompiledDocs.current(store)
    assert pages |> Map.keys() |> Enum.sort() == @files |> Map.keys() |> Enum.sort()
    assert %{title: "Setup", toc: [%{id: "any-mix-project"}, %{id: "umbrella"}]} = pages["setup"]
    assert Phoenix.HTML.safe_to_string(pages["nerves"].html) =~ "<p>Firmware.</p>"

    assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    assert Fake.calls(agent) == %{latest_version: 1, fetch: 1}
  end

  test "twenty concurrent first calls share one fetch and one render", context do
    %{store: store, agent: agent} = start_store(context, files: {:ok, @files}, delay: 200)

    results =
      1..20
      |> Enum.map(fn _ -> Task.async(fn -> PrecompiledDocs.current(store) end) end)
      |> Task.await_many(5_000)

    assert [{:ok, %{version: "0.10.6"}}] = Enum.uniq(results)
    assert Fake.calls(agent) == %{latest_version: 1, fetch: 1}
  end

  test "asks Hex at most once per check interval", context do
    %{store: store, agent: agent} = start_store(context, files: {:ok, @files})

    for _ <- 1..5, do: assert({:ok, _} = PrecompiledDocs.current(store))
    sync(store)

    assert Fake.calls(agent) == %{latest_version: 1, fetch: 1}
  end

  test "a newer release replaces the docs; the same release is not fetched again", context do
    %{store: store, agent: agent} =
      start_store(context, [files: {:ok, @files}], check_interval: 0)

    assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    sync(store)
    assert Fake.fetched(agent) == ["0.10.6"]

    Fake.set(agent, latest: {:ok, "0.11.0"})
    assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    sync(store)

    assert {:ok, %{version: "0.11.0"}} = PrecompiledDocs.current(store)
    assert Fake.fetched(agent) == ["0.10.6", "0.11.0"]
  end

  test "keeps serving the last good version while a newer one cannot be fetched", context do
    %{store: store, agent: agent} =
      start_store(context, [files: {:ok, @files}], check_interval: 0)

    assert {:ok, %{version: "0.10.6"} = docs} = PrecompiledDocs.current(store)
    Fake.set(agent, latest: {:ok, "0.11.0"}, files: {:error, :timeout})

    log =
      capture_log(fn ->
        assert {:ok, ^docs} = PrecompiledDocs.current(store)
        sync(store)
        assert {:ok, ^docs} = PrecompiledDocs.current(store)
        sync(store)
      end)

    assert Fake.fetched(agent) == ["0.10.6", "0.11.0", "0.11.0"]
    assert log =~ "0.11.0"
    assert log =~ ":timeout"
  end

  test "keeps the last good version while the registry is unreachable", context do
    %{store: store, agent: agent} =
      start_store(context, [files: {:ok, @files}], check_interval: 0)

    assert {:ok, docs} = PrecompiledDocs.current(store)
    Fake.set(agent, latest: {:error, :econnrefused})

    capture_log(fn ->
      assert {:ok, ^docs} = PrecompiledDocs.current(store)
      sync(store)
      assert {:ok, ^docs} = PrecompiledDocs.current(store)
    end)
  end

  describe "with no version yet" do
    test "is unavailable while the first fetch fails, without asking Hex again before the retry",
         context do
      %{store: store, agent: agent} = start_store(context, files: {:error, :timeout})

      capture_log(fn ->
        assert {:error, :unavailable} = PrecompiledDocs.current(store)
      end)

      Fake.set(agent, files: {:ok, @files})

      assert {:error, :unavailable} = PrecompiledDocs.current(store)
      assert Fake.calls(agent) == %{latest_version: 1, fetch: 1}
    end

    test "serves the docs on the first call after the retry once the source recovers",
         context do
      %{store: store, agent: agent} =
        start_store(context, [latest: {:error, :econnrefused}], retry_interval: 0)

      capture_log(fn ->
        assert {:error, :unavailable} = PrecompiledDocs.current(store)
      end)

      Fake.set(agent, latest: {:ok, "0.10.6"}, files: {:ok, @files})

      assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    end

    test "retries after 30 s, doubling up to the interval; with a version, after the interval",
         context do
      %{store: store, agent: agent} = start_store(context, latest: {:error, :econnrefused})

      {delays, _log} =
        with_log(fn ->
          for _ <- 1..7 do
            make_due(store)
            next_check_after(store, fn -> PrecompiledDocs.current(store) end)
          end
        end)

      expected = [30_000, 60_000, 120_000, 240_000, 480_000, 600_000, 600_000]

      for {range, delay} <- Enum.zip(delays, expected) do
        assert delay in range, "next check #{inspect(range)} ms after, expected #{delay}"
      end

      assert Fake.calls(agent).latest_version == 7

      Fake.set(agent, latest: {:ok, "0.10.6"}, files: {:ok, @files})
      make_due(store)
      assert 600_000 in next_check_after(store, fn -> PrecompiledDocs.current(store) end)

      Fake.set(agent, latest: {:error, :econnrefused})
      make_due(store)

      capture_log(fn ->
        assert 600_000 in next_check_after(store, fn ->
                 PrecompiledDocs.current(store)
                 sync(store)
               end)
      end)
    end

    test "measures the retry from the end of a slow failed check, so queued callers start none",
         context do
      %{store: store, agent: agent} =
        start_store(context, [latest: {:error, :timeout}, latest_delay: 400],
          wait: 50,
          retry_interval: 100
        )

      capture_log(fn ->
        results =
          1..5
          |> Enum.map(fn _ -> Task.async(fn -> PrecompiledDocs.current(store) end) end)
          |> Task.await_many(5_000)

        assert Enum.uniq(results) == [{:error, :unavailable}]
        sync(store)
      end)

      assert Fake.calls(agent).latest_version == 1
    end

    test "a caller waits for the first fetch only as long as the wait allows", context do
      %{store: store} = start_store(context, [files: {:ok, @files}, delay: 1_000], wait: 100)

      {micros, result} = :timer.tc(fn -> PrecompiledDocs.current(store) end)

      assert result == {:error, :unavailable}
      assert micros < 900_000
    end

    test "a source that raises leaves the store running and unavailable", context do
      %{store: store, agent: agent} =
        start_store(context, [latest: :raise], retry_interval: 0)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = PrecompiledDocs.current(store)
        end)

      assert log =~ "RuntimeError"

      Fake.set(agent, latest: {:ok, "0.10.6"}, files: {:ok, @files})
      assert {:ok, %{version: "0.10.6"}} = PrecompiledDocs.current(store)
    end
  end

  test "is unavailable when no store runs under the name" do
    assert PrecompiledDocs.current(:no_such_precompiled_docs_store) == {:error, :unavailable}
  end

  describe "a page that cannot be rendered" do
    test "fails alone when Render raises, and the log names it without its content", context do
      files = Map.put(@files, "nerves", ~s(<a f=">"))
      %{store: store} = start_store(context, files: {:ok, files})

      log =
        capture_log(fn ->
          assert {:ok, %{pages: pages}} = PrecompiledDocs.current(store)
          assert pages["nerves"] == :failed
          assert %{title: "Setup"} = pages["setup"]
          assert %{title: "Precompiled"} = pages["readme"]
        end)

      assert log =~ "nerves"
      assert log =~ "0.10.6"
      refute log =~ ~s(f=">")
    end

    test "fails alone when Render runs past the deadline", context do
      files = Map.put(@files, "nerves", String.duplicate("[a](b) ", 8_000))
      %{store: store} = start_store(context, [files: {:ok, files}], render_timeout: 300)

      {micros, log} =
        :timer.tc(fn ->
          capture_log(fn ->
            assert {:ok, %{pages: pages}} = PrecompiledDocs.current(store)
            assert pages["nerves"] == :failed
            assert %{title: "Setup"} = pages["setup"]
          end)
        end)

      assert micros < 2_000_000
      assert log =~ "nerves"
      assert log =~ ":timeout"
      refute log =~ "[a](b)"
    end

    test "fails alone when its HTML is over the cap", context do
      files = Map.put(@files, "nerves", "# Nerves\n\n" <> String.duplicate("word ", 1_000))
      %{store: store} = start_store(context, [files: {:ok, files}], max_html_bytes: 2_000)

      log =
        capture_log(fn ->
          assert {:ok, %{pages: pages}} = PrecompiledDocs.current(store)
          assert pages["nerves"] == :failed
          assert %{title: "Setup"} = pages["setup"]
        end)

      assert log =~ "too_large"
    end
  end

  describe "a page that failed" do
    test "is rendered again at the next check of the same release; the good pages are kept",
         context do
      setup = "# Setup\n\n```elixir\ndef project, do: [app: :demo]\n```\n"
      files = %{@files | "setup" => setup, "nerves" => ~s(<a f=">")}

      %{store: store, agent: agent} =
        start_store(context, [files: {:ok, files}], check_interval: 0)

      {docs, _log} =
        with_log(fn ->
          assert {:ok, %{pages: %{"nerves" => :failed}} = docs} = PrecompiledDocs.current(store)
          Fake.set(agent, files: {:ok, %{files | "nerves" => "# Nerves\n\nFirmware.\n"}})

          assert {:ok, ^docs} = PrecompiledDocs.current(store)
          sync(store)
          docs
        end)

      assert {:ok, %{pages: pages}} = PrecompiledDocs.current(store)
      assert %{title: "Nerves"} = pages["nerves"]
      # Makeup numbers each render's groups afresh, so the same HTML means kept.
      assert pages["setup"] == docs.pages["setup"]
      assert Fake.fetched(agent) == ["0.10.6", "0.10.6"]
    end

    test "is rendered again at most twice per release, then left failed until a new one",
         context do
      files = %{@files | "nerves" => ~s(<a f=">")}

      %{store: store, agent: agent} =
        start_store(context, [files: {:ok, files}], check_interval: 0)

      capture_log(fn ->
        for _ <- 1..5 do
          assert {:ok, %{pages: %{"nerves" => :failed}}} = PrecompiledDocs.current(store)
          sync(store)
        end

        assert Fake.fetched(agent) == ["0.10.6", "0.10.6", "0.10.6"]

        Fake.set(agent, latest: {:ok, "0.11.0"})

        for _ <- 1..5 do
          assert {:ok, _} = PrecompiledDocs.current(store)
          sync(store)
        end
      end)

      assert Fake.fetched(agent) ==
               ["0.10.6", "0.10.6", "0.10.6", "0.11.0", "0.11.0", "0.11.0"]
    end

    test "is not fetched again at a check that finds no failed page", context do
      %{store: store, agent: agent} =
        start_store(context, [files: {:ok, @files}], check_interval: 0)

      assert {:ok, _} = PrecompiledDocs.current(store)
      assert {:ok, _} = PrecompiledDocs.current(store)
      sync(store)

      assert Fake.calls(agent) == %{latest_version: 2, fetch: 1}
    end
  end

  test "fetches at boot only on a node that serves the site" do
    assert PrecompiledDocs.fetch_at_boot?(server?: true, queues: [intake: 2, maintenance: 1])
    refute PrecompiledDocs.fetch_at_boot?(server?: true, queues: [builds: 2])
    refute PrecompiledDocs.fetch_at_boot?(server?: false, queues: [intake: 2])
    refute PrecompiledDocs.fetch_at_boot?()
  end

  test "links to the client's source from config, at the release's tag", context do
    files = %{"readme" => "# Precompiled\n\nSee [the licence](LICENSE).\n"}
    %{store: store} = start_store(context, files: {:ok, files})
    github = Application.fetch_env!(:portal, :precompiled_client_url)

    assert {:ok, %{pages: %{"readme" => readme}}} = PrecompiledDocs.current(store)
    assert Phoenix.HTML.safe_to_string(readme.html) =~ ~s(href="#{github}/blob/v0.10.6/LICENSE")
  end
end
