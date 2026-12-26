defmodule Portal.HostNativeTest do
  # Host-native builds (board #85): queued, ingested and published only
  # while the `host_native_enabled` setting is on, each file verified again
  # on the host (`Portal.HostNative.Ingest`).
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  import Portal.PrecompiledFixtures, only: [plugin_registry: 0, plugin_registry: 1]

  alias Portal.Catalog
  alias Portal.Catalog.{ArtifactMembership, HostNativeBuild}
  alias Portal.HostNative
  alias Portal.HostNative.Ingest
  alias Portal.{BatchHooks, PrecompiledFixtures}
  alias Portal.Precompiled.{Batches, Manifests}

  @elf Path.expand("../../../compatibility/test/fixtures/elf", __DIR__)
  @triple "aarch64-linux-gnu"
  @archive "libfx-v1.0.0-nif-2.17-aarch64-unknown-linux-gnu.so.tar.gz"
  @arch "aarch64-unknown-linux-gnu"
  @url "https://github.com/x/fx/releases/download/v1.0.0/" <> @archive
  # B1: the downloader's reads of the triple and the NIF version.
  @system_info [
    %{"kind" => "system_info", "key" => "system_architecture", "value" => @arch},
    %{"kind" => "system_info", "key" => "nif_version", "value" => "2.18"}
  ]
  # F9: rustler_precompiled's target overrides, read and recorded unset.
  @targets for name <- ~w(TARGET_ABI TARGET_ARCH TARGET_OS TARGET_VENDOR),
               do: %{
                 "kind" => "env",
                 "name" => name,
                 "value" => "g3cFZXJyb3I",
                 "set_by" => "host"
               }
  @record @targets ++ @system_info

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  defp unique, do: "hnpkg_#{System.unique_integer([:positive])}"
  defp nif, do: File.read!(Path.join(@elf, "nif_aarch64.so"))
  defp on!, do: {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})
  defp off!, do: {:ok, _} = Portal.Settings.save(%{host_native_enabled: false})

  defp tmp(name) do
    dir = Path.join(System.tmp_dir!(), "#{name}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp tar(entries, opts) do
    path = Path.join(tmp("hn-tar"), "t")
    :ok = :erl_tar.create(String.to_charlist(path), entries, opts)
    File.read!(path)
  end

  defp archive, do: tar([{~c"libfx.so", nif()}], [:compressed])

  # The package's Hex tarball: `files` at the root of its contents.
  defp hex_tarball(files) do
    contents =
      tar(for({p, b} <- Map.put(files, "lib/fx.ex", "x"), do: {to_charlist(p), b}), [:compressed])

    tar([{~c"VERSION", "3"}, {~c"CHECKSUM", "0"}, {~c"contents.tar.gz", contents}], [])
  end

  defp entry(path, bytes, mode),
    do: %{"path" => path, "sha256" => sha(bytes), "size" => byte_size(bytes), "mode" => mode}

  # The one archive the origins name, as the worker records it.
  defp selection([%{"archive_sha256" => sum} | _]), do: selection(sum)

  defp selection(sum) when is_binary(sum),
    do: %{
      "downloader" => "rustler_precompiled",
      "archive" => @archive,
      "archive_sha256" => sum,
      "nif" => "2.17",
      "target" => "aarch64-unknown-linux-gnu",
      "variant" => nil,
      "url" => @url
    }

  defp selection(_origins), do: nil

  defp result(name, tarball, origins) do
    %{
      "scope" => "host_native",
      "finished_at" => "2026-11-16T10:00:00Z",
      "package" => %{"name" => name, "version" => "1.0.0"},
      "systems" => %{},
      "host_native_build" => %{
        "status" => "pass",
        "triple" => @triple,
        "libc" => "glibc",
        "elixir" => "1.20.5",
        "otp" => "29",
        "otp_full" => "29.0.1",
        "nif_version" => "2.18",
        "system_architecture" => @arch,
        "selection" => selection(origins),
        "deps_lock" => %{},
        "package_checksum" => sha(tarball),
        "compile_env" => [],
        "compile_env_rule" => 1,
        "compile_inputs" => @record,
        "judge_revision" => 19,
        "manager" => "mix",
        "origins" => origins,
        "file_manifest" => %{
          "ebin" => [entry("ebin/fx.app", "{application,fx,[]}.", 33_188)],
          "priv" => [entry("priv/native/libfx.so", nif(), 33_261)]
        }
      }
    }
  end

  defp files_dir(blobs) do
    dir = tmp("hn-files")
    Enum.each(blobs, &File.write!(Path.join(dir, sha(&1)), &1))
    dir
  end

  defp opts(name, files_dir, tarball, extra \\ %{}) do
    Map.merge(
      %{
        run_id: "hn-#{System.unique_integer([:positive])}",
        image_digest: "sha256:hn",
        files_dir: files_dir,
        package: name,
        version: "1.0.0",
        toolchain: "1.20/29",
        triple: @triple,
        builder_version: 2,
        hex_tarball: fn _name, _version -> {:ok, tarball} end,
        hex_outer_checksum: fn _name, _version -> {:ok, sha(tarball)} end
      },
      extra
    )
  end

  defp ingest(name, tarball, origins, blobs) do
    Ingest.ingest(result(name, tarball, origins), opts(name, files_dir(blobs), tarball))
  end

  defp origin(archive),
    do: %{
      "path" => "priv/native/libfx.so",
      "checksum_file" => "checksum-Elixir.Fx.Native.exs",
      "archive" => @archive,
      "archive_sha256" => sha(archive)
    }

  # A downloader: its tarball's checksum file pins the archive the NIF is a
  # member of, and the run handed over both. `{tarball, origins, blobs}`.
  defp downloader do
    archive = archive()
    checksum = ~s(%{"#{@archive}" => "sha256:#{sha(archive)}"}\n)
    tarball = hex_tarball(%{"checksum-Elixir.Fx.Native.exs" => checksum})
    {tarball, [origin(archive)], ["{application,fx,[]}.", nif(), archive]}
  end

  describe "the setting" do
    test "off by default: nothing is queued" do
      refute HostNative.enabled?()
      assert HostNative.enqueue("fx", "1.0.0") == {:error, :disabled}
    end

    test "on: a build is queued on its triple's architecture's queue" do
      on!()

      assert {:ok, job} = HostNative.enqueue("fx", "1.0.0", triple: "aarch64-linux-gnu")
      assert job.queue == "host_native_aarch64"
      assert %{"triple" => "aarch64-linux-gnu", "builder_version" => 2} = job.args

      assert HostNative.enqueue("fx", "1.0.0", triple: "x86_64-linux-musl") ==
               {:error, :unknown_triple}

      assert HostNative.queue("x86_64-linux-gnu") == {:ok, "host_native_x86_64"}
    end
  end

  describe "ingest" do
    # Nothing checks what a compile in the run assumed of the builder's CPU
    # (`-march=native`), its run paths, or what it downloaded unchecked.
    test "a NIF the package compiled in the run is refused, with no files" do
      name = unique()
      tarball = hex_tarball(%{})

      assert {:ok, %{status: :fail, reason: reason, file_manifest: nil, origins: nil} = row} =
               ingest(name, tarball, [], ["{application,fx,[]}.", nif()])

      assert reason ==
               "refused at ingest: native file compiled in the run, " <>
                 "not a checksum-pinned download: priv/native/libfx.so"

      assert ArtifactMembership
             |> Ash.Query.filter(host_native_build_id == ^row.id)
             |> Ash.read!(domain: Catalog) == []
    end

    test "a downloader's NIF is stored with the host's own ELF facts" do
      {tarball, origins, blobs} = downloader()
      assert {:ok, row} = ingest(unique(), tarball, origins, blobs)

      assert %{status: :pass, triple: @triple, nif_version: "2.18", origins: ^origins} = row
      assert row.elf_needs["libc.so.6"] == ["GLIBC_2.17"]
      assert row.system_architecture == @arch
      assert row.selection == selection(origins)

      shas =
        ArtifactMembership
        |> Ash.Query.filter(host_native_build_id == ^row.id)
        |> Ash.read!(domain: Catalog)
        |> Enum.map(& &1.sha256)

      assert sha(nif()) in shas
    end

    # B1: a build is served by default only with the record a client
    # matches exactly, so the host checks it as it checks the origins: the
    # one archive every origin names, what its name says, its URL, and the
    # downloader's reads of the triple and the NIF version with the row's
    # own values.
    test "a pass without the exact-origin record is refused, with no files" do
      {tarball, origins, blobs} = downloader()
      [origin] = origins
      good = selection(origins)
      other = String.replace(@archive, "1.0.0", "1.0.1")

      for {change, why} <- [
            {&Map.delete(&1, "selection"), "records no selection"},
            {&Map.put(&1, "selection", Map.delete(good, "url")), "records a malformed selection"},
            {&Map.put(&1, "selection", %{good | "url" => "https://user@x.org/" <> @archive}),
             "records a malformed selection"},
            {&Map.put(&1, "selection", %{good | "nif" => "2.16"}),
             "records a selection its archive name does not make"},
            {&Map.put(&1, "selection", %{good | "archive_sha256" => sha("x")}),
             "selects an archive its origins do not name"},
            {&Map.put(&1, "origins", [origin, %{origin | "archive" => other}]),
             "selects an archive its origins do not name"},
            {&Map.put(&1, "compile_inputs", @targets ++ tl(@system_info)),
             "records no system_architecture read"},
            {&Map.put(&1, "compile_inputs", @targets ++ [hd(@system_info)]),
             "records no nif_version read"},
            {&Map.put(&1, "compile_inputs", tl(@targets) ++ @system_info),
             "records no unset TARGET_ABI read"},
            {&Map.put(&1, "nif_version", "2.17"),
             "records a nif_version read that is not its VM's"},
            {&Map.put(&1, "system_architecture", "aarch64-redhat-linux-gnu"),
             "records a system_architecture read that is not its VM's"},
            {&Map.delete(&1, "system_architecture"),
             "records a system_architecture read that is not its VM's"}
          ] do
        name = unique()
        result = update_in(result(name, tarball, origins), ["host_native_build"], change)

        assert {:ok, %{status: :fail, reason: reason, file_manifest: nil, selection: nil} = row} =
                 Ingest.ingest(result, opts(name, files_dir(blobs), tarball)),
               why

        assert reason in [
                 "refused at ingest: no exact origin: " <> why,
                 # An origin the host cannot verify fails before the record.
                 "refused at ingest: names other origins than its files have"
               ],
               inspect({why, reason})

        assert ArtifactMembership
               |> Ash.Query.filter(host_native_build_id == ^row.id)
               |> Ash.read!(domain: Catalog) == []
      end
    end

    test "a native file outside priv is refused, with no files" do
      {tarball, origins, blobs} = downloader()
      name = unique()

      result =
        update_in(
          result(name, tarball, origins),
          ["host_native_build", "file_manifest", "ebin"],
          &[entry("ebin/libextra.so", nif(), 33_261) | &1]
        )

      assert {:ok, %{status: :fail, reason: reason, file_manifest: nil}} =
               Ingest.ingest(result, opts(name, files_dir(blobs), tarball))

      assert reason == "refused at ingest: ships a native file outside priv (ebin/libextra.so)"
    end

    # An ingest whose `missing` blob is in the object store only, as `object`.
    defp bucket_only_ingest(result, tarball, blobs, missing, object) do
      s = Portal.Test.ArtifactRemoteEnv.put(:upload)
      Portal.Test.ArtifactRemoteEnv.put_blob(s, object, sha(missing))
      _ = File.rm(Portal.ArtifactStore.blob_path(sha(missing)))
      name = result["package"]["name"]
      Ingest.ingest(result, opts(name, files_dir(blobs -- [missing]), tarball))
    end

    defp with_extra_ebin(name, tarball, origins, bytes) do
      update_in(
        result(name, tarball, origins),
        ["host_native_build", "file_manifest", "ebin"],
        &[entry("ebin/libextra.so", bytes, 33_261) | &1]
      )
    end

    test "an ebin file only the object store holds has its head read" do
      {tarball, origins, blobs} = downloader()
      extra = nif() <> "extra"
      result = with_extra_ebin(unique(), tarball, origins, extra)

      assert {:ok, %{status: :fail, reason: reason}} =
               bucket_only_ingest(result, tarball, [extra | blobs], extra, extra)

      assert reason == "refused at ingest: ships a native file outside priv (ebin/libextra.so)"
    end

    test "an ebin object over its manifest size is refused, not retried" do
      {tarball, origins, blobs} = downloader()
      extra = "small"
      result = with_extra_ebin(unique(), tarball, origins, extra)

      assert {:ok, %{status: :fail, reason: reason}} =
               bucket_only_ingest(result, tarball, [extra | blobs], extra, extra <> "more")

      assert reason ==
               "refused at ingest: ships a file over its manifest size or 128 MiB (ebin/libextra.so)"
    end

    test "a priv file only the object store holds is read and judged" do
      name = unique()
      tarball = hex_tarball(%{})
      blobs = ["{application,fx,[]}.", nif()]
      s = Portal.Test.ArtifactRemoteEnv.put(:upload)
      Portal.Test.ArtifactRemoteEnv.put_blob(s, nif())
      _ = File.rm(Portal.ArtifactStore.blob_path(sha(nif())))

      result =
        put_in(result(name, tarball, []), ["host_native_build", "triple"], "x86_64-linux-gnu")

      opts = opts(name, files_dir(blobs -- [nif()]), tarball, %{triple: "x86_64-linux-gnu"})

      assert {:ok, %{status: :fail, reason: reason}} = Ingest.ingest(result, opts)
      assert reason =~ "x86_64-linux-gnu cannot load (priv/native/libfx.so)"
    end

    test "a priv object over the priv budget is refused, not retried" do
      name = unique()
      tarball = hex_tarball(%{})
      over = :binary.copy(<<0>>, 128 * 1024 * 1024 + 1)

      assert {:ok, %{status: :fail, reason: reason}} =
               bucket_only_ingest(
                 result(name, tarball, []),
                 tarball,
                 ["{application,fx,[]}.", nif()],
                 nif(),
                 over
               )

      assert reason == "refused at ingest: ships more than 128 MiB of priv files"
    end

    test "a could-not-judge names its cause, with no files" do
      name = unique()
      tarball = hex_tarball(%{})

      result =
        name
        |> result(tarball, [])
        |> update_in(["host_native_build"], fn build ->
          Map.merge(build, %{
            "status" => "skipped",
            "reason" => "portability could not be judged",
            "compile_observations" => %{"problems" => ["traced compile exited 1"]}
          })
        end)

      assert {:ok, %{status: :skipped, reason: reason, file_manifest: nil}} =
               Ingest.ingest(result, opts(name, files_dir([]), tarball))

      assert reason == "portability could not be judged (traced compile exited 1)"
    end

    test "a NIF of another machine is refused, with no files" do
      name = unique()
      tarball = hex_tarball(%{})

      opts =
        opts(name, files_dir(["{application,fx,[]}.", nif()]), tarball, %{
          triple: "x86_64-linux-gnu"
        })

      result =
        put_in(result(name, tarball, []), ["host_native_build", "triple"], "x86_64-linux-gnu")

      assert {:ok, %{status: :fail, reason: reason, file_manifest: nil}} =
               Ingest.ingest(result, opts)

      assert reason =~ "x86_64-linux-gnu cannot load (priv/native/libfx.so)"
    end

    # The library a user's own compile loads is picked by env its native
    # tool reads (rustler_precompiled's TARGET_* overrides, a force-build
    # variable), which only the build's compile inputs carry: a client takes
    # a build without that list (as builds from before 0.6.0 have none), so
    # a pass without it would reach a user whose env picks another library.
    test "a pass that records no compile inputs is refused, with no files" do
      {tarball, origins, blobs} = downloader()
      name = unique()

      result =
        update_in(
          result(name, tarball, origins),
          ["host_native_build"],
          &Map.delete(&1, "compile_inputs")
        )

      assert {:ok, %{status: :fail, reason: reason, file_manifest: nil, origins: nil}} =
               Ingest.ingest(result, opts(name, files_dir(blobs), tarball))

      assert reason == "refused at ingest: records no compile inputs"
    end

    # Round 5, R3-2: a declared-absent probe of a module another popular
    # package defines refuses here too (`Portal.Catalog.ModuleIndex`); with
    # no complete index, every recorded probe does.
    test "a declared-absent probe the module index refuses is refused, with no files" do
      {tarball, origins, blobs} = downloader()
      name = unique()

      record = %{
        "kind" => "module_absent",
        "module" => "Elixir.Money",
        "declared" => ["ex_money"],
        "declared_apps" => ["ex_money"],
        "via" => "Code.ensure_loaded?/1"
      }

      result =
        put_in(
          result(name, tarball, origins),
          ["host_native_build", "compile_observations"],
          %{"declared_absent" => [record]}
        )

      assert {:ok, %{status: :fail, reason: reason, file_manifest: nil}} =
               Ingest.ingest(result, opts(name, files_dir(blobs), tarball))

      assert reason ==
               "refused at ingest: compile-time probe of a dependency outside the closure: " <>
                 "Elixir.Money via Code.ensure_loaded?/1 (module index not complete)"
    end

    # S10 review U2: the probe inputs are settled exactly as a toolchain
    # build's: a declared item the release index cannot confirm loses
    # `declared`, and the record it carries is its own, not refused.
    test "a probe input is settled and stored settled, and carries its record" do
      {tarball, origins, blobs} = downloader()
      name = unique()

      record = %{
        "kind" => "module_absent",
        "module" => "Elixir.Money",
        "declared" => ["ex_money"],
        "declared_apps" => ["ex_money"],
        "optional_of" => ["ex_money"],
        "via" => "Code.ensure_loaded?/1"
      }

      item = %{
        "kind" => "probe",
        "of" => "module",
        "name" => "Elixir.Money",
        "answer" => "absent",
        "definers" => ["ex_money"],
        "declared" => ["ex_money"]
      }

      result =
        result(name, tarball, origins)
        |> put_in(["host_native_build", "compile_observations"], %{"declared_absent" => [record]})
        |> put_in(["host_native_build", "compile_inputs"], [item | @record])

      assert {:ok, %{status: :pass, compile_inputs: [stored | system_info]}} =
               Ingest.ingest(result, opts(name, files_dir(blobs), tarball))

      assert stored == Map.delete(item, "declared")
      assert system_info == @record
    end

    test "a result naming another triple than the job is refused whole" do
      name = unique()
      tarball = hex_tarball(%{})
      opts = opts(name, files_dir([]), tarball, %{triple: "x86_64-linux-gnu"})

      assert {:error, {:identity_mismatch, _job, %{triple: @triple}}} =
               Ingest.ingest(result(name, tarball, []), opts)
    end
  end

  defmodule LoadRunStub do
    def load_run(_run_id), do: Process.get(:load_run)
  end

  describe "the ingest job" do
    setup do
      Application.put_env(:portal, :build_runner, LoadRunStub)
      on_exit(fn -> Application.delete_env(:portal, :build_runner) end)
    end

    test "stores a host-native result under the job's identity" do
      name = unique()
      {tarball, origins, blobs} = downloader()
      dir = files_dir(blobs)
      Process.put(:load_run, {:ok, %{result: result(name, tarball, origins), files_dir: dir}})
      Process.put({Portal.Test.FakeHexDeps, :tarball}, {:ok, tarball})
      Process.put({Portal.Test.FakeHexDeps, :outer_checksum}, {:ok, sha(tarball)})

      args = %{
        "kind" => "host_native",
        "run_id" => "hn-job",
        "image_digest" => "sha256:hn",
        "package" => name,
        "version" => "1.0.0",
        "toolchain" => "1.20/29",
        "triple" => @triple,
        "builder_version" => 2
      }

      assert :ok = perform_job(Portal.Workers.Ingest, args)

      assert [%{status: :pass, run_id: "hn-job"}] =
               HostNativeBuild
               |> Ash.Query.filter(package.name == ^name)
               |> Ash.read!(domain: Catalog)

      # The same result for a job of another triple is refused whole.
      Process.put(:load_run, {:ok, %{result: result(name, tarball, origins), files_dir: dir}})
      args = %{args | "triple" => "x86_64-linux-gnu", "run_id" => "hn-job-2"}
      assert {:cancel, _reason} = perform_job(Portal.Workers.Ingest, args)
    end
  end

  # Review H1: a host-native build's compiler is its own `otp_full`; one
  # made before the 2026-12-09 compiler fix and one after it are both
  # listed, each for the users on its own side of the floor.
  test "a pre-fix and a fixed host-native build of one key are both listed" do
    on!()
    name = unique()
    {tarball, origins, blobs} = downloader()
    {:ok, %{status: :pass}} = ingest(name, tarball, origins, blobs)

    fixed = put_in(result(name, tarball, origins), ["host_native_build", "otp_full"], "29.2")
    opts = opts(name, files_dir(blobs), tarball, %{builder_version: 3})
    {:ok, %{status: :pass}} = Ingest.ingest(fixed, opts)

    assert %{"versions" => %{"1.0.0" => %{"builds" => builds}}} =
             Catalog.precompiled_manifest(name)

    assert builds |> Enum.map(& &1["build"]["otp_full"]) |> Enum.sort() == ["29.0.1", "29.2"]
  end

  # The compiler-floor guard (OTP slow-rebuild design, T3): from
  # `HostNative.fixed_compiler_from/0` on, a build whose own `otp_full` is
  # not known to be on the fixed side of its major's floor is an `error`
  # with no files, and an existing pass of the identity stays as it is.
  describe "the compiler-floor guard" do
    test "is off below its builder version" do
      assert HostNative.fixed_compiler_from() > HostNative.builder_version()
    end

    for otp_full <- ["29.0.1", "29.1.3", nil] do
      test "a build compiled by #{inspect(otp_full)} at its version is an error with no files" do
        on!()
        name = unique()
        {tarball, origins, blobs} = downloader()

        result =
          put_in(
            result(name, tarball, origins),
            ["host_native_build", "otp_full"],
            unquote(otp_full)
          )

        opts =
          opts(name, files_dir(blobs), tarball, %{
            builder_version: HostNative.fixed_compiler_from()
          })

        assert {:ok, row} = Ingest.ingest(result, opts)

        assert {row.status, row.reason, row.file_manifest, row.native_files} ==
                 {:error,
                  "compiled before the OTP compiler fix (#{unquote(otp_full) || "unknown"})", nil,
                  nil}

        assert Catalog.precompiled_manifest(name) == nil
        refute Catalog.published_sha256?(sha(nif()))
      end
    end

    test "a later guard error leaves an existing pass as it is" do
      on!()
      name = unique()
      {tarball, origins, blobs} = downloader()
      version = %{builder_version: HostNative.fixed_compiler_from()}
      fixed = put_in(result(name, tarball, origins), ["host_native_build", "otp_full"], "29.2")

      {:ok, %{status: :pass} = served} =
        Ingest.ingest(fixed, opts(name, files_dir(blobs), tarball, version))

      {:ok, kept} =
        Ingest.ingest(
          result(name, tarball, origins),
          opts(name, files_dir(blobs), tarball, version)
        )

      assert {kept.id, kept.status, kept.run_id} == {served.id, :pass, served.run_id}
      assert Catalog.published_sha256?(sha(nif()))
    end

    # Review F6: the guard reads the row it keeps only once it holds the
    # identity's lock, so a pass another ingest writes under that lock is
    # the row it reads, never one it overwrites.
    test "a guard error reads the kept row only under the identity lock" do
      name = unique()
      {tarball, origins, blobs} = downloader()

      guard_opts =
        opts(name, files_dir(blobs), tarball, %{builder_version: HostNative.fixed_compiler_from()})

      # Written without an ingest: an ingest here would hold the lock until
      # the test's sandbox transaction ends.
      served =
        HostNativeBuild
        |> Ash.Changeset.for_create(:upsert, %{
          package_id:
            Catalog.Package
            |> Ash.Changeset.for_create(:create, %{name: name})
            |> Ash.create!(domain: Catalog)
            |> Map.fetch!(:id),
          version: guard_opts.version,
          toolchain: guard_opts.toolchain,
          triple: guard_opts.triple,
          builder_version: guard_opts.builder_version,
          status: :pass,
          run_id: "served-#{name}",
          finished_at: DateTime.utc_now()
        })
        |> Ash.create!(domain: Catalog)

      parent = self()
      handler = "f6-#{name}"

      :telemetry.attach(
        handler,
        [:portal, :repo, :query],
        fn _event, _measure, meta, _ ->
          if meta[:source] == "catalog_host_native_builds",
            do: send(parent, {:host_native_query, self()})
        end,
        nil
      )

      holder =
        Task.async(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Portal.Repo)

          Portal.Repo.transaction(fn ->
            :ok = Ingest.lock_identity(guard_opts)
            send(parent, :locked)
            receive do: (:release -> :ok)
          end)

          Ecto.Adapters.SQL.Sandbox.checkin(Portal.Repo)
        end)

      ingest =
        try do
          assert_receive :locked, 5_000
          ingest = Task.async(fn -> Ingest.ingest(result(name, tarball, origins), guard_opts) end)
          assert Task.yield(ingest, 300) == nil
          pid = ingest.pid
          refute_received {:host_native_query, ^pid}
          ingest
        after
          send(holder.pid, :release)
          Task.await(holder)
          :telemetry.detach(handler)
        end

      assert {:ok, kept} = Task.await(ingest)
      assert {kept.id, kept.status, kept.run_id} == {served.id, :pass, served.run_id}
    end
  end

  describe "publication" do
    setup do
      name = unique()
      {tarball, origins, blobs} = downloader()
      {:ok, %{status: :pass} = row} = ingest(name, tarball, origins, blobs)
      %{name: name, row: row}
    end

    test "listed as a host-native entry and served only while the setting is on", %{name: name} do
      refute Catalog.published_sha256?(sha(nif()))
      assert Catalog.precompiled_manifest(name) == nil
      refute Map.has_key?(Catalog.precompiled_fingerprints(), name)
      refute name in Catalog.packages_with_precompiled_files()

      on!()

      assert %{"versions" => %{"1.0.0" => version}} = Catalog.precompiled_manifest(name)

      assert [%{"target" => "host_native", "build" => build, "priv" => [priv]} = entry] =
               version["builds"]

      assert Portal.Precompiled.ManifestEntry.kind(entry) == :host_native

      assert %{"triple" => @triple, "libc" => "glibc", "nif_version" => "2.18", "native" => true} =
               build

      # B1: the exact-origin record a client takes the build by by default.
      assert %{"exact" => true, "system_architecture" => @arch} = build
      assert build["selection"] == selection(build["origins"])
      assert build["compile_inputs"] == @record

      assert build["elf"]["needs"]["libc.so.6"] == ["GLIBC_2.17"]
      assert priv["sha256"] == sha(nif())
      assert Catalog.published_sha256?(sha(nif()))
      assert name in Catalog.packages_with_precompiled_files()
      assert Map.has_key?(Catalog.precompiled_fingerprints(), name)
    end

    # Withdrawing one build: the setting and `Withheld` act per feature and
    # per package; a build found unsafe (a judge refinement rolled back, a
    # bad upstream archive) needs a lever of its own.
    test "revoke/1 lists, then takes a build out of the manifest, files and fingerprint",
         %{name: name, row: row} do
      alias Portal.Precompiled.HostNativeRevocation, as: Revocation

      on!()
      before = Map.fetch!(Catalog.precompiled_fingerprints(), name)

      assert {:dry_run, [listed]} = Revocation.revoke(package: name)
      assert listed.id == row.id and listed.package == name and listed.triple == @triple
      assert Catalog.published_sha256?(sha(nif()))

      assert {:error, :filter_required} = Revocation.revoke(dry_run: false)
      assert {:error, :filter_required} = Revocation.revoke(package: nil, dry_run: false)
      assert {:dry_run, []} = Revocation.revoke(package: name, judge_revision: 10_000)

      assert {:revoked, 1, [_], at} = Revocation.revoke(package: name, dry_run: false)
      assert Catalog.precompiled_manifest(name) == nil
      refute Catalog.published_sha256?(sha(nif()))
      refute name in Catalog.packages_with_precompiled_files()
      refute Map.get(Catalog.precompiled_fingerprints(), name) == before
      assert {at, 1} in Revocation.revocations()

      # A rebuild of the same identity stays revoked.
      {tarball, origins, blobs} = downloader()
      assert {:ok, %{revoked_at: %DateTime{}}} = ingest(name, tarball, origins, blobs)
      assert Catalog.precompiled_manifest(name) == nil

      assert {:ok, 1} = Revocation.undo(at)

      assert %{"versions" => %{"1.0.0" => %{"builds" => [%{"target" => "host_native"}]}}} =
               Catalog.precompiled_manifest(name)
    end

    test "the manifest route serves the documented shape", %{name: name} do
      on!()

      conn =
        Phoenix.ConnTest.build_conn()
        |> Phoenix.ConnTest.dispatch(
          PortalWeb.Endpoint,
          :get,
          "/api/precompiled/manifests/#{name}.json"
        )

      assert conn.status == 200
      PortalWeb.ApiSpecAssertions.assert_documented_response(conn, "getManifest")

      blob =
        Phoenix.ConnTest.build_conn()
        |> Phoenix.ConnTest.dispatch(
          PortalWeb.Endpoint,
          :get,
          "/api/precompiled/files/#{sha(nif())}"
        )

      assert blob.status in [200, 404]
    end

    # A batch reuses a package's manifests while its fingerprint holds, and
    # the setting changes no manifest of a package with no host-native row.
    test "a package without host-native builds keeps its fingerprint bytes" do
      other = "hn_fp_#{System.unique_integer([:positive])}"
      Portal.PrecompiledFixtures.ingest_toolchain_build(other, "0.1.0", deps_lock: %{})
      off = Map.fetch!(Catalog.precompiled_fingerprints(), other)
      refute off =~ "host_native"

      on!()
      assert Map.fetch!(Catalog.precompiled_fingerprints(), other) == off
    end

    # A batch remembers a package's manifests only when its fingerprint
    # read before the renders equals the one read after; the setting turned
    # on and off again between the two must still read as a change.
    test "the setting turned on and off again changes the fingerprint of its packages only",
         %{name: name} do
      PrecompiledFixtures.ingest_toolchain_build(name, "0.1.0")
      other = "hn_aba_#{System.unique_integer([:positive])}"
      PrecompiledFixtures.ingest_toolchain_build(other, "0.1.0")
      before = Catalog.precompiled_fingerprints()

      on!()
      off!()

      now = Catalog.precompiled_fingerprints()
      refute now[name] == before[name]
      assert now[other] == before[other]
    end

    @tag :tmp_dir
    test "the setting turned on during a batch and off again leaves no stale manifest",
         %{name: name, tmp_dir: dir} do
      # Listed while the setting is off, through a toolchain build.
      PrecompiledFixtures.ingest_toolchain_build(name, "0.1.0")
      BatchHooks.signing_key!(dir)
      on!()
      reads = BatchHooks.settings_reads(name)
      off!()

      hook = BatchHooks.flip_during_render(&on!/0, &off!/0, reads)
      {:ok, _b1} = Portal.BatchHooks.build_and_sign()
      assert BatchHooks.flipped?(hook)

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      {:ok, bytes} = Manifests.read(Batches.manifests(b2)[name])
      assert {:ok, ^bytes} = Manifests.render(name)
      refute bytes =~ ~s("host_native")
    end

    # Review S5 S1: a host-native build that ran a rebar3 plugin is withheld
    # while Hex has a release of it nobody reviewed.
    test "a build that ran a watched plugin is withheld, and served again once reviewed" do
      name = unique()
      {tarball, origins, blobs} = downloader()

      plugins = %{
        "rebar3_plugins" => [%{"owner" => "dep", "name" => "rebar3_hex", "version" => "7.5.0"}]
      }

      result =
        put_in(
          result(name, tarball, origins),
          ["host_native_build", "compile_observations"],
          plugins
        )

      {:ok, %{status: :pass}} = Ingest.ingest(result, opts(name, files_dir(blobs), tarball))
      on!()

      # A watch never written withholds it too (review S5 R4).
      refute name in Catalog.packages_with_precompiled_files()

      Portal.Precompiled.PluginWatch.refresh(plugin_registry())

      # The NIF's bytes are the setup's build's too: judged per package.
      assert name in Catalog.packages_with_precompiled_files()

      reviewed = Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Map.keys()

      watch = &Portal.Precompiled.PluginWatch.refresh(plugin_registry([{"rebar3_hex", &1}]))

      watch.(reviewed ++ ["9.0.0"])
      assert Catalog.precompiled_manifest(name) == nil
      refute name in Catalog.packages_with_precompiled_files()

      watch.(reviewed)

      assert %{"versions" => %{"1.0.0" => %{"builds" => [%{"target" => "host_native"}]}}} =
               Catalog.precompiled_manifest(name)

      assert name in Catalog.packages_with_precompiled_files()
    end

    # Review S5 S1: a host-native build with no plugin record whose compile
    # fetched a plugin (the `pubkey_os_cacerts` mark; tokenizers 0.5.2) is
    # rebuilt by no requeue: the hourly sweep marks it, and it is withheld.
    test "a build with the plugin mark and no record is withheld by the sweep" do
      name = unique()
      {tarball, origins, blobs} = downloader()

      mark = %{
        "os_type_reads" => [%{"module" => "pubkey_os_cacerts", "function" => "on_load"}]
      }

      result =
        put_in(
          result(name, tarball, origins),
          ["host_native_build", "compile_observations"],
          mark
        )

      {:ok, %{status: :pass}} = Ingest.ingest(result, opts(name, files_dir(blobs), tarball))
      on!()
      Portal.Precompiled.PluginWatch.refresh(plugin_registry())

      # Marked by its own ingest (review S5 final N1), before any sweep.
      assert Catalog.precompiled_manifest(name) == nil
      refute name in Catalog.packages_with_precompiled_files()

      # One an older release ingested is marked by the sweep.
      Portal.Repo.query!("DELETE FROM rebar3_plugin_runs WHERE package = '*'", [])
      assert name in Catalog.packages_with_precompiled_files()
      assert :ok = Portal.Precompiled.PluginWatch.mark_unrecorded()
      assert Catalog.precompiled_manifest(name) == nil
      refute name in Catalog.packages_with_precompiled_files()
    end

    # B1: only an exact-origin build is served at all: a row without the
    # record (one ingested before it existed) is listed nowhere, its files
    # included.
    test "a build without the exact-origin record is not served", %{name: name, row: row} do
      on!()
      assert [_] = HostNative.served(row.package_id, name)

      id = Ecto.UUID.dump!(row.id)

      for {column, value} <- [{"selection", row.selection}, {"system_architecture", @arch}] do
        Portal.Repo.query!(
          "UPDATE catalog_host_native_builds SET #{column} = NULL WHERE id = $1",
          [id]
        )

        assert HostNative.served(row.package_id, name) == [], column
        assert Catalog.precompiled_manifest(name) == nil
        refute Catalog.published_sha256?(sha(nif()))
        refute name in Catalog.packages_with_precompiled_files()

        Portal.Repo.query!("UPDATE catalog_host_native_builds SET #{column} = $2 WHERE id = $1", [
          id,
          value
        ])

        assert [_] = HostNative.served(row.package_id, name)
      end

      # A record whose system_info reads are not the row's own.
      for inputs <- [
            @targets ++ tl(@system_info),
            @targets ++ [hd(@system_info)],
            @targets ++ [hd(@system_info), %{hd(tl(@system_info)) | "value" => "2.17"}]
          ] do
        Portal.Repo.query!(
          "UPDATE catalog_host_native_builds SET compile_inputs = $2 WHERE id = $1",
          [id, inputs]
        )

        assert HostNative.served(row.package_id, name) == [], inspect(inputs)
        refute HostNative.exact?(Ash.get!(HostNativeBuild, row.id, domain: Catalog))
        refute Catalog.published_sha256?(sha(nif()))
        refute name in Catalog.packages_with_precompiled_files()
      end

      Portal.Repo.query!(
        "UPDATE catalog_host_native_builds SET compile_inputs = $2 WHERE id = $1",
        [id, @record]
      )

      assert [_] = HostNative.served(row.package_id, name)
      assert Catalog.published_sha256?(sha(nif()))
    end

    test "a revoked build is not served", %{name: name, row: row} do
      on!()
      row |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: Catalog)
      assert Catalog.precompiled_manifest(name) == nil
      refute Catalog.published_sha256?(sha(nif()))

      assert [%HostNativeBuild{}] =
               Ash.read!(HostNativeBuild, domain: Catalog) |> Enum.filter(&(&1.id == row.id))
    end
  end
end
