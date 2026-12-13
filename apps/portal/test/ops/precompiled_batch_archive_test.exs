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
    %{k1: k1, v1: v1, committed: committed, dir: dir, now: @t0}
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

  defmodule Origin do
    @moduledoc false
    # Serves whatever path => body (or {status, body}) the agent holds, records each
    # request path, and for a package request the archive log's line count at that moment.
    @behaviour Plug
    def init(agent), do: agent

    def call(conn, agent) do
      path = conn.request_path
      Agent.update(agent, &Map.update!(&1, :requests, fn r -> r ++ [path] end))
      log = Agent.get(agent, &Map.get(&1, :log))

      if log && String.starts_with?(path, "/api/packages/") do
        lines = with {:ok, t} <- File.read(log), do: length(String.split(t, "\n", trim: true))
        Agent.update(agent, &Map.update(&1, :log_at, [lines], fn l -> l ++ [lines] end))
      end

      case Agent.get(agent, &Map.get(&1.paths, path)) do
        nil -> Plug.Conn.send_resp(conn, 404, "")
        {:slow, ms, body} -> Process.sleep(ms) && Plug.Conn.send_resp(conn, 200, body)
        {status, body} -> Plug.Conn.send_resp(conn, status, body)
        body -> Plug.Conn.send_resp(conn, 200, body)
      end
    end
  end

  @sha_a String.duplicate("a", 64)
  @sha_b String.duplicate("b", 64)

  defp batch_payload(seq, at, manifests) do
    JSON.encode!(%{
      "version" => 1,
      "sequence" => seq,
      "issued" => DateTime.to_iso8601(at),
      "expires" => DateTime.to_iso8601(DateTime.add(at, 24 * 3600)),
      "manifests" => manifests
    })
  end

  defp list_spec(c, keys, version, opts \\ []) do
    %{
      version: version,
      issued: Keyword.get(opts, :issued, DateTime.add(c.now, -60)),
      expires: Keyword.get(opts, :expires, DateTime.add(c.now, 30, :day)),
      keys: keys
    }
  end

  # A committed tiered chain (root keys ra, rb at 2, intermediate i1), a list
  # by i1 naming s1 active and old revoked, and batches over it.
  defp tiered_fixture!(c, opts \\ []) do
    [ra, rb] = [key(), key()]
    [i1, s1, old, extra] = [p256_key(), p256_key(), p256_key(), p256_key()]

    root =
      tiered_root_envelope(
        %{
          version: 1,
          issued: DateTime.add(c.now, -60),
          expires: DateTime.add(c.now, 300, :day),
          root: [ra, rb],
          root_threshold: 2,
          intermediate: [i1],
          min: Keyword.get(opts, :min, 1)
        },
        [ra, rb]
      )

    roots = Path.join(c.dir, "tiered-roots")
    File.mkdir_p!(roots)
    File.write!(Path.join(roots, "1.json"), root)
    {:ok, committed} = PrecompiledBatchArchive.committed(roots, c.now)
    keys = [{s1, "active"}, {old, "revoked"}]
    payload = batch_payload(10, c.now, %{})

    %{
      ra: ra,
      i1: i1,
      s1: s1,
      old: old,
      extra: extra,
      root: root,
      roots: roots,
      committed: committed,
      list: list_envelope(list_spec(c, keys, 2), [i1]),
      list_extra: list_envelope(list_spec(c, [{extra, "active"} | keys], 2), [i1]),
      batch: payload |> sign_kind([s1], :batch) |> JSON.encode!(),
      batch_unprefixed: payload |> sign_kind([s1], :none) |> JSON.encode!(),
      batch_revoked: payload |> sign_kind([old], :batch) |> JSON.encode!(),
      payload: payload,
      expected: [s1.keyid]
    }
  end

  defp tiered(c, fx, overrides) do
    snap = Map.merge(%{batch: fx.batch, root: nil, list: fx.list, now: c.now}, Map.new(overrides))
    PrecompiledBatchArchive.findings(snap, fx.committed, nil, [], fx.expected)
  end

  describe "tiered chain" do
    test "clean: list verifies, its active keys equal the expected set, the batch is signed by one",
         c do
      %{committed: committed, list: list, batch: batch, expected: expected} = tiered_fixture!(c)

      assert PrecompiledBatchArchive.findings(
               %{batch: batch, root: nil, list: list, now: c.now},
               committed,
               nil,
               [],
               expected
             ) == []
    end

    test "an extra active key in the list is reported", c do
      %{committed: committed, list_extra: list, batch: batch, expected: expected} =
        tiered_fixture!(c)

      assert [f] =
               PrecompiledBatchArchive.findings(
                 %{batch: batch, root: nil, list: list, now: c.now},
                 committed,
                 nil,
                 [],
                 expected
               )

      assert f =~ "signing key list active keys differ from signing-keys.expected: +"
    end

    test "a batch signed by a revoked key, or unprefixed, is reported", c do
      %{committed: committed, list: list, batch_unprefixed: b, expected: expected} =
        tiered_fixture!(c)

      assert Enum.any?(
               PrecompiledBatchArchive.findings(
                 %{batch: b, root: nil, list: list, now: c.now},
                 committed,
                 nil,
                 [],
                 expected
               ),
               &(&1 =~ "batch not signed by an active key")
             )
    end

    test "the heuristic warns when a sha changes and the run id does not", _c do
      before = %{"jason" => {"aa", 7}}
      now = %{"jason" => {"bb", 7}, "telemetry" => {"cc", 9}}

      assert [
               "warning: jason manifest changed but its newest run id did not (same origin; suspicion only)"
             ] =
               PrecompiledBatchArchive.run_id_warnings(before, now)

      assert PrecompiledBatchArchive.run_id_warnings(before, %{"jason" => {"bb", 8}}) == []
    end

    test "the diff names the added and the missing keyids", c do
      fx = tiered_fixture!(c)

      assert [f] = tiered(c, fx, list: fx.list_extra)

      assert f ==
               "signing key list active keys differ from signing-keys.expected: +#{fx.extra.keyid} -"

      fx = %{fx | expected: [fx.s1.keyid, fx.extra.keyid]}
      assert [f] = tiered(c, fx, [])

      assert f ==
               "signing key list active keys differ from signing-keys.expected: + -#{fx.extra.keyid}"

      # A revoked key the expected set still names is missing from the active keys.
      fx = %{fx | expected: [fx.s1.keyid, fx.old.keyid]}
      assert [f] = tiered(c, fx, [])
      assert f =~ "-#{fx.old.keyid}"
    end

    test "an active entry of a type no client knows still counts as active", c do
      fx = tiered_fixture!(c)
      odd = String.duplicate("c", 64)

      spec =
        list_spec(c, [{fx.s1, "active"}], 2)
        |> Map.put(:extra, %{
          "keys" => %{
            fx.s1.keyid => fx.s1 |> entry() |> Map.put("status", "active"),
            odd => %{"type" => "ml-dsa-65", "public" => "AAAA", "status" => "active"}
          }
        })

      assert [f] = tiered(c, fx, list: list_envelope(spec, [fx.i1]))
      assert f == "signing key list active keys differ from signing-keys.expected: +#{odd} -"
    end

    test "with no expected set every list is reported", c do
      fx = tiered_fixture!(c)
      assert [f] = tiered(c, %{fx | expected: nil}, [])
      assert f =~ "signing-keys.expected"
    end

    test "a batch by a revoked key is reported, and so is a revoked co-signer", c do
      fx = tiered_fixture!(c)
      fs = tiered(c, fx, batch: fx.batch_revoked)
      assert Enum.any?(fs, &(&1 =~ "batch not signed by an active key of the served list"))
      assert Enum.any?(fs, &(&1 =~ fx.old.keyid))

      both = fx.payload |> sign_kind([fx.s1, fx.old], :batch) |> JSON.encode!()
      assert [f] = tiered(c, fx, batch: both)
      assert f =~ "batch signed also by keyid #{fx.old.keyid}"
    end

    test "a batch by a key the list does not name, or the root names, is reported", c do
      fx = tiered_fixture!(c)
      stranger = fx.payload |> sign_kind([fx.extra], :batch) |> JSON.encode!()

      assert Enum.any?(
               tiered(c, fx, batch: stranger),
               &(&1 =~ "batch not signed by an active key")
             )

      # The intermediate key listed active is never a signing key: the root names it.
      list = list_envelope(list_spec(c, [{fx.s1, "active"}, {fx.i1, "active"}], 2), [fx.i1])
      by_i1 = fx.payload |> sign_kind([fx.i1], :batch) |> JSON.encode!()
      fs = tiered(c, %{fx | expected: [fx.s1.keyid, fx.i1.keyid]}, list: list, batch: by_i1)
      assert Enum.any?(fs, &(&1 =~ "batch not signed by an active key"))
    end

    test "a legacy co-signer flag never excuses a key in the tiered era", c do
      fx = tiered_fixture!(c)
      both = fx.payload |> sign_kind([fx.s1, fx.extra], :batch) |> JSON.encode!()
      snap = %{batch: both, root: nil, list: fx.list, now: c.now}

      assert [f] =
               PrecompiledBatchArchive.findings(
                 snap,
                 fx.committed,
                 nil,
                 [fx.extra.keyid],
                 fx.expected
               )

      assert f =~ "batch signed also by keyid #{fx.extra.keyid}"
    end

    test "a batch over the signature cap or not an envelope is reported", c do
      fx = tiered_fixture!(c)
      many = fx.payload |> sign_kind(List.duplicate(fx.s1, 17), :batch) |> JSON.encode!()
      assert Enum.any?(tiered(c, fx, batch: many), &(&1 =~ "batch not signed by an active key"))
      assert Enum.any?(tiered(c, fx, batch: "[1]"), &(&1 =~ "batch.json is not an envelope"))
    end

    test "a batch over 8 MiB is reported", c do
      fx = tiered_fixture!(c)

      big =
        batch_payload(10, c.now, %{"jason" => @sha_a})
        |> String.replace_suffix("}", ",\"pad\":\"#{String.duplicate("x", 8 * 1_048_576)}\"}")

      bytes = big |> sign_kind([fx.s1], :batch) |> JSON.encode!()
      assert Enum.any?(tiered(c, fx, batch: bytes), &(&1 =~ "8 MiB"))
    end

    test "a list the committed intermediate key did not sign does not verify", c do
      fx = tiered_fixture!(c)
      keys = [{fx.s1, "active"}]
      prefix = "signing key list does not verify under the committed root"

      for list <- [
            list_envelope(list_spec(c, keys, 2), [fx.extra]),
            list_spec(c, keys, 2)
            |> list_payload()
            |> sign_kind([fx.i1], :none)
            |> JSON.encode!(),
            list_spec(c, keys, 2)
            |> list_payload()
            |> sign_kind([fx.i1], :batch)
            |> JSON.encode!(),
            list_spec(c, keys, 2)
            |> list_payload()
            |> sign_kind([fx.ra], :signing_keys)
            |> JSON.encode!(),
            list_envelope(list_spec(c, keys, 2), List.duplicate(fx.i1, 17)),
            "not json",
            nil
          ] do
        fs = tiered(c, fx, list: list)
        assert Enum.any?(fs, &String.starts_with?(&1, prefix)), inspect(fs)
        # Its keys count for nothing: the batch has no active key to verify under.
        assert Enum.any?(fs, &(&1 =~ "batch not signed by an active key")), inspect(fs)
      end
    end

    test "a list the client would refuse is reported", c do
      fx = tiered_fixture!(c, min: 5)
      keys = [{fx.s1, "active"}]
      at = fn spec -> tiered(c, fx, list: list_envelope(spec, [fx.i1])) end

      assert Enum.any?(
               at.(list_spec(c, keys, 4)),
               &(&1 =~ "below the committed root's min_signing_keys_version 5")
             )

      assert [] = at.(list_spec(c, keys, 5))

      assert Enum.any?(
               at.(list_spec(c, keys, 6, issued: DateTime.add(c.now, 301))),
               &(&1 =~ "issued in the future")
             )

      assert [] = at.(list_spec(c, keys, 6, issued: DateTime.add(c.now, 300)))

      assert Enum.any?(at.(list_spec(c, keys, 6, expires: c.now)), &(&1 =~ "expired"))

      far = DateTime.add(c.now, 35 * 86_400 + 1)
      assert Enum.any?(at.(list_spec(c, keys, 6, expires: far)), &(&1 =~ "too far ahead"))

      # Past now + 35 days, though within 35 days of an issued instant inside the skew.
      ahead = [issued: DateTime.add(c.now, 200), expires: DateTime.add(c.now, 35 * 86_400 + 100)]
      assert Enum.any?(at.(list_spec(c, keys, 6, ahead)), &(&1 =~ "too far ahead"))
      edge = [issued: c.now, expires: DateTime.add(c.now, 35 * 86_400)]
      assert [] = at.(list_spec(c, keys, 6, edge))

      long = [issued: DateTime.add(c.now, -10, :day), expires: DateTime.add(c.now, 26, :day)]
      assert Enum.any?(at.(list_spec(c, keys, 6, long)), &(&1 =~ "too far ahead"))

      many = for _ <- 1..32, do: {p256_key(), "revoked"}
      assert Enum.any?(at.(list_spec(c, keys ++ many, 6)), &(&1 =~ "does not verify"))

      # A known key type whose key does not give its keyid refuses the whole list.
      bad = %{fx.extra | keyid: fx.old.keyid}
      assert Enum.any?(at.(list_spec(c, [{bad, "active"} | keys], 6)), &(&1 =~ "does not verify"))
    end

    test "an oversize list does not verify", c do
      fx = tiered_fixture!(c)

      big =
        list_spec(c, [{fx.s1, "active"}], 2)
        |> Map.put(:extra, %{"pad" => String.duplicate("x", 65_536)})

      fs = tiered(c, fx, list: list_envelope(big, [fx.i1]))
      assert Enum.any?(fs, &(&1 =~ "signing key list does not verify under the committed root"))
    end

    test "batch manifest names and shas outside the client's shape are reported, not echoed", c do
      fx = tiered_fixture!(c)

      for {name, sha} <- [
            {"../etc", @sha_a},
            {"Jason", @sha_a},
            {"jason\n2027 seq=1 x", @sha_a},
            {"jason", "AA"}
          ] do
        b =
          batch_payload(10, c.now, %{"ok" => @sha_b, name => sha})
          |> sign_kind([fx.s1], :batch)
          |> JSON.encode!()

        assert [f] = tiered(c, fx, batch: b)
        assert f =~ "batch manifests carry 1 entry with a malformed package name or sha"
        refute f =~ "etc"
        refute f =~ "\n"
      end
    end

    test "a committed root with both an intermediate and a batch role is refused", c do
      [ra, i1, b1] = [key(), p256_key(), key()]

      payload =
        %{
          version: 1,
          issued: DateTime.add(c.now, -60),
          expires: DateTime.add(c.now, 300, :day),
          root: [ra],
          intermediate: [i1],
          min: 1
        }
        |> tiered_root_payload()
        |> JSON.decode!()
        |> put_in(["roles", "batch"], %{"keyids" => [b1.keyid], "threshold" => 1})
        |> put_in(["keys", b1.keyid], entry(b1))
        |> JSON.encode!()

      roots = Path.join(c.dir, "both-roots")
      File.mkdir_p!(roots)
      File.write!(Path.join(roots, "1.json"), payload |> sign_kind([ra], :root) |> JSON.encode!())
      assert {:error, why} = PrecompiledBatchArchive.committed(roots, c.now)
      assert why =~ "both a batch and an intermediate role"
    end

    test "findings never carry a line break from fetched bytes", c do
      fx = tiered_fixture!(c)
      %{"signatures" => sigs} = env = JSON.decode!(fx.batch)

      forged = %{
        env
        | "signatures" =>
            sigs ++ [%{"keyid" => "x\n2027-01-01T00:00:00Z seq=99999 clean", "sig" => "AA"}]
      }

      fs = tiered(c, fx, batch: JSON.encode!(forged))
      assert [f] = fs
      assert f =~ "batch signed also by keyid"
      refute f =~ "\n"
      refute f =~ "seq=99999"
    end
  end

  describe "bounds" do
    test "a list version above what the portal stores does not verify", c do
      fx = tiered_fixture!(c)
      spec = list_spec(c, [{fx.s1, "active"}], 9_223_372_036_854_775_808)
      fs = tiered(c, fx, list: list_envelope(spec, [fx.i1]))

      assert Enum.any?(
               fs,
               &(&1 =~ "does not verify under the committed root v1: its version is too large")
             )
    end

    test "a batch with many entries gets a bounded number of findings", c do
      fx = tiered_fixture!(c)
      %{"signatures" => sigs} = env = JSON.decode!(fx.batch)
      junk = for n <- 1..1000, do: %{"keyid" => "k#{n}", "sig" => "AA"}
      fs = tiered(c, fx, batch: JSON.encode!(%{env | "signatures" => sigs ++ junk}))
      assert length(fs) <= 18

      %{"signatures" => sigs} = env = batch(10, @t0, [c.k1]) |> JSON.decode!()
      bytes = JSON.encode!(%{env | "signatures" => sigs ++ junk})
      fs = PrecompiledBatchArchive.findings(snap(bytes, @t0, c.v1), c.committed, nil)
      assert length(fs) in 1..18
    end

    test "a log line stays one line", %{dir: dir} do
      archive = Path.join(dir, "archive")

      PrecompiledBatchArchive.log(
        archive,
        @t0,
        10,
        "a",
        ["x\n2027-01-01T00:00:00Z seq=99999 clean"],
        ["w\r\n"]
      )

      assert [line] =
               archive |> Path.join("log") |> File.read!() |> String.split("\n", trim: true)

      assert line =~ "seq=10 "
      assert %{sequence: 10} = PrecompiledBatchArchive.last_state(archive)
    end
  end

  describe "fix round 1" do
    test "a legacy batch padded past 16 entries is reported, whoever signs entry 18", c do
      stranger = key()
      %{"signatures" => [good]} = env = batch(10, @t0, [c.k1]) |> JSON.decode!()
      %{"signatures" => [hidden]} = batch(10, @t0, [stranger]) |> JSON.decode!()
      junk = for n <- 1..15, do: %{"keyid" => "k#{n}", "sig" => "AA"}
      bytes = JSON.encode!(%{env | "signatures" => [good | junk] ++ [hidden]})
      fs = PrecompiledBatchArchive.findings(snap(bytes, @t0, c.v1), c.committed, nil)
      assert Enum.any?(fs, &(&1 =~ "batch.json carries 17 signature entries, more than 16"))

      sixteen = JSON.encode!(%{env | "signatures" => [good | Enum.take(junk, 15)]})

      refute Enum.any?(
               PrecompiledBatchArchive.findings(snap(sixteen, @t0, c.v1), c.committed, nil),
               &(&1 =~ "more than 16")
             )
    end

    test "the intermediate key co-signing a batch is reported even when named as expected", c do
      fx = tiered_fixture!(c)
      both = fx.payload |> sign_kind([fx.s1, fx.i1], :batch) |> JSON.encode!()
      snap = %{batch: both, root: nil, list: fx.list, now: c.now}

      assert [f] =
               PrecompiledBatchArchive.findings(
                 snap,
                 fx.committed,
                 nil,
                 [fx.i1.keyid],
                 fx.expected
               )

      assert f =~ "batch signed also by keyid #{fx.i1.keyid}"
    end

    test "a kept list version jumping more than 2 is reported", %{dir: dir} do
      archive = Path.join(dir, "archive")
      assert [] = PrecompiledBatchArchive.store_list(archive, 2, "v2")
      assert [] = PrecompiledBatchArchive.store_list(archive, 3, "v3")
      assert [] = PrecompiledBatchArchive.store_list(archive, 5, "v5")
      assert [f] = PrecompiledBatchArchive.store_list(archive, 8, "v8")
      assert f =~ "signing key list version jumped from 5 to 8"
      assert f =~ "recovery"
      assert [f] = PrecompiledBatchArchive.store_list(archive, 1_000_000_000, "big")
      assert f =~ "jumped from 8 to 1000000000"
      # Kept: the same list served again is not a new jump.
      assert [] = PrecompiledBatchArchive.store_list(archive, 1_000_000_000, "big")
    end

    test "the heuristic keeps the old entry until a lookup succeeds, and stops at its deadline",
         %{dir: dir} do
      archive = Path.join(dir, "archive")

      :ok =
        PrecompiledBatchArchive.save_runs(archive, %{
          "jason" => {@sha_a, "r7"},
          "plug" => {@sha_a, nil}
        })

      past = System.monotonic_time(:millisecond) - 1
      manifests = %{"jason" => @sha_b, "plug" => @sha_b, "new" => @sha_a}

      assert [] =
               PrecompiledBatchArchive.heuristic(manifests, archive, "http://127.0.0.1:9", past)

      assert PrecompiledBatchArchive.load_runs(archive) ==
               %{"jason" => {@sha_a, "r7"}, "plug" => {@sha_b, nil}, "new" => {@sha_a, nil}}
    end
  end

  describe "expected keys and stored state" do
    test "the expected file: one keyid per line, # comments", %{dir: dir} do
      path = Path.join(dir, "signing-keys.expected")
      a = String.duplicate("a", 64)
      b = String.duplicate("b", 64)
      File.write!(path, "# the active signing keys\n#{a}\n\n#{b}  # the second\n")
      assert {:ok, [^a, ^b]} = PrecompiledBatchArchive.expected_keys(path)

      for bad <- ["#{a}x\n", "AA\n", "#{String.upcase(a)}\n", "#{a} #{b}\n"] do
        File.write!(path, bad)
        assert {:error, _} = PrecompiledBatchArchive.expected_keys(path)
      end

      assert {:error, _} = PrecompiledBatchArchive.expected_keys(Path.join(dir, "absent"))
    end

    test "runs.json round-trips and a damaged one reads as empty", %{dir: dir} do
      archive = Path.join(dir, "archive")
      state = %{"jason" => {@sha_a, "r7"}, "telemetry" => {@sha_b, nil}}
      :ok = PrecompiledBatchArchive.save_runs(archive, state)
      assert PrecompiledBatchArchive.load_runs(archive) == state

      File.write!(
        Path.join(archive, "runs.json"),
        ~s({"../x": ["#{@sha_a}", 1], "ok": ["zz", 1], "jason": ["#{@sha_a}", {"a": 1}]})
      )

      assert PrecompiledBatchArchive.load_runs(archive) == %{"jason" => {@sha_a, nil}}
      File.write!(Path.join(archive, "runs.json"), "not json")
      assert PrecompiledBatchArchive.load_runs(archive) == %{}
      assert PrecompiledBatchArchive.load_runs(Path.join(dir, "none")) == %{}
    end

    test "attempt times round-trip, and a damaged one reads as never tried", %{dir: dir} do
      archive = Path.join(dir, "archive")

      :ok =
        PrecompiledBatchArchive.save_runs(archive, %{"jason" => {@sha_a, "r7"}}, %{
          "jason" => 1_800_000_000
        })

      assert PrecompiledBatchArchive.load_tried(archive) == %{"jason" => 1_800_000_000}
      assert PrecompiledBatchArchive.load_runs(archive) == %{"jason" => {@sha_a, "r7"}}

      for bad <- [-1, 9_007_199_254_740_992, "1", 1.5] do
        File.write!(
          Path.join(archive, "runs.json"),
          JSON.encode!(%{"jason" => [@sha_a, "r7", bad]})
        )

        assert PrecompiledBatchArchive.load_tried(archive) == %{}
        assert PrecompiledBatchArchive.load_runs(archive) == %{"jason" => {@sha_a, "r7"}}
      end

      File.write!(Path.join(archive, "runs.json"), JSON.encode!(%{"../x" => [@sha_a, "r7", 5]}))
      assert PrecompiledBatchArchive.load_tried(archive) == %{}

      File.write!(
        Path.join(archive, "runs.json"),
        JSON.encode!(%{"jason" => [@sha_a, "r7", 5, 6]})
      )

      assert PrecompiledBatchArchive.load_runs(archive) == %{}
    end

    test "the heuristic: no warning for a new package or an unknown run id", _c do
      assert PrecompiledBatchArchive.run_id_warnings(%{}, %{"jason" => {"bb", 7}}) == []

      assert PrecompiledBatchArchive.run_id_warnings(%{"jason" => {"aa", nil}}, %{
               "jason" => {"bb", nil}
             }) == []

      assert PrecompiledBatchArchive.run_id_warnings(%{"jason" => {"aa", 7}}, %{
               "jason" => {"aa", 7}
             }) == []
    end

    test "the newest run id of a package document", _c do
      doc = fn systems ->
        JSON.encode!(%{"schema" => 2, "packages" => %{"jason" => %{"systems" => systems}}})
      end

      assert PrecompiledBatchArchive.run_id_of(
               doc.(%{"a" => %{"run_id" => "r7"}, "b" => %{"run_id" => "r7"}}),
               "jason"
             ) == "r7"

      assert PrecompiledBatchArchive.run_id_of(
               doc.(%{"a" => %{"run_id" => "r7"}, "b" => %{"run_id" => "r8"}}),
               "jason"
             ) == nil

      assert PrecompiledBatchArchive.run_id_of(doc.(%{}), "jason") == nil

      assert PrecompiledBatchArchive.run_id_of(
               doc.(%{"a" => %{"run_id" => %{"x" => 1}}}),
               "jason"
             ) == nil

      assert PrecompiledBatchArchive.run_id_of(
               doc.(%{"a" => %{"run_id" => String.duplicate("r", 300)}}),
               "jason"
             ) == nil

      assert PrecompiledBatchArchive.run_id_of("[]", "jason") == nil
    end
  end

  describe "fetch" do
    setup c do
      {:ok, agent} = Agent.start_link(fn -> %{paths: %{}, requests: []} end)

      pid =
        start_supervised!(
          {Bandit,
           plug: {Origin, agent}, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      %{
        agent: agent,
        base: "http://127.0.0.1:#{port}",
        now: now,
        archive: Path.join(c.dir, "archive")
      }
    end

    defp serve(c, paths), do: Agent.update(c.agent, &%{&1 | paths: Map.merge(&1.paths, paths)})
    defp requests(c), do: Agent.get(c.agent, & &1.requests)

    defp run_fetch(c, fx) do
      args = [
        "fetch",
        "--source",
        c.base <> "/p",
        "--roots-dir",
        fx.roots,
        "--archive",
        c.archive,
        "--packages-api",
        c.base <> "/api/packages"
      ]

      err =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          out =
            ExUnit.CaptureIO.capture_io(fn ->
              send(self(), {:code, PrecompiledBatchArchive.main(args)})
            end)

          send(self(), {:out, out})
        end)

      assert_received {:code, code}
      assert_received {:out, out}
      {code, out, err}
    end

    defp package_doc(run_id),
      do:
        JSON.encode!(%{
          "schema" => 2,
          "packages" => %{"jason" => %{"systems" => %{"rpi4" => %{"run_id" => run_id}}}}
        })

    defp signed_batch(fx, seq, now, manifests),
      do: batch_payload(seq, now, manifests) |> sign_kind([fx.s1], :batch) |> JSON.encode!()

    test "a tiered origin: the list is checked, archived, and the heuristic warns", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/batch.json" => signed_batch(fx, 10, c.now, %{"jason" => @sha_a}),
        "/p/keys/signing.json" => fx.list,
        "/api/packages/jason" => package_doc("r7")
      })

      assert {0, "clean\n", ""} = run_fetch(c, fx)
      assert File.read!(Path.join([c.archive, "lists", "2.json"])) == fx.list
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, "r7"}}
      assert "/api/packages/jason" in requests(c)

      serve(c, %{"/p/batch.json" => signed_batch(fx, 11, c.now, %{"jason" => @sha_b})})
      assert {0, "clean\n", err} = run_fetch(c, fx)

      assert err =~
               "warning: jason manifest changed but its newest run id did not (same origin; suspicion only)"

      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_b, "r7"}}

      serve(c, %{
        "/p/batch.json" => signed_batch(fx, 12, c.now, %{"jason" => @sha_a}),
        "/api/packages/jason" => package_doc("r8")
      })

      assert {0, "clean\n", ""} = run_fetch(c, fx)
      assert Enum.count(requests(c), &(&1 == "/api/packages/jason")) == 3

      # An unchanged sha with a known run id is not fetched again.
      serve(c, %{"/p/batch.json" => signed_batch(fx, 13, c.now, %{"jason" => @sha_a})})
      assert {0, "clean\n", ""} = run_fetch(c, fx)
      assert Enum.count(requests(c), &(&1 == "/api/packages/jason")) == 3
    end

    test "a list with other bytes under an archived version, an older one, a missing or oversize one",
         c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/batch.json" => signed_batch(fx, 10, c.now, %{}),
        "/p/keys/signing.json" => fx.list
      })

      assert {0, _, _} = run_fetch(c, fx)

      other =
        list_envelope(
          list_spec(c, [{fx.s1, "active"}, {fx.old, "revoked"}], 2,
            issued: DateTime.add(c.now, -120)
          ),
          [fx.i1]
        )

      serve(c, %{"/p/keys/signing.json" => other})
      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "signing key list version 2 was served before with other bytes"

      older = list_envelope(list_spec(c, [{fx.s1, "active"}, {fx.old, "revoked"}], 1), [fx.i1])
      serve(c, %{"/p/keys/signing.json" => older})
      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "signing key list version 1 is older than version 2 archived before"

      Agent.update(c.agent, &%{&1 | paths: Map.delete(&1.paths, "/p/keys/signing.json")})
      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "signing key list does not verify under the committed root"
      assert err =~ "404"

      serve(c, %{"/p/keys/signing.json" => String.duplicate(" ", 65_537)})
      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "signing key list does not verify under the committed root"
    end

    test "an oversize body stops the fetch", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")

      serve(c, %{
        "/p/root.json" => String.duplicate(" ", 1_048_577),
        "/p/batch.json" => fx.batch,
        "/p/keys/signing.json" => fx.list
      })

      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "cannot check"
      assert err =~ "larger than 1048576 bytes"
    end

    test "at most 100 package GETs a run, changed packages first", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")
      :ok = PrecompiledBatchArchive.save_runs(c.archive, %{"zz" => {@sha_a, "r1"}})
      fresh = for n <- 100..200, into: %{}, do: {"p#{n}", @sha_a}

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/keys/signing.json" => fx.list,
        "/p/batch.json" => signed_batch(fx, 10, c.now, Map.put(fresh, "zz", @sha_b))
      })

      assert {0, _, _} = run_fetch(c, fx)
      gets = Enum.filter(requests(c), &String.starts_with?(&1, "/api/packages/"))
      assert length(gets) == 100
      assert "/api/packages/zz" in gets
    end

    test "no expected file under a tiered root: cannot check", c do
      fx = tiered_fixture!(c)

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/batch.json" => fx.batch,
        "/p/keys/signing.json" => fx.list
      })

      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "cannot check"
      assert err =~ "signing-keys.expected"
    end

    test "a failed package lookup keeps the baseline for the next run", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")
      :ok = PrecompiledBatchArchive.save_runs(c.archive, %{"jason" => {@sha_a, "r7"}})

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/keys/signing.json" => fx.list,
        "/p/batch.json" => signed_batch(fx, 10, c.now, %{"jason" => @sha_b})
      })

      assert {0, _, ""} = run_fetch(c, fx)
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, "r7"}}

      serve(c, %{"/api/packages/jason" => package_doc("r7")})
      assert {0, _, err} = run_fetch(c, fx)
      assert err =~ "warning: jason manifest changed"
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_b, "r7"}}
    end

    test "findings are logged and printed before any package lookup", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.extra.keyid}\n")
      :ok = PrecompiledBatchArchive.save_runs(c.archive, %{"jason" => {@sha_a, "r7"}})
      Agent.update(c.agent, &Map.put(&1, :log, Path.join(c.archive, "log")))

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/keys/signing.json" => fx.list,
        "/p/batch.json" => signed_batch(fx, 10, c.now, %{"jason" => @sha_b}),
        "/api/packages/jason" => package_doc("r7")
      })

      assert {1, _, err} = run_fetch(c, fx)
      assert Agent.get(c.agent, & &1.log_at) == [1]
      {finding, _} = :binary.match(err, "FINDING: signing key list active keys differ")
      {warning, _} = :binary.match(err, "warning: jason manifest changed")
      assert finding < warning

      assert [first, second] =
               c.archive |> Path.join("log") |> File.read!() |> String.split("\n", trim: true)

      assert first =~ "FINDINGS signing key list active keys differ"
      assert second =~ "seq=10 "
      assert second =~ "warning: jason manifest changed"
      assert %{sequence: 10} = PrecompiledBatchArchive.last_state(c.archive)
    end

    test "no package request starts after the heuristic's deadline", c do
      :ok = PrecompiledBatchArchive.save_runs(c.archive, %{"jason" => {@sha_a, "r7"}})
      serve(c, %{"/api/packages/jason" => package_doc("r7")})
      past = System.monotonic_time(:millisecond) - 1

      assert [] =
               PrecompiledBatchArchive.heuristic(
                 %{"jason" => @sha_b},
                 c.archive,
                 c.base <> "/api/packages",
                 past
               )

      assert requests(c) == []
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, "r7"}}
    end

    test "a slow package answer stops at the heuristic's deadline", c do
      :ok = PrecompiledBatchArchive.save_runs(c.archive, %{"jason" => {@sha_a, "r7"}})
      serve(c, %{"/api/packages/jason" => {:slow, 3_000, package_doc("r8")}})
      deadline = System.monotonic_time(:millisecond) + 300
      t0 = System.monotonic_time(:millisecond)

      assert [] =
               PrecompiledBatchArchive.heuristic(
                 %{"jason" => @sha_b},
                 c.archive,
                 c.base <> "/api/packages",
                 deadline
               )

      assert System.monotonic_time(:millisecond) - t0 < 2_000
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, "r7"}}
    end

    test "a stalled lookup goes to the back of the queue: a later changed package is reached",
         c do
      :ok =
        PrecompiledBatchArchive.save_runs(c.archive, %{
          "aaa" => {@sha_a, "r1"},
          "zzz" => {@sha_a, "r9"}
        })

      serve(c, %{
        "/api/packages/aaa" => {:slow, 1_500, package_doc("r2")},
        "/api/packages/zzz" =>
          JSON.encode!(%{
            "packages" => %{"zzz" => %{"systems" => %{"rpi4" => %{"run_id" => "r9"}}}}
          })
      })

      manifests = %{"aaa" => @sha_b, "zzz" => @sha_b}
      api = c.base <> "/api/packages"
      soon = fn -> System.monotonic_time(:millisecond) + 300 end

      assert [] = PrecompiledBatchArchive.heuristic(manifests, c.archive, api, soon.())
      refute "/api/packages/zzz" in requests(c)

      assert ["warning: zzz manifest changed" <> _] =
               PrecompiledBatchArchive.heuristic(manifests, c.archive, api, soon.())

      assert PrecompiledBatchArchive.load_runs(c.archive) == %{
               "aaa" => {@sha_a, "r1"},
               "zzz" => {@sha_b, "r9"}
             }
    end

    test "failing lookups without a run id neither stick nor starve a changed package", c do
      fails = for n <- 100..199, into: %{}, do: {"f#{n}", {@sha_a, nil}}
      :ok = PrecompiledBatchArchive.save_runs(c.archive, Map.put(fails, "zz", {@sha_a, "r1"}))

      serve(c, %{
        "/api/packages/zz" =>
          JSON.encode!(%{"packages" => %{"zz" => %{"systems" => %{"a" => %{"run_id" => "r1"}}}}})
      })

      manifests = for {n, _} <- fails, into: %{"zz" => @sha_b}, do: {n, @sha_b}
      api = c.base <> "/api/packages"
      later = fn -> System.monotonic_time(:millisecond) + 60_000 end

      assert [] = PrecompiledBatchArchive.heuristic(manifests, c.archive, api, later.())
      runs = PrecompiledBatchArchive.load_runs(c.archive)
      assert runs["f100"] == {@sha_b, nil}
      assert runs["zz"] == {@sha_a, "r1"}

      assert ["warning: zz manifest changed" <> _] =
               PrecompiledBatchArchive.heuristic(manifests, c.archive, api, later.())
    end

    test "a non-200 answer is read whole within the request timeout (residual)", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/batch.json" => fx.batch,
        "/p/keys/signing.json" => {404, String.duplicate("x", 200_000)}
      })

      assert {1, _, err} = run_fetch(c, fx)
      assert err =~ "keys/signing.json answered 404"
    end

    test "a malformed package name is never fetched, and an unverified batch feeds no state", c do
      fx = tiered_fixture!(c)
      File.write!(Path.join(c.dir, "signing-keys.expected"), "#{fx.s1.keyid}\n")

      serve(c, %{
        "/p/root.json" => fx.root,
        "/p/keys/signing.json" => fx.list,
        "/p/batch.json" => signed_batch(fx, 10, c.now, %{"../x" => @sha_a, "jason" => @sha_a})
      })

      assert {1, _, _} = run_fetch(c, fx)
      refute Enum.any?(requests(c), &(&1 =~ ".."))
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, nil}}

      bad =
        batch_payload(11, c.now, %{"jason" => @sha_b})
        |> sign_kind([fx.extra], :batch)
        |> JSON.encode!()

      serve(c, %{"/p/batch.json" => bad})
      assert {1, _, _} = run_fetch(c, fx)
      assert PrecompiledBatchArchive.load_runs(c.archive) == %{"jason" => {@sha_a, nil}}
    end

    test "a legacy origin needs no list and no expected file", c do
      serve(c, %{"/p/root.json" => c.v1, "/p/batch.json" => batch(10, c.now, [c.k1])})
      roots = Path.join(c.dir, "roots")
      args = ["fetch", "--source", c.base <> "/p", "--roots-dir", roots, "--archive", c.archive]

      assert ExUnit.CaptureIO.capture_io(fn -> assert PrecompiledBatchArchive.main(args) == 0 end) ==
               "clean\n"

      refute "/p/keys/signing.json" in requests(c)
    end
  end

  describe "check" do
    test "a tiered chain: --list and --expected-keys", c do
      fx = tiered_fixture!(c)
      w = fn name, bytes -> tap(Path.join(c.dir, name), &File.write!(&1, bytes)) end
      batch = w.("batch.json", fx.batch)
      list = w.("signing.json", fx.list)

      args = [
        "check",
        "--roots-dir",
        fx.roots,
        "--batch",
        batch,
        "--now",
        DateTime.to_iso8601(c.now)
      ]

      run = fn extra ->
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          ExUnit.CaptureIO.capture_io(fn ->
            send(self(), {:code, PrecompiledBatchArchive.main(args ++ extra)})
          end)
        end)
      end

      expected = w.("expected.txt", "#{fx.s1.keyid}\n")
      assert "" = run.(["--list", list, "--expected-keys", expected])
      assert_received {:code, 0}

      assert run.(["--expected-keys", expected]) =~
               "signing key list does not verify under the committed root v1: no list was served or given"

      assert_received {:code, 1}

      other = w.("other.txt", "#{fx.extra.keyid}\n")
      assert run.(["--list", list, "--expected-keys", other]) =~ "active keys differ"
      assert_received {:code, 1}

      assert run.(["--list", list]) =~ "cannot check"
      assert_received {:code, 1}
    end
  end
end
