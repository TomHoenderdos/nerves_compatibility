defmodule Portal.Catalog.IngestionPackageRowTest do
  use Portal.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Portal.Catalog.Ingestion
  alias Portal.Repo

  # Outside the sandbox: each task holds its own connection and its own
  # transaction, as concurrent ingests on the build nodes do. The package is
  # unique to this run, random as well because the rows are committed, and
  # removed afterwards.
  setup do
    name =
      "pkgrow_#{System.unique_integer([:positive])}_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in "catalog_packages", where: p.name == ^name))
      end)
    end)

    %{name: name}
  end

  # Every toolchain and pinned ingest of a package opens with this call, and
  # the backlog brings one package's versions together, so a row lock held
  # here for the length of a transaction made them all wait on one row
  # (production, 2026-11-27).
  test "an existing package is found without locking or rewriting its row", %{name: name} do
    {:ok, id} = Sandbox.unboxed_run(Repo, fn -> Ingestion.ensure_package_id(name) end)
    xmin = Sandbox.unboxed_run(Repo, fn -> xmin(name) end)
    parent = self()

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transaction(fn ->
            {:ok, ^id} = Ingestion.ensure_package_id(name)
            send(parent, :holding)
            receive do: (:release -> :ok)
          end)
        end)
      end)

    assert_receive :holding, 5_000

    # While the first transaction is still open: the second ingest's own
    # call, and the key-share lock a child row's foreign key check takes.
    assert {:ok, {:ok, ^id}} =
             Sandbox.unboxed_run(Repo, fn ->
               Repo.transaction(fn ->
                 Repo.query!("SET LOCAL lock_timeout = '500ms'")
                 found = Ingestion.ensure_package_id(name)

                 Repo.query!(
                   "SELECT 1 FROM catalog_packages WHERE name = $1 FOR KEY SHARE",
                   [name]
                 )

                 found
               end)
             end)

    send(holder.pid, :release)
    assert {:ok, :ok} = Task.await(holder)
    assert Sandbox.unboxed_run(Repo, fn -> xmin(name) end) == xmin
  end

  # Two ingests that both find no row: the second one's insert waits on the
  # first one's, does nothing once that one commits, and reads its row; when
  # that one rolls back instead, the second one's insert creates the row.
  for outcome <- [:commit, :rollback] do
    test "two ingests that find no package create one row (first one: #{outcome})",
         %{name: name} do
      parent = self()

      first =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Repo.transaction(fn ->
              {:ok, id} = Ingestion.ensure_package_id(name)
              send(parent, {:inserted, id})
              receive do: (:release -> :ok)
              if unquote(outcome) == :rollback, do: Repo.rollback(id), else: id
            end)
          end)
        end)

      assert_receive {:inserted, first_id}, 5_000

      second =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Repo.transaction(fn -> Ingestion.ensure_package_id(name) end)
          end)
        end)

      wait_for_lock_waiter()
      send(first.pid, :release)

      case unquote(outcome) do
        :commit ->
          assert {:ok, ^first_id} = Task.await(first)
          assert {:ok, {:ok, ^first_id}} = Task.await(second)

        :rollback ->
          assert {:error, ^first_id} = Task.await(first)
          assert {:ok, {:ok, second_id}} = Task.await(second)
          assert second_id != first_id
      end

      assert Sandbox.unboxed_run(Repo, fn ->
               Repo.aggregate(from(p in "catalog_packages", where: p.name == ^name), :count)
             end) == 1
    end
  end

  defp xmin(name) do
    %{rows: [[xmin]]} =
      Repo.query!("SELECT xmin::text FROM catalog_packages WHERE name = $1", [name])

    xmin
  end

  defp wait_for_lock_waiter(tries \\ 100)
  defp wait_for_lock_waiter(0), do: flunk("no ingest ever waited on the other's insert")

  defp wait_for_lock_waiter(tries) do
    waiting =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%catalog_packages%'"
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
