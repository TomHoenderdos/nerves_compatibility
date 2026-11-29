defmodule Portal.Catalog.ToolchainProbeUnrevokeTest do
  @moduledoc """
  A toolchain build revoked for its own compile-time probe
  (`ToolchainBuild.probe_revocation/0`) is served again by a rebuild that
  passes and was judged by a worker that records probe inputs (the
  `probe_inputs` observations key). Every other rebuild leaves it revoked,
  and a row revoked for its withheld closure behaves as before.
  """

  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, ToolchainBuild}

  @domain Portal.Catalog
  @version "0.1.0"
  @decimal %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}}
  @liveview Map.put(@decimal, "phoenix_live_view", %{"version" => "1.1.0", "checksum" => "def"})
  @input %{"kind" => "probe", "of" => "otp_app", "name" => "wx", "answer" => "absent"}

  defp name, do: "probe_rev_#{System.unique_integer([:positive])}"

  # What the trace of a worker that records probe inputs writes: the
  # `probe_inputs` key, a list (empty when the build made no such probe).
  defp recorded(name),
    do: %{
      "probe_inputs" => [%{"of" => "otp_app", "name" => "wx", "via" => "x", "owner" => name}],
      "refusals" => [],
      "problems" => []
    }

  # A rebuild by a worker that records probe inputs, with the input it
  # carries; `opts` override.
  defp rebuild(name, opts \\ []) do
    ingest_toolchain_build(
      name,
      @version,
      Keyword.merge([compile_observations: recorded(name), compile_inputs: [@input]], opts)
    )
  end

  defp reload(row), do: Ash.get!(ToolchainBuild, row.id, domain: @domain)

  # Revoked with `reason`, at `at` when given (else now).
  defp revoke!(row, reason, at \\ nil) do
    row = row |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: @domain)

    Repo.query!(
      """
      UPDATE catalog_toolchain_builds
      SET revoked_reason = $2, revoked_at = coalesce($3::timestamp, revoked_at)
      WHERE id = $1
      """,
      [Ecto.UUID.dump!(row.id), reason, at && DateTime.to_naive(at)]
    )

    reload(row)
  end

  # A pass of a worker before probe inputs, revoked as the probe revocation
  # left it: with its reason, at its time (`probe_revocation_cutover/0`).
  defp probe_revoked!(name, opts \\ []) do
    {at, opts} = Keyword.pop(opts, :at, ToolchainBuild.probe_revocation_cutover())

    name
    |> ingest_toolchain_build(@version, Keyword.put_new(opts, :deps_lock, @decimal))
    |> revoke!(ToolchainBuild.probe_revocation(), at)
  end

  defp withheld_revoked!(name) do
    name
    |> ingest_toolchain_build(@version, deps_lock: @liveview)
    |> Ash.Changeset.for_update(:revoke, %{})
    |> Ash.update!(domain: @domain)
    |> Ash.Changeset.for_update(:mark_withheld_revoked, %{})
    |> Ash.update!(domain: @domain)
  end

  # The run ids of every build the version's manifest serves, in any list.
  defp served(name) do
    case Catalog.precompiled_manifest_v2(name) do
      %{"versions" => %{@version => version}} ->
        for list <- ["builds", "builds_with_inputs", "builds_closure"],
            entry <- Map.get(version, list) || [],
            uniq: true,
            do: entry["build"]["run_id"]

      _none ->
        []
    end
  end

  defp assert_revoked(row, name, reason) do
    row = reload(row)
    assert %DateTime{} = row.revoked_at
    assert row.revoked_reason == reason
    assert served(name) == []
  end

  test "the reason is a fixed value, apart from the withheld one" do
    assert ToolchainBuild.probe_revocation() == "compile-time probe revoked (own)"
    refute ToolchainBuild.probe_revocation() == ToolchainBuild.withheld_revocation()
  end

  test "the cutover is the probe revocation's own time" do
    assert ToolchainBuild.probe_revocation_cutover() == ~U[2026-11-21 13:01:33.162146Z]
    assert probe_revoked!(name()).revoked_at == ToolchainBuild.probe_revocation_cutover()
  end

  test "a row revoked with the reason before the cutover is un-revoked as well" do
    name = name()
    at = DateTime.add(ToolchainBuild.probe_revocation_cutover(), -1, :day)
    row = probe_revoked!(name, at: at)

    rebuild(name)
    assert reload(row).revoked_at == nil
  end

  # The proof holds only for a judgment made before probe inputs existed: a
  # later revocation with the same text is about what such a judge passed.
  test "a row revoked with the reason after the cutover stays revoked whatever its rebuild" do
    later = DateTime.add(ToolchainBuild.probe_revocation_cutover(), 1, :microsecond)

    for at <- [later, nil] do
      name = name()

      row =
        name
        |> ingest_toolchain_build(@version, deps_lock: @decimal)
        |> revoke!(ToolchainBuild.probe_revocation(), at)

      rebuild(name)
      rebuild(name, compile_observations: %{"probe_inputs" => []}, compile_inputs: nil)
      assert_revoked(row, name, ToolchainBuild.probe_revocation())
    end
  end

  test "a passing rebuild that records probe inputs un-revokes the row and serves it" do
    name = name()
    row = probe_revoked!(name)
    assert served(name) == []

    rebuilt = rebuild(name, deps_lock: @decimal)
    assert rebuilt.id == row.id

    row = reload(row)
    assert {row.revoked_at, row.revoked_reason, row.status} == {nil, nil, :pass}
    assert row.compile_inputs == [@input]
    assert served(name) == [row.run_id]

    # Only client 0.10 checks a probe input: the build is served with its inputs.
    assert %{"versions" => %{@version => %{"builds" => [], "builds_with_inputs" => [_]}}} =
             Catalog.precompiled_manifest_v2(name)
  end

  test "a passing rebuild with an empty probe_inputs list un-revokes the row" do
    name = name()
    row = probe_revoked!(name)

    rebuild(name, compile_observations: %{"probe_inputs" => []}, compile_inputs: nil)

    assert reload(row).revoked_at == nil
    assert served(name) == [reload(row).run_id]
  end

  test "a passing rebuild without the probe_inputs key stays revoked" do
    name = name()
    row = probe_revoked!(name)

    for observations <- [nil, %{"refusals" => [], "problems" => []}, %{"truncated" => true}] do
      rebuild(name, compile_observations: observations)
      assert_revoked(row, name, ToolchainBuild.probe_revocation())
    end
  end

  test "a probe_inputs value that is no list does not count" do
    name = name()
    row = probe_revoked!(name)

    for value <- [nil, "none", %{}] do
      rebuild(name, compile_observations: %{"probe_inputs" => value})
      assert_revoked(row, name, ToolchainBuild.probe_revocation())
    end
  end

  test "a skipped rebuild that records probe inputs stays revoked" do
    name = name()
    row = probe_revoked!(name)

    result =
      name
      |> toolchain_result(@version, compile_observations: recorded(name), status: "skipped")
      |> put_in(
        ["toolchain_build", "reason"],
        "compile-time probe of whether a module is loaded: x"
      )
      |> put_in(["toolchain_build", "file_manifest"], nil)

    assert {:ok, skipped} = Ingestion.ingest_toolchain(result, ingest_opts(name, @version))
    assert skipped.status == :skipped
    assert_revoked(row, name, ToolchainBuild.probe_revocation())
  end

  test "a failed rebuild that records probe inputs stays revoked" do
    name = name()
    row = probe_revoked!(name)

    rebuild(name, status: "error")

    row = reload(row)
    assert row.status == :fail
    assert_revoked(row, name, ToolchainBuild.probe_revocation())
  end

  # The kept row is itself a pass with the key, revoked with the reason at
  # the cutover (what a node without the un-revoke ingests): were the kept
  # path to un-revoke, this row would be served.
  test "a kept row (a transient could-not-judge) stays revoked" do
    name = name()
    row = probe_revoked!(name, compile_observations: recorded(name), compile_inputs: [@input])
    assert %{"probe_inputs" => [_]} = row.compile_observations
    assert {row.status, row.revoked_at} == {:pass, ToolchainBuild.probe_revocation_cutover()}

    observations = Map.put(recorded(name), "trace_stats", %{"transient" => true})

    result =
      name
      |> toolchain_result(@version, compile_observations: observations, status: "skipped")
      |> put_in(["toolchain_build", "reason"], Compatibility.Portability.could_not_judge())
      |> put_in(["toolchain_build", "file_manifest"], nil)

    assert {:ok, kept} = Ingestion.ingest_toolchain(result, ingest_opts(name, @version))
    assert kept.id == row.id
    assert kept.status == :pass
    assert_revoked(row, name, ToolchainBuild.probe_revocation())
  end

  test "a row revoked for any other reason stays revoked" do
    for reason <- [
          nil,
          "otp application probe revoked",
          "compile-time probe revoked",
          "leaked secret"
        ] do
      name = name()
      row = name |> ingest_toolchain_build(@version, deps_lock: @decimal) |> revoke!(reason)

      rebuild(name)
      assert_revoked(row, name, reason)
    end
  end

  # The builds of the identity the revoked row kept beside it share its
  # version's code and were judged by the same worker: the un-revoke serves
  # the rebuild alone (`EarlierBuilds.push/3`).
  test "the un-revoke drops the earlier builds the revocation hid" do
    name = name()
    other = Map.put(@decimal, "certifi", %{"version" => "2.18.0", "checksum" => "c"})
    ingest_toolchain_build(name, @version, deps_lock: other)

    row = probe_revoked!(name)
    assert [%{"deps_lock" => ^other}] = row.earlier_builds

    rebuild(name, deps_lock: @decimal)

    row = reload(row)
    assert row.revoked_at == nil
    assert row.earlier_builds == []
    assert served(name) == [row.run_id]
  end

  defp unrevoke(row, args),
    do: row |> Ash.Changeset.for_update(:unrevoke_rebuilt, args) |> Ash.update(domain: @domain)

  defp stale?({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.all?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp stale?(_result), do: false

  @cutover ToolchainBuild.probe_revocation_cutover()

  test ":unrevoke_rebuilt takes the reason it un-revokes, and only a row revoked with it" do
    withheld = ToolchainBuild.withheld_revocation()
    probe = ToolchainBuild.probe_revocation()

    for reason <- [withheld, probe] do
      row = name() |> ingest_toolchain_build(@version) |> revoke!(reason, @cutover)

      assert {:ok, %{revoked_at: nil, revoked_reason: nil}} = unrevoke(row, %{reason: reason})
    end

    # Each caller's filter is exact: one reason's proof never un-revokes the other's row.
    for {row_reason, asked} <- [{withheld, probe}, {probe, withheld}] do
      row = name() |> ingest_toolchain_build(@version) |> revoke!(row_reason, @cutover)

      assert stale?(unrevoke(row, %{reason: asked}))
      assert %DateTime{} = reload(row).revoked_at
    end

    for reason <- [
          nil,
          "",
          "otp application probe revoked",
          "compile-time probe revoked",
          "compile-time probe revoked (own) ",
          "Compile-time probe revoked (own)",
          "withheld closure, compile-time probe revoked (own)"
        ] do
      row = name() |> ingest_toolchain_build(@version) |> revoke!(reason, @cutover)

      for asked <- [withheld, probe] do
        assert stale?(unrevoke(row, %{reason: asked}))
        assert %DateTime{} = reload(row).revoked_at
      end
    end
  end

  test ":unrevoke_rebuilt refuses a reason it does not un-revoke, or none" do
    row = name() |> ingest_toolchain_build(@version) |> revoke!("leaked secret", @cutover)

    for args <- [%{}, %{reason: nil}, %{reason: ""}, %{reason: "leaked secret"}] do
      assert {:error, %Ash.Error.Invalid{} = error} = unrevoke(row, args)
      refute stale?({:error, error})
      assert %DateTime{} = reload(row).revoked_at
    end
  end

  test ":unrevoke_rebuilt keeps a probe-reason row revoked after the cutover" do
    probe = ToolchainBuild.probe_revocation()
    later = DateTime.add(@cutover, 1, :microsecond)

    for at <- [later, nil] do
      row = name() |> ingest_toolchain_build(@version) |> revoke!(probe, at)
      assert stale?(unrevoke(row, %{reason: probe}))
      assert %DateTime{} = reload(row).revoked_at
    end

    # A withheld-closure row has no cutover.
    row =
      name() |> ingest_toolchain_build(@version) |> revoke!(ToolchainBuild.withheld_revocation())

    assert {:ok, %{revoked_at: nil}} =
             unrevoke(row, %{reason: ToolchainBuild.withheld_revocation()})
  end

  describe "each reason keeps its own proof" do
    test "a withheld-closure row is un-revoked by its R5 rebuild, not by probe inputs" do
      name = name()
      row = withheld_revoked!(name)

      rebuild(name, deps_lock: @liveview)
      assert_revoked(row, name, ToolchainBuild.withheld_revocation())

      rebuild(name, deps_lock: @liveview, compile_env_rule: 1)
      row = reload(row)
      assert {row.revoked_at, row.revoked_reason, row.compile_env_rule} == {nil, nil, 1}
    end

    test "a probe-revoked row is not un-revoked by an R5 rebuild without probe inputs" do
      name = name()
      row = probe_revoked!(name)

      ingest_toolchain_build(name, @version, deps_lock: @decimal, compile_env_rule: 1)
      assert_revoked(row, name, ToolchainBuild.probe_revocation())
    end
  end
end
