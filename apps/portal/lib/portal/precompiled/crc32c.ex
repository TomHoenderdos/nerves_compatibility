defmodule Portal.Precompiled.Crc32c do
  @moduledoc "CRC32C (Castagnoli), as Cloud KMS checks request and response bytes with it."
  import Bitwise

  @poly 0x82F63B78
  @table (for n <- 0..255 do
            Enum.reduce(1..8, n, fn _, c ->
              if (c &&& 1) == 1, do: bxor(c >>> 1, @poly), else: c >>> 1
            end)
          end)
         |> List.to_tuple()

  @spec checksum(binary()) :: non_neg_integer()
  def checksum(bin) when is_binary(bin), do: bxor(update(bin, 0xFFFFFFFF), 0xFFFFFFFF)

  defp update(<<b, rest::binary>>, crc),
    do: update(rest, bxor(elem(@table, band(bxor(crc, b), 0xFF)), crc >>> 8))

  defp update(<<>>, crc), do: crc
end
