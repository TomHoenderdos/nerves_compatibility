defmodule Compatibility.StaticPriv do
  @moduledoc """
  Whether a package's priv files are static data its own Hex tarball carries,
  so a toolchain build may publish them to every OS and architecture.

  One rule set with two callers. The worker judges the built `priv` inside
  the build container (`NccWorker.StaticPriv`), and the portal judges the
  build's manifest again on the host at ingest
  (`Portal.Catalog.ToolchainPriv`), against a tarball it fetched itself,
  because a process the build left behind could still change the files after
  the worker looked. Both read the files and the tarball into memory first and
  hand them here; nothing in this module touches the filesystem.

  A priv file is static only when it is:

    * in the tarball's `contents.tar.gz` at `priv/<path>`, exactly once, as a
      regular entry
    * byte for byte that entry
    * of that entry's mode (its permission bits, `mode &&& 0o7777`), with no
      setuid, setgid or sticky bit

  and the files hold at most 500 files and 10 MiB together, which bounds what
  is read and what a client downloads. Hex unpacks every entry with its tar
  header's mode, so such a file is what every user's own compile has: its
  execute bit, and native code it ships verbatim (file_system's
  `inotifywait.exe`, a package's prebuilt dylibs), are the same on every OS
  and architecture. A manifest publishes the mode as 0755 when it has any
  execute bit and 0644 otherwise (`Portal.Catalog.publish_mode/1`), so a
  client installs the file executable exactly when the user's own unpack
  does. Native code is told by name (`.so`, `.dylib`, `.dll`, `.a`, `.o`,
  `.node`, a versioned `.so.N`) or by magic (ELF, Mach-O thin in both
  widths and byte orders, fat in both byte orders, PE, `ar`); only a file
  the build made is refused for it.

  One kind of file is static without being in the tarball: one the package's
  own compile wrote into its own build `priv`, such as the asset archives
  kino writes under `priv/assets`. The caller names those (`built`, their
  paths below `priv`) only when the compile-time trace showed the writes came
  from the package's own compile and a second traced build wrote them the
  same: byte for byte, or for a `.tar`/`.tar.gz` all but its times
  (`NccWorker.Portability`, judge revision 21). Such a file has
  no tarball entry to compare against, so the rule for it is the other way
  round: it must not be in the tarball at all, since a compile that wrote over
  a file the release ships has made the release's word about that file
  meaningless, whatever the bytes. It is held to the caps, and it must not be
  native code, by its name or by the magic of its own bytes. It may carry an
  execute bit only as a script, bytes that start with `#!`, and no setuid,
  setgid or sticky bit. Being
  listed says nothing about a file that is not, and a list that
  is not one of paths refuses every file. The tarball is still needed, since
  only the tarball can say a file is not in it.

  The tarball is bounded before it is unpacked, since anyone can publish one:
  at most 8 MiB as served, a `contents.tar.gz` that inflates to at most
  64 MiB, counted on the bytes actually inflated (`inflate/2`) and not on what
  the tar headers declare, and at most 20,000 tar entries, counted before
  `:erl_tar` lists them. No Hex package with a publishable priv comes near
  any of these; `hex_core` itself reads tarballs of up to 16 MiB that inflate
  to 128 MiB. Anything that cannot be read or judged is not static.
  """

  import Bitwise

  @max_files 500
  @max_bytes 10 * 1024 * 1024
  @max_tarball_bytes 8 * 1024 * 1024
  @max_contents_bytes 64 * 1024 * 1024
  @max_entries 20_000
  # The most one `:zlib.safeInflate/2` call returns, with room to spare: it
  # stops once it has passed a small threshold (16 KiB on OTP 28).
  @inflate_chunk_bytes 64 * 1024

  @native_extensions ~w(.so .dylib .dll .a .o .node)
  @native_magics [
    <<0x7F, "ELF">>,
    <<0xFE, 0xED, 0xFA, 0xCE>>,
    <<0xCE, 0xFA, 0xED, 0xFE>>,
    <<0xFE, 0xED, 0xFA, 0xCF>>,
    <<0xCF, 0xFA, 0xED, 0xFE>>,
    <<0xCA, 0xFE, 0xBA, 0xBE>>,
    <<0xBE, 0xBA, 0xFE, 0xCA>>,
    "MZ",
    "!<arch>\n"
  ]

  @typedoc "A priv file: its path below `priv`, its mode and its bytes."
  @type file :: %{path: String.t(), mode: non_neg_integer(), bytes: binary()}

  @typedoc """
  Why a build's priv is not static. The reason names what failed and is fit
  for a build's stored reason; the details carry the file's `:path` and, for
  a file that differs from the tarball's, the `:expected` (the tarball's) and
  `:actual` SHA-256, for a log line.
  """
  @type refusal :: {:error, String.t(), keyword()}

  @doc "The most priv files a build may publish."
  @spec max_files() :: pos_integer()
  def max_files, do: @max_files

  @doc "The most priv bytes a build may publish, all files together."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The largest Hex tarball, as served, that is read at all."
  @spec max_tarball_bytes() :: pos_integer()
  def max_tarball_bytes, do: @max_tarball_bytes

  @doc "The most one `inflate/2` step can overrun its cap by."
  @spec inflate_chunk_bytes() :: pos_integer()
  def inflate_chunk_bytes, do: @inflate_chunk_bytes

  @doc """
  `:ok` when every one of `files` is static data the Hex `tarball` (its
  bytes) carries, or is on `built` and the tarball does not carry; a
  `t:refusal/0` otherwise. `built` lists the paths below `priv` the
  package's own compile wrote (see the moduledoc); anything but a list of
  binaries refuses. A `nil` tarball is one the caller could not find or
  trust, and refuses any file. No files need no tarball.
  """
  @spec check([file()], binary() | nil, [String.t()]) :: :ok | refusal()
  def check(files, tarball, built \\ []) do
    with {:ok, built} <- built_paths(built),
         :ok <- within_caps(Enum.map(files, &{&1.path, byte_size(&1.bytes)})),
         {:ok, entries} <- tarball_entries(tarball, Enum.map(files, & &1.path)) do
      Enum.find_value(files, :ok, &refused(judge(&1, entries, built)))
    end
  end

  defp refused(:ok), do: nil
  defp refused(refusal), do: refusal

  defp built_paths(built) when is_list(built) do
    if Enum.all?(built, &is_binary/1),
      do: {:ok, MapSet.new(built)},
      else: malformed_built()
  end

  defp built_paths(_built), do: malformed_built()

  @doc """
  The refusal for a list of compile-written priv files (`check/3`'s
  `built`) that is not one of paths, for a caller that checks the list's
  shape before it gets here.
  """
  @spec malformed_built() :: refusal()
  def malformed_built,
    do: {:error, "ships priv files whose compile-written list is malformed", []}

  defp judge(%{path: path} = file, entries, built) do
    if MapSet.member?(built, path),
      do: written_by_compile(file, entries),
      else: same_as_tarball(file, entries)
  end

  # A file the package's own compile wrote: the tarball, which was asked for
  # its path like any other's, must not have it at all, and the build made
  # it, so it must not be native code, and an execute bit makes it a script.
  defp written_by_compile(%{path: path, bytes: bytes, mode: mode}, entries) do
    cond do
      Map.has_key?(entries, "priv/" <> path) ->
        {:error,
         "ships a priv file its compile wrote over one its Hex tarball carries (priv/#{path})",
         path: path}

      native_name?(path) or native_magic?(bytes) ->
        native(path)

      executable?(mode) and not String.starts_with?(bytes, "#!") ->
        executable(path)

      true ->
        plain_mode(mode, path)
    end
  end

  @doc """
  The file-count and size caps on `{path, size}` pairs, for a caller that
  wants to refuse before it reads the files.
  """
  @spec within_caps([{String.t(), non_neg_integer()}]) :: :ok | refusal()
  def within_caps(sizes) do
    cond do
      length(sizes) > @max_files -> too_many()
      sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum() > @max_bytes -> too_large()
      true -> :ok
    end
  end

  @doc "The refusal for more than `max_files/0` priv files."
  @spec too_many() :: refusal()
  def too_many, do: {:error, "ships more than #{@max_files} priv files", []}

  @doc "The refusal for more than `max_bytes/0` of priv files."
  @spec too_large() :: refusal()
  def too_large, do: {:error, "ships more than 10 MiB of priv files", []}

  @doc """
  The inflated `contents.tar.gz` of a Hex `tarball` (a tar binary), under
  the bounds this module reads a tarball with: at most `max_tarball_bytes/0`
  as served, 64 MiB inflated and 20,000 entries. `:error` for anything else.
  """
  @spec contents(term()) :: {:ok, binary()} | :error
  def contents(tarball) when is_binary(tarball) and byte_size(tarball) <= @max_tarball_bytes do
    with {:ok, gz} <- contents_tar(tarball),
         {:ok, tar} <- inflate(gz, @max_contents_bytes),
         :ok <- count_entries(tar) do
      {:ok, tar}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def contents(_tarball), do: :error

  @doc "Whether a priv path names native code (`.so`, `.dylib`, ...)."
  @spec native_name?(String.t()) :: boolean()
  def native_name?(path) do
    name = Path.basename(path)
    Path.extname(name) in @native_extensions or Regex.match?(~r/\.so(\.\d+)+\z/, name)
  end

  defp native(path), do: {:error, "ships native code in priv (priv/#{path})", path: path}

  @doc "Whether a file mode has any execute bit."
  @spec executable?(non_neg_integer()) :: boolean()
  def executable?(mode), do: (mode &&& 0o111) != 0

  defp perm(mode), do: mode &&& 0o7777

  defp executable(path), do: {:error, "ships an executable priv file (priv/#{path})", path: path}

  @doc """
  Inflates the gzip stream `gz`, stopping as soon as more than `max_bytes`
  came out: `{:ok, bytes}`, `{:error, {:over_cap, inflated}}` with the bytes
  inflated by then (at most `max_bytes + inflate_chunk_bytes/0`), or
  `{:error, :corrupt}`. Trailing bytes after the stream are ignored.
  """
  @spec inflate(binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, {:over_cap, non_neg_integer()} | :corrupt}
  def inflate(gz, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      inflate_loop(z, :zlib.safeInflate(z, gz), [], 0, max_bytes)
    catch
      _kind, _reason -> {:error, :corrupt}
    after
      :zlib.close(z)
    end
  end

  defp inflate_loop(z, {state, out}, acc, size, max_bytes) when state in [:continue, :finished] do
    size = size + IO.iodata_length(out)
    acc = [acc, out]

    cond do
      size > max_bytes -> {:error, {:over_cap, size}}
      state == :finished -> {:ok, IO.iodata_to_binary(acc)}
      true -> inflate_loop(z, :zlib.safeInflate(z, []), acc, size, max_bytes)
    end
  end

  defp inflate_loop(_z, _other, _acc, _size, _max_bytes), do: {:error, :corrupt}

  # The tarball's entries at the files' `priv/` paths, as
  # `path => {type, mode, bytes}` (bytes only for a regular entry), or a
  # refusal for a tarball that is too large, malformed or not there.
  defp tarball_entries(_tarball, []), do: {:ok, %{}}
  defp tarball_entries(nil, _paths), do: unchecked()

  defp tarball_entries(tarball, _paths) when byte_size(tarball) > @max_tarball_bytes,
    do: {:error, "ships priv files whose Hex tarball is over 8 MiB", []}

  defp tarball_entries(tarball, paths) do
    wanted = MapSet.new(paths, &("priv/" <> &1))

    with {:ok, gz} <- contents_tar(tarball),
         {:ok, tar} <- inflate_contents(gz),
         :ok <- count_entries(tar),
         {:ok, table} <- :erl_tar.table({:binary, tar}, [:verbose]) do
      table
      |> Enum.flat_map(&wanted_entry(&1, wanted))
      |> once_each()
      |> with_bytes(tar)
    else
      {:error, _reason, _details} = refusal -> refusal
      _ -> unchecked()
    end
  rescue
    _ -> unchecked()
  end

  # A Hex tarball is an outer tar of `VERSION`, `CHECKSUM`, `metadata.config`
  # and `contents.tar.gz`, the package's files. The outer tar is not
  # compressed, so it is no larger than the tarball, which both callers
  # cap at 8 MiB first.
  # sobelow_skip ["DOS.Tar"]
  defp contents_tar(tarball) do
    case :erl_tar.extract({:binary, tarball}, [:memory, {:files, [~c"contents.tar.gz"]}]) do
      {:ok, [{_name, contents}]} -> {:ok, contents}
      _ -> :error
    end
  end

  defp inflate_contents(gz) do
    case inflate(gz, @max_contents_bytes) do
      {:ok, tar} ->
        {:ok, tar}

      {:error, {:over_cap, _inflated}} ->
        {:error, "ships priv files whose Hex tarball inflates to over 64 MiB", []}

      {:error, :corrupt} ->
        :error
    end
  end

  # Walks the tar's 512-byte headers by the sizes they declare, which is how
  # `:erl_tar` walks them too, and stops counting past the cap. The inflated
  # size is already bounded, so this is at most a few hundred thousand steps.
  defp count_entries(tar), do: count_entries(tar, 0, 0)

  defp count_entries(_tar, _offset, count) when count > @max_entries,
    do: {:error, "ships priv files whose Hex tarball has over #{@max_entries} entries", []}

  defp count_entries(tar, offset, count) when byte_size(tar) - offset >= 512 do
    case binary_part(tar, offset, 512) do
      <<0::4096>> ->
        :ok

      header ->
        case entry_size(binary_part(header, 124, 12)) do
          {:ok, size} -> count_entries(tar, offset + 512 + padded(size), count + 1)
          :error -> :error
        end
    end
  end

  defp count_entries(_tar, _offset, _count), do: :ok

  defp entry_size(field) do
    case field |> String.trim(<<0>>) |> String.trim() |> Integer.parse(8) do
      {size, ""} when size >= 0 -> {:ok, size}
      _ -> :error
    end
  end

  defp padded(size), do: div(size + 511, 512) * 512

  defp wanted_entry({name, type, _size, _mtime, mode, _uid, _gid}, wanted) do
    path = to_string(name)
    if MapSet.member?(wanted, path), do: [{path, {name, type, mode}}], else: []
  end

  defp wanted_entry(_entry, _wanted), do: []

  # A path the tarball holds twice could be read as either; it is neither.
  defp once_each(entries) do
    case entries |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.find(&(elem(&1, 1) > 1)) do
      nil ->
        {:ok, Map.new(entries)}

      {"priv/" <> path, _count} ->
        {:error, "ships a priv file its Hex tarball carries twice (priv/#{path})", path: path}
    end
  end

  defp with_bytes({:ok, entries}, tar) do
    names = for {_path, {name, :regular, _mode}} <- entries, do: name

    with {:ok, extracted} <- extract(tar, names) do
      bytes = Map.new(extracted, fn {name, bytes} -> {to_string(name), bytes} end)

      {:ok,
       Map.new(entries, fn {path, {_name, type, mode}} ->
         {path, {type, mode, Map.get(bytes, path)}}
       end)}
    end
  end

  defp with_bytes(refusal, _tar), do: refusal

  defp extract(_tar, []), do: {:ok, []}

  # `tar` is `inflate_contents/1`'s, capped at 64 MiB.
  # sobelow_skip ["DOS.Tar"]
  defp extract(tar, names) do
    case :erl_tar.extract({:binary, tar}, [:memory, {:files, names}]) do
      {:ok, extracted} -> {:ok, extracted}
      _ -> :error
    end
  end

  defp unchecked,
    do: {:error, "ships priv files that could not be checked against its Hex tarball", []}

  defp same_as_tarball(%{path: path, bytes: bytes} = file, entries) do
    case Map.fetch(entries, "priv/" <> path) do
      :error ->
        {:error, "ships a priv file its Hex tarball does not carry (priv/#{path})", path: path}

      {:ok, {:regular, shipped, expected}} when is_binary(expected) ->
        with :ok <- same_bytes(bytes, expected, path) do
          same_mode(file.mode, shipped, path)
        end

      {:ok, {_type, _mode, _bytes}} ->
        {:error, "ships a priv file that is not a regular file in its Hex tarball (priv/#{path})",
         path: path}
    end
  end

  # The mode Hex unpacks the entry with is the mode the file must have.
  defp same_mode(mode, shipped, path) do
    if perm(mode) == perm(shipped),
      do: plain_mode(mode, path),
      else:
        {:error, "ships a priv file whose mode differs from its Hex tarball's (priv/#{path})",
         path: path}
  end

  # A manifest publishes no mode with these bits, nor does a client install one.
  defp plain_mode(mode, path) do
    if (mode &&& 0o7000) == 0,
      do: :ok,
      else:
        {:error, "ships a priv file with a setuid, setgid or sticky bit (priv/#{path})",
         path: path}
  end

  defp same_bytes(same, same, _path), do: :ok

  defp same_bytes(bytes, expected, path) do
    {:error, "ships a priv file that differs from its Hex tarball's (priv/#{path})",
     path: path, expected: sha256(expected), actual: sha256(bytes)}
  end

  defp native_magic?(bytes), do: Enum.any?(@native_magics, &String.starts_with?(bytes, &1))

  @doc "The lowercase hex SHA-256 of `bytes`."
  @spec sha256(iodata()) :: String.t()
  def sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
