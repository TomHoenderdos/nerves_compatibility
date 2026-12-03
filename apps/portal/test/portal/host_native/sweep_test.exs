defmodule Portal.HostNative.SweepTest do
  # B1: the first caller of `Portal.HostNative.enqueue/3`. The selector names
  # the newest stable version of every package that downloads its NIF with
  # rustler_precompiled or cc_precompiler (a direct, required dependency of
  # its newest run), most downloaded first; the sweep queues a host-native
  # build of each on every toolchain and triple, on that triple's own queue,
  # at most `max_per_run` a run, never one that exists or is queued, and
  # nothing while host-native builds or the sweep are off.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, Package}
  alias Portal.HostNative.Selector
  alias Portal.Workers.HostNativeSweep

  @toolchains [
    %{toolchain: "1.20/29", image: "ncc-worker:local"},
    %{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}
  ]

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)
    Application.put_env(:portal, Portal.Toolchains, Keyword.put(previous, :images, @toolchains))
    sweep = Application.get_env(:portal, HostNativeSweep, [])
    Application.put_env(:portal, HostNativeSweep, enabled: true, max_per_run: 100)

    on_exit(fn ->
      Application.put_env(:portal, Portal.Toolchains, previous)
      Application.put_env(:portal, HostNativeSweep, sweep)
    end)

    {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})
    :ok
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp declared(name, opts \\ []),
    do: %{
      "app" => name,
      "name" => name,
      "optional" => Keyword.get(opts, :optional, false),
      "requirement" => "~> 1.0"
    }

  defp run!(name, version, declared, finished_at \\ "2026-11-20T10:00:00Z") do
    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => version},
          "finished_at" => finished_at,
          "declared" => declared,
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          run_id: "run-#{name}-#{version}-#{System.unique_integer([:positive])}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!(),
          package: name,
          version: version
        }
      )

    :ok
  end

  defp downloads!(name, recent) do
    Package
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one!(domain: Catalog)
    |> Ash.Changeset.for_update(:update_hex_meta, %{hex_downloads_recent: recent})
    |> Ash.update!(domain: Catalog)
  end

  defp queued do
    for job <- all_enqueued(worker: Portal.Workers.HostNativeBuild),
        do:
          {job.args["package"], job.args["version"], job.args["toolchain"], job.args["triple"],
           job.queue}
  end

  describe "Selector.candidates/0" do
    test "the newest stable version of each downloader package, most downloaded first" do
      rp = unique("rp")
      cc = unique("cc")
      run!(rp, "0.3.4", [declared("rustler_precompiled")])
      run!(rp, "0.3.5", [declared("rustler_precompiled"), declared("jason")])
      # A pre-release is not built.
      run!(rp, "0.4.0-rc.1", [declared("rustler_precompiled")], "2026-11-21T10:00:00Z")
      run!(cc, "0.1.16", [declared("elixir_make"), declared("cc_precompiler")])
      downloads!(rp, 100)
      downloads!(cc, 2000)

      names = Enum.map(Selector.candidates(), & &1.package)
      assert Enum.find(Selector.candidates(), &(&1.package == rp)).version == "0.3.5"
      assert Enum.find(Selector.candidates(), &(&1.package == cc)).version == "0.1.16"
      assert Enum.find_index(names, &(&1 == cc)) < Enum.find_index(names, &(&1 == rp))
    end

    test "a package that does not download its NIF, or only optionally, is none" do
      plain = unique("plain")
      dependent = unique("dependent")
      optional = unique("optional")
      run!(plain, "1.0.0", [declared("jason")])
      # Only in the closure, not declared (a dependent of a NIF package).
      run!(dependent, "1.0.0", [declared("mdex_native")])
      run!(optional, "1.0.0", [declared("rustler_precompiled", optional: true)])
      # The tools themselves.
      run!("rustler_precompiled", "0.10.1", [declared("castore")])
      names = Enum.map(Selector.candidates(), & &1.package)

      for name <- [plain, dependent, optional, "rustler_precompiled"], do: refute(name in names)
    end

    test "the newest run decides: a release that dropped the downloader is none" do
      gone = unique("gone")
      run!(gone, "1.0.0", [declared("rustler_precompiled")])
      run!(gone, "2.0.0", [declared("jason")], "2026-11-22T10:00:00Z")
      refute gone in Enum.map(Selector.candidates(), & &1.package)
    end
  end

  describe "the sweep" do
    test "queues each candidate on every toolchain and triple, on the triple's own queue" do
      name = unique("hn")
      run!(name, "1.0.0", [declared("rustler_precompiled")])
      downloads!(name, 10_000_000)

      assert :ok = perform_job(HostNativeSweep, %{})

      mine = Enum.filter(queued(), &(elem(&1, 0) == name))

      assert Enum.sort(mine) ==
               Enum.sort(
                 for t <- ["1.20/29", "1.19/28"],
                     {triple, queue} <- [
                       {"x86_64-linux-gnu", "host_native_x86_64"},
                       {"aarch64-linux-gnu", "host_native_aarch64"}
                     ],
                     do: {name, "1.0.0", t, triple, queue}
               )

      # Queued once: a second run queues nothing more.
      assert :ok = perform_job(HostNativeSweep, %{})
      assert length(Enum.filter(queued(), &(elem(&1, 0) == name))) == 4
    end

    test "an identity with a row of this builder version is not queued again" do
      name = unique("hn")
      run!(name, "1.0.0", [declared("rustler_precompiled")])
      downloads!(name, 10_000_000)
      package = Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog)

      for {status, builder_version} <- [{:pass, 2}, {:skipped, 1}] do
        Catalog.HostNativeBuild
        |> Ash.Changeset.for_create(:upsert, %{
          package_id: package.id,
          version: "1.0.0",
          toolchain: if(builder_version == 2, do: "1.20/29", else: "1.19/28"),
          triple: "x86_64-linux-gnu",
          builder_version: builder_version,
          status: status
        })
        |> Ash.create!(domain: Catalog)
      end

      assert :ok = perform_job(HostNativeSweep, %{})
      mine = Enum.filter(queued(), &(elem(&1, 0) == name))
      refute Enum.any?(mine, &match?({_, _, "1.20/29", "x86_64-linux-gnu", _}, &1))
      # A row of the old builder version is rebuilt.
      assert Enum.any?(mine, &match?({_, _, "1.19/28", "x86_64-linux-gnu", _}, &1))
      assert length(mine) == 3
    end

    # F7: a row a worker from before B1 wrote (it records no
    # `system_architecture`: a pass it made is refused at ingest for its
    # missing selection, and its judge skips lazy_html for the cc_precompiler
    # read) is built again once a day old, until a new worker writes it. A
    # B1 worker's row of any status stands; a builder version bump re-queues
    # everything (the test above).
    test "a row a worker from before B1 wrote is built again after a day" do
      name = unique("hn")
      run!(name, "1.0.0", [declared("rustler_precompiled")])
      downloads!(name, 10_000_000)
      package = Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog)

      rows =
        for {toolchain, status, arch, reason} <- [
              {"1.20/29", :fail, nil, "refused at ingest: no exact origin: records no selection"},
              {"1.19/28", :skipped, nil, "compile-time host read: erlang:system_info/1"},
              {"1.20/29", :skipped, "aarch64-unknown-linux-gnu", "bakes the build path: X"},
              {"1.19/28", :fail, "aarch64-unknown-linux-gnu",
               "refused at ingest: no exact origin: records no nif_version read"}
            ] do
          triple = if arch, do: "aarch64-linux-gnu", else: "x86_64-linux-gnu"

          Catalog.HostNativeBuild
          |> Ash.Changeset.for_create(:upsert, %{
            package_id: package.id,
            version: "1.0.0",
            toolchain: toolchain,
            triple: triple,
            builder_version: 2,
            status: status,
            reason: reason,
            system_architecture: arch
          })
          |> Ash.create!(domain: Catalog)
        end

      # Not within the day.
      assert :ok = perform_job(HostNativeSweep, %{})
      assert Enum.filter(queued(), &(elem(&1, 0) == name)) == []

      for row <- rows do
        Portal.Repo.query!(
          "UPDATE catalog_host_native_builds SET updated_at = now() - interval '2 days' WHERE id = $1",
          [Ecto.UUID.dump!(row.id)]
        )
      end

      assert :ok = perform_job(HostNativeSweep, %{})
      mine = Enum.filter(queued(), &(elem(&1, 0) == name))
      assert Enum.any?(mine, &match?({_, _, "1.20/29", "x86_64-linux-gnu", _}, &1))
      assert Enum.any?(mine, &match?({_, _, "1.19/28", "x86_64-linux-gnu", _}, &1))
      refute Enum.any?(mine, &match?({_, _, _, "aarch64-linux-gnu", _}, &1))
    end

    # F5: each architecture's queue has its own cap, so a slow or offline
    # aarch64 builder does not stop the x86_64 builds.
    test "a full queue of one architecture does not hold the other" do
      Application.put_env(:portal, HostNativeSweep, enabled: true, max_per_run: 2)
      name = unique("hn")
      run!(name, "1.0.0", [declared("rustler_precompiled")])
      downloads!(name, 10_000_000)

      for i <- 1..2 do
        {:ok, _} =
          %{
            "package" => "waiting_#{i}",
            "version" => "1.0.0",
            "toolchain" => "1.20/29",
            "triple" => "aarch64-linux-gnu",
            "builder_version" => 2
          }
          |> Portal.Workers.HostNativeBuild.new(queue: "host_native_aarch64")
          |> Oban.insert()
      end

      assert :ok = perform_job(HostNativeSweep, %{})
      mine = Enum.filter(queued(), &(elem(&1, 0) == name))
      assert length(mine) == 2
      assert Enum.all?(mine, &match?({_, _, _, "x86_64-linux-gnu", "host_native_x86_64"}, &1))

      # With both queues full, nothing.
      assert :ok = perform_job(HostNativeSweep, %{})
      assert length(Enum.filter(queued(), &(elem(&1, 0) == name))) == 2
    end

    test "at most max_per_run builds a run, the most downloaded first" do
      Application.put_env(:portal, HostNativeSweep, enabled: true, max_per_run: 4)
      top = unique("top")
      low = unique("low")
      run!(top, "1.0.0", [declared("rustler_precompiled")])
      run!(low, "1.0.0", [declared("cc_precompiler")])
      downloads!(top, 900_000_000)
      downloads!(low, 800_000_000)

      assert :ok = perform_job(HostNativeSweep, %{})
      assert Enum.all?(queued(), &(elem(&1, 0) == top))
      assert length(queued()) == 4
    end

    test "nothing while the setting or the sweep is off" do
      name = unique("hn")
      run!(name, "1.0.0", [declared("rustler_precompiled")])

      {:ok, _} = Portal.Settings.save(%{host_native_enabled: false})
      assert :ok = perform_job(HostNativeSweep, %{})
      assert queued() == []

      {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})
      Application.put_env(:portal, HostNativeSweep, enabled: false, max_per_run: 100)
      assert :ok = perform_job(HostNativeSweep, %{})
      assert queued() == []
    end
  end
end
