defmodule Portal.Catalog.ArtifactMembershipRowsTest do
  use Portal.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Portal.Catalog.{ArtifactMembership, Ingestion, ToolchainBuild}
  alias Portal.Repo

  @sha String.duplicate("a", 64)
  @other String.duplicate("b", 64)

  # Outside the sandbox, as `Portal.Catalog.IngestionPackageRowTest`: each
  # task holds its own connection and its own transaction. The package and
  # its build are unique to this run, random because the rows are committed,
  # and removed afterwards.
  setup do
    name =
      "mbrow_#{System.unique_integer([:positive])}_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

    tb =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, package_id} = Ingestion.ensure_package_id(name)

        ToolchainBuild
        |> Ash.Changeset.for_create(:create, %{
          package_id: package_id,
          version: "1.0.0",
          toolchain: "1.19/28",
          builder_version: 1,
          status: :pass
        })
        |> Ash.create!(domain: Portal.Catalog)
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        id = Ecto.UUID.dump!(tb.id)

        Repo.delete_all(
          from(m in "catalog_artifact_memberships", where: m.toolchain_build_id == ^id)
        )

        Repo.delete_all(from(t in "catalog_toolchain_builds", where: t.id == ^id))
        Repo.delete_all(from(p in "catalog_packages", where: p.name == ^name))
      end)
    end)

    %{tb: tb}
  end

  # A retry or a rebuild with the same files inserts memberships its row
  # holds already, inside the ingest transaction.
  test "a membership that is there already is neither written again nor locked; a new one is inserted",
       %{tb: tb} do
    :ok = Sandbox.unboxed_run(Repo, fn -> insert(tb, [@sha]) end)
    xmin = Sandbox.unboxed_run(Repo, fn -> xmin(tb, @sha) end)
    parent = self()

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transaction(fn ->
            :ok = insert(tb, [@sha])
            send(parent, :holding)
            receive do: (:release -> :ok)
          end)
        end)
      end)

    assert_receive :holding, 5_000

    assert {:ok, :ok} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transaction(fn ->
                 Repo.query!("SET LOCAL lock_timeout = '500ms'")
                 :ok = insert(tb, [@sha, @other])

                 Repo.query!(
                   "SELECT 1 FROM catalog_artifact_memberships " <>
                     "WHERE toolchain_build_id = $1 AND sha256 = $2 FOR KEY SHARE",
                   [Ecto.UUID.dump!(tb.id), @sha]
                 )

                 :ok
               end)
             end)

    send(holder.pid, :release)
    assert {:ok, :ok} = Task.await(holder)
    assert Sandbox.unboxed_run(Repo, fn -> xmin(tb, @sha) end) == xmin
    assert Sandbox.unboxed_run(Repo, fn -> shas(tb) end) == [@sha, @other]
  end

  # Two transactions that insert one new membership: the second one's insert
  # waits on the first one's, does nothing once that one commits, and
  # inserts the row when that one rolls back instead.
  for outcome <- [:commit, :rollback] do
    test "two first inserts of one membership end with one row (first one: #{outcome})",
         %{tb: tb} do
      parent = self()

      first =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Repo.transaction(fn ->
              :ok = insert(tb, [@sha])
              send(parent, :inserted)
              receive do: (:release -> :ok)
              if unquote(outcome) == :rollback, do: Repo.rollback(:rolled_back), else: :ok
            end)
          end)
        end)

      assert_receive :inserted, 5_000

      second =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn -> Repo.transaction(fn -> insert(tb, [@sha]) end) end)
        end)

      wait_for_lock_waiter()
      send(first.pid, :release)

      case unquote(outcome) do
        :commit -> assert {:ok, :ok} = Task.await(first)
        :rollback -> assert {:error, :rolled_back} = Task.await(first)
      end

      assert {:ok, :ok} = Task.await(second)
      assert Sandbox.unboxed_run(Repo, fn -> shas(tb) end) == [@sha]
    end
  end

  defp insert(tb, shas), do: ArtifactMembership.insert_new(:toolchain_build_id, tb.id, shas)

  defp xmin(tb, sha) do
    %{rows: [[xmin]]} =
      Repo.query!(
        "SELECT xmin::text FROM catalog_artifact_memberships WHERE toolchain_build_id = $1 AND sha256 = $2",
        [Ecto.UUID.dump!(tb.id), sha]
      )

    xmin
  end

  defp shas(tb) do
    id = Ecto.UUID.dump!(tb.id)

    Repo.all(
      from(m in "catalog_artifact_memberships",
        where: m.toolchain_build_id == ^id,
        order_by: m.sha256,
        select: m.sha256
      )
    )
  end

  defp wait_for_lock_waiter(tries \\ 100)
  defp wait_for_lock_waiter(0), do: flunk("no insert ever waited on the other's")

  defp wait_for_lock_waiter(tries) do
    waiting =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%catalog_artifact_memberships%'"
        )
      end)

    case waiting.rows do
      [[n]] when n > 0 ->
        :ok

      _ ->
        Process.sleep(20)
        wait_for_lock_waiter(tries - 1)
    end
  end
end
