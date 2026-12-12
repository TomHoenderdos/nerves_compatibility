defmodule Mix.Tasks.Portal.Precompiled.SignOffline do
  @shortdoc "Sign a bundle's offline.json with the offline key"
  @moduledoc """
  Checks the bundle in `--bundle DIR` against `--root FILE`, the CURRENT
  production `root.json` (never the bundle's own, and never an older root),
  then writes `DIR/offline.json`: the hashes of the manifests the bundle
  holds, signed by `--key`. All trust comes from `--root`: `--key` must be
  in its `offline` role and the batch must verify under its `batch` role,
  or, for a tiered `--root`, through the bundle's `keys/signing.json` under
  its intermediate role; then `offline.json` is signed over the offline
  prefix. That list must be unexpired by the signer's clock, issued at most
  five minutes ahead of it, and expire at most 35 days after both it and
  its `issued`.
  The bundle's `root.json` must be `--root` itself; a newer one means
  `--root` is stale. See `PRECOMPILED_API.md`, "Offline bundles".

  The batch must have been issued within the last day by the signer's
  clock, and at most five minutes ahead of it. An expired `--root` is
  refused unless `--allow-expired-root` is given, which prints a warning.
  An existing `offline.json` is never overwritten. Nothing is
  signed that `Portal.Precompiled.Offline.check_bundle/2` did not verify.
  Run it on the offline key holder's machine, never on a portal host.
  `--key -` reads the key file's JSON from stdin, for a key kept in a
  password manager: it never lands on disk.

      mix portal.precompiled.sign_offline --bundle DIR --key FILE|- --root FILE \\
        [--allow-expired-root]
  """
  use Mix.Task
  alias Portal.Precompiled.{Envelope, Keys, Offline, Root}

  @max_batch_age 24 * 60 * 60
  @max_clock_skew 5 * 60
  @max_list_ahead 35 * 86_400

  @impl true
  def run(args) do
    {opts, _, _} =
      OptionParser.parse(args,
        strict: [bundle: :string, key: :string, root: :string, allow_expired_root: :boolean]
      )

    dir = required!(opts, :bundle, "--bundle DIR is required")
    key = read_key!(required!(opts, :key, "--key FILE is required"))

    trusted =
      read_trusted!(required!(opts, :root, "--root FILE is required: the trusted root.json"))

    out = Path.join(dir, "offline.json")
    refuse_existing!(out)
    %{batch: batch, root: root, signing_keys: list} = ok!(Offline.check_bundle(dir, trusted), "")
    check_signer!(root, key)
    check_fresh!(batch)
    check_list!(list)
    check_unexpired!(root, opts[:allow_expired_root] == true)

    sequence = System.os_time(:second)
    Mix.shell().info("signing offline.json sequence #{sequence}, batch issued #{batch["issued"]}")
    payload = Offline.payload(batch, sequence, DateTime.utc_now())
    env = sign(Root.shape(root), payload, key)
    ok!(Offline.verify(env, root), "; nothing written")

    File.write!(out, JSON.encode!(env))
    count = map_size(batch["manifests"])
    Mix.shell().info("offline.json sequence #{sequence}, #{count} manifests")
  end

  defp required!(opts, name, message), do: opts[name] || Mix.raise(message)

  # A tiered root counts only signatures over the offline prefix; a legacy one only unprefixed.
  defp sign(:tiered, payload, key) do
    sig =
      :crypto.sign(:eddsa, :none, Envelope.prefix(:offline) <> payload, [key.private, :ed25519])

    Envelope.wrap(payload, [
      %{"keyid" => key.keyid, "sig" => Base.url_encode64(sig, padding: false)}
    ])
  end

  defp sign(_shape, payload, key), do: Envelope.sign_legacy(payload, [{key.keyid, key.private}])

  # The list the batch verified under must be one a client takes by this
  # signer's clock, as the batch is: an expired list may name a revoked key.
  defp check_list!(nil), do: :ok

  defp check_list!(%{version: v, issued: issued, expires: expires}) do
    now = DateTime.utc_now()

    cond do
      DateTime.compare(expires, now) != :gt ->
        Mix.raise(
          "bundle keys/signing.json (version #{v}) expired at #{DateTime.to_iso8601(expires)}; " <>
            "refusing to sign"
        )

      too_far?(expires, now) or too_far?(expires, issued) ->
        Mix.raise(
          "bundle keys/signing.json (version #{v}) expires too far ahead " <>
            "(#{DateTime.to_iso8601(expires)}); refusing to sign"
        )

      DateTime.compare(issued, DateTime.add(now, @max_clock_skew, :second)) == :gt ->
        Mix.raise(
          "bundle keys/signing.json (version #{v}) was issued in the future " <>
            "(#{DateTime.to_iso8601(issued)}); check this machine's clock"
        )

      true ->
        :ok
    end
  end

  # As the client: a list expires at most 35 days after now and after its `issued`.
  defp too_far?(expires, from),
    do: DateTime.compare(expires, DateTime.add(from, @max_list_ahead, :second)) == :gt

  # lstat, so a link at the path counts as taken even when it dangles.
  defp refuse_existing!(path) do
    if match?({:ok, _}, File.lstat(path)),
      do: Mix.raise("#{path} exists; refusing to overwrite")
  end

  # An offline document never expires, so it is only signed over a batch
  # this signer's clock sees as at most a day old: never over an old batch
  # that later ones may since have withdrawn builds from.
  defp check_fresh!(%{"issued" => issued}) when is_binary(issued) do
    case DateTime.from_iso8601(issued) do
      {:ok, dt, _} ->
        age = DateTime.diff(DateTime.utc_now(), dt, :second)

        cond do
          age > @max_batch_age ->
            Mix.raise("batch.json was issued more than a day ago (#{issued}); refusing to sign")

          age < -@max_clock_skew ->
            Mix.raise(
              "batch.json was issued in the future (#{issued}); check this machine's clock"
            )

          true ->
            :ok
        end

      _ ->
        Mix.raise("batch.json has no valid issued time")
    end
  end

  defp check_fresh!(_), do: Mix.raise("batch.json has no valid issued time")

  defp ok!({:ok, value}, _suffix), do: value
  defp ok!({:error, message}, suffix), do: Mix.raise(message <> suffix)

  defp read_trusted!(path) do
    case File.read(path) do
      {:ok, body} -> body
      {:error, reason} -> Mix.raise("cannot read #{path}: #{:file.format_error(reason)}")
    end
  end

  # `-`: the key file's JSON on stdin, so a key kept in a password manager
  # never lands on disk.
  defp read_key!("-") do
    with data when is_binary(data) and byte_size(data) <= 4096 <- IO.read(:stdio, :eof),
         {:ok, key} <- Keys.parse(data) do
      key
    else
      _ -> Mix.raise("stdin holds no Ed25519 key file")
    end
  end

  defp read_key!(path) do
    case Keys.read(path) do
      {:ok, key} -> key
      {:error, _} -> Mix.raise(unreadable_key(path))
    end
  end

  # Never the argument itself: it may be key material pasted where a path
  # belongs, which is then in argv and shell history already.
  defp unreadable_key(arg) do
    hint =
      if String.starts_with?(String.trim_leading(arg), "{"),
        do:
          " The argument looks like key material: it is now in your shell history and " <>
            "process list; treat the key as exposed.",
        else: ""

    "cannot read the key file; give a path, or - for stdin." <> hint
  end

  # The offline document does not depend on the root's expiry, but an
  # expired --root almost always means it is not the current production
  # root, so it is refused unless the operator says otherwise.
  defp check_unexpired!(%{"expires" => exp, "version" => v}, allow?) do
    if expired?(exp) do
      message = "--root (version #{v}) expired at #{exp}"

      if allow?,
        do: Mix.shell().error("warning: #{message}; signing anyway (--allow-expired-root)"),
        else: Mix.raise("#{message}; pass the current root, or --allow-expired-root")
    end

    :ok
  end

  defp expired?(exp) when is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> DateTime.compare(dt, DateTime.utc_now()) != :gt
      _ -> true
    end
  end

  defp expired?(_), do: true

  defp check_signer!(root, key) do
    case get_in(root, ["roles", "offline", "keyids"]) do
      ids when is_list(ids) ->
        unless key.keyid in ids,
          do: Mix.raise("#{key.keyid} is not an offline key of the root in use")

      _ ->
        Mix.raise("the root in use (version #{root["version"]}) has no offline role")
    end
  end
end
