defmodule Portal.ArtifactStore.ZstdTest do
  use ExUnit.Case, async: true

  alias Portal.ArtifactStore.Zstd

  defp frame(bytes), do: Portal.Precompiled.Manifests.compress(bytes)
  defp hex_sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  # Non-repeating content spanning several 128 KiB stream chunks: a chunk
  # order bug would keep the length and scramble the bytes.
  defp large_content, do: Base.encode16(:crypto.strong_rand_bytes(400 * 1024))

  test "decode gives back content larger than one stream chunk, in order" do
    content = large_content()
    assert byte_size(content) > 3 * 131_072

    assert {:ok, decoded} = Zstd.decode(frame(content))
    assert byte_size(decoded) == byte_size(content)
    # Compare digests: a failure printing 800 KB of hex is no help.
    assert hex_sha(decoded) == hex_sha(content)
  end

  test "sha256 hashes the decoded content without decoding it to a binary" do
    content = large_content()
    assert Zstd.sha256(frame(content)) == {:ok, hex_sha(content)}
  end

  test "content_size reads the frame header" do
    content = large_content()
    assert Zstd.content_size(frame(content)) == {:ok, byte_size(content)}
    assert Zstd.content_size(~s({"plain":true})) == :error
  end

  test "small and empty frames round-trip" do
    assert Zstd.decode(frame("")) == {:ok, ""}
    assert Zstd.decode(frame("abc")) == {:ok, "abc"}
  end

  test "bad frames are :error, never a raise" do
    good = frame(large_content())

    for bad <- [
          <<0x28, 0xB5, 0x2F, 0xFD>> <> :crypto.strong_rand_bytes(64),
          <<0x28, 0xB5, 0x2F, 0xFD, 1, 2>>,
          binary_part(good, 0, byte_size(good) - 100),
          good <> frame("trailing"),
          "not zstd"
        ] do
      assert Zstd.decode(bad) == :error
      assert Zstd.sha256(bad) == :error
    end
  end
end
