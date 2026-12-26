defmodule Portal.ArtifactStore.Zstd do
  @moduledoc """
  Bounded decoding of single zstd frames (OTP `:zstd`) for blobs stored
  compressed. A frame must declare its content size, at most `cap/0` bytes,
  and decode to exactly that many bytes: no size, a bigger size, a truncated
  frame, trailing frames or corrupt data are all `:error`, never a raise.
  """

  @magic <<0x28, 0xB5, 0x2F, 0xFD>>
  @cap 256 * 1024 * 1024

  @doc "The largest decoded size accepted, in bytes."
  @spec cap() :: pos_integer()
  def cap, do: @cap

  @doc "Whether `bytes` start with the zstd frame magic."
  @spec zstd?(binary()) :: boolean()
  def zstd?(<<@magic, _::binary>>), do: true
  def zstd?(_), do: false

  @doc "The content size the frame header declares; needs the first 18 bytes at most."
  @spec content_size(binary()) :: {:ok, non_neg_integer()} | :error
  def content_size(<<@magic, _::binary>> = bytes) do
    case :zstd.get_frame_header(bytes) do
      # headerSize 0 means the header itself is truncated.
      {:ok, %{frameType: :ZSTD_frame, headerSize: header, frameContentSize: size}}
      when header > 0 and is_integer(size) and size <= @cap ->
        {:ok, size}

      _ ->
        :error
    end
  catch
    _, _ -> :error
  end

  def content_size(_), do: :error

  @doc "The decoded bytes of a single frame."
  @spec decode(binary()) :: {:ok, binary()} | :error
  def decode(bytes) do
    # [acc | out] keeps the 128 KiB chunks in stream order.
    case fold(bytes, [], &[&1 | &2]) do
      {:ok, acc} -> {:ok, IO.iodata_to_binary(acc)}
      :error -> :error
    end
  end

  @doc "The lowercase hex SHA-256 of a single frame's decoded bytes."
  @spec sha256(binary()) :: {:ok, String.t()} | :error
  def sha256(bytes) do
    case fold(bytes, :crypto.hash_init(:sha256), &:crypto.hash_update(&1, &2)) do
      {:ok, hash} -> {:ok, hash |> :crypto.hash_final() |> Base.encode16(case: :lower)}
      :error -> :error
    end
  end

  # Stream out at most the declared size; the stream yields 128 KiB at a time.
  defp fold(bytes, acc, fun) do
    with {:ok, size} <- content_size(bytes),
         {:ok, ctx} <- :zstd.context(:decompress) do
      try do
        loop(ctx, bytes, size, 0, acc, fun)
      catch
        _, _ -> :error
      after
        :zstd.close(ctx)
      end
    end
  end

  defp loop(ctx, input, size, seen, acc, fun) do
    case :zstd.stream(ctx, input) do
      {:continue, rest, out} ->
        seen = seen + byte_size(out)
        progress? = out != "" or IO.iodata_length(rest) < IO.iodata_length(input)

        if seen <= size and progress?,
          do: loop(ctx, rest, size, seen, fun.(acc, out), fun),
          else: :error

      {:continue, out} ->
        if seen + byte_size(out) == size, do: {:ok, fun.(acc, out)}, else: :error
    end
  end
end
