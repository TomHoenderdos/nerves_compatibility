defmodule Portal.Ops.PrecompiledBatchArchiveTest do
  # The archive checker accepts a run of real-shaped snapshots and reports a
  # sequence regression, an implausible jump, a bad signature, a signature by
  # an unexpected keyid, and a served root that is not committed.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.Keys

  @script Path.expand("../../../../ops/precompiled-batch-archive.exs", __DIR__)
  @t0 ~U[2027-01-01 00:00:00Z]

  # Loaded while this file compiles, so the calls below name a defined module.
  System.put_env("PRECOMPILED_BATCH_ARCHIVE_LIB", "1")
  Code.require_file(@script)
  System.delete_env("PRECOMPILED_BATCH_ARCHIVE_LIB")

  setup %{tmp_dir: dir} do
    k1 = Keys.generate()

    v1 =
      root_envelope(
        %{
          version: 1,
          expires: DateTime.add(@t0, 300, :day),
          root: [k1],
          batch: [k1],
          issued: false
        },
        [k1]
      )

    roots = Path.join(dir, "roots")
    File.mkdir_p!(roots)
    File.write!(Path.join(roots, "1.json"), v1)
    {:ok, committed} = PrecompiledBatchArchive.committed(roots, @t0)
    %{k1: k1, v1: v1, committed: committed, dir: dir}
  end

  defp batch(seq, at, signers, lifetime \\ 24 * 3600) do
    %{
      "version" => 1,
      "sequence" => seq,
      "issued" => DateTime.to_iso8601(at),
      "expires" => DateTime.to_iso8601(DateTime.add(at, lifetime)),
      "manifests" => %{}
    }
    |> JSON.encode!()
    |> envelope(signers)
  end

  defp snap(bytes, at, root), do: %{batch: bytes, root: root, now: at}

  test "a run of honest snapshots has no findings", %{k1: k1, v1: v1, committed: c} do
    assert [] = PrecompiledBatchArchive.findings(snap(batch(10, @t0, [k1]), @t0, v1), c, nil)
    t1 = DateTime.add(@t0, 900)

    assert [] =
             PrecompiledBatchArchive.findings(snap(batch(11, t1, [k1]), t1, v1), c, %{
               sequence: 10,
               at: @t0
             })

    t2 = DateTime.add(@t0, 3600)

    assert [] =
             PrecompiledBatchArchive.findings(snap(batch(14, t2, [k1]), t2, v1), c, %{
               sequence: 11,
               at: t1
             })
  end

  test "a sequence regression and an implausible jump are reported", %{
    k1: k1,
    v1: v1,
    committed: c
  } do
    t1 = DateTime.add(@t0, 900)

    assert [f] =
             PrecompiledBatchArchive.findings(snap(batch(9, t1, [k1]), t1, v1), c, %{
               sequence: 10,
               at: @t0
             })

    assert f =~ "sequence regression"

    assert [f] =
             PrecompiledBatchArchive.findings(snap(batch(1_000_000, t1, [k1]), t1, v1), c, %{
               sequence: 10,
               at: @t0
             })

    assert f =~ "jumped"
  end

  test "a bad signature, and a signature by a key the batch role does not name", %{
    k1: k1,
    v1: v1,
    committed: c
  } do
    stranger = Keys.generate()
    fs = PrecompiledBatchArchive.findings(snap(batch(10, @t0, [stranger]), @t0, v1), c, nil)
    assert Enum.any?(fs, &(&1 =~ "does not verify under root v1's batch role"))
    assert Enum.any?(fs, &(&1 =~ stranger.keyid))

    assert [f] =
             PrecompiledBatchArchive.findings(
               snap(batch(10, @t0, [k1, stranger]), @t0, v1),
               c,
               nil
             )

    assert f =~ "which root v1's batch role does not name"
  end

  test "a co-signer named as expected is not reported", %{k1: k1, v1: v1, committed: c} do
    extra = Keys.generate()
    bytes = batch(10, @t0, [k1, extra])
    assert [_] = PrecompiledBatchArchive.findings(snap(bytes, @t0, v1), c, nil)
    assert [] = PrecompiledBatchArchive.findings(snap(bytes, @t0, v1), c, nil, [extra.keyid])
  end

  test "a served root other than the newest committed one is reported", %{k1: k1, committed: c} do
    v2 =
      root_envelope(
        %{
          version: 2,
          expires: DateTime.add(@t0, 300, :day),
          issued: @t0,
          root: [k1],
          batch: [k1]
        },
        [k1]
      )

    assert [f] = PrecompiledBatchArchive.findings(snap(batch(10, @t0, [k1]), @t0, v2), c, nil)
    assert f =~ "newer than the newest committed root v1"
  end

  test "a batch living over 24 hours or issued in the future is reported", %{
    k1: k1,
    v1: v1,
    committed: c
  } do
    assert [f] =
             PrecompiledBatchArchive.findings(
               snap(batch(10, @t0, [k1], 30 * 86_400), @t0, v1),
               c,
               nil
             )

    assert f =~ "lives"
    ahead = DateTime.add(@t0, 3600)
    assert [f] = PrecompiledBatchArchive.findings(snap(batch(10, ahead, [k1]), @t0, v1), c, nil)
    assert f =~ "future"
  end

  test "the archive is append-only and remembers the last sequence", %{dir: dir} do
    archive = Path.join(dir, "archive")
    assert :ok = PrecompiledBatchArchive.store(archive, 10, "a")
    assert :ok = PrecompiledBatchArchive.store(archive, 10, "a")
    assert {:finding, f} = PrecompiledBatchArchive.store(archive, 10, "b")
    assert f =~ "other bytes"
    assert File.read!(Path.join(archive, "10.json")) == "a"
    PrecompiledBatchArchive.log(archive, @t0, 10, "a", [])
    PrecompiledBatchArchive.log(archive, DateTime.add(@t0, 900), 11, "b", ["x"])
    assert %{sequence: 11, at: at} = PrecompiledBatchArchive.last_state(archive)
    assert DateTime.compare(at, DateTime.add(@t0, 900)) == :eq
    assert PrecompiledBatchArchive.last_state(Path.join(dir, "empty")) == nil
  end
end
