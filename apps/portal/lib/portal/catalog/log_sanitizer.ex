defmodule Portal.Catalog.LogSanitizer do
  @moduledoc """
  Makes build log text safe to store and safe to render.

  Log bodies are compile output from third-party packages, so they are
  attacker-influenced. Before one reaches Postgres:

    * Invalid UTF-8 becomes U+FFFD: Postgres rejects it in a `text` column, so
      one stray byte would fail the ingest and lose a completed build.
    * ANSI escapes, C0 and C1 controls and bidi/zero-width codepoints are dropped.
    * The text is truncated to a budget, with a marker saying what went.

  HTML escaping is not done here: HEEx escapes on render.
  """

  alias Portal.Builder

  @head_bytes 400 * 1024
  @tail_bytes 400 * 1024
  @runner_bytes 16 * 1024

  @ansi ~r/\x1b\[[0-9;?]*[ -\/]*[@-~]/
  # OSC (window title): the control sweep alone would leave `]0;pwned` visible.
  @osc ~r/\x1b\][^\x1b\x07]*(?:\x07|\x1b\\)/
  # Carriage returns go too: progress-bar redraws render as garbage in a <pre>.
  @controls ~r/[\x00-\x08\x0b-\x1f\x7f]/
  # C1 controls and every codepoint that can reorder or hide text (Trojan Source:
  # bidi overrides, isolates and marks, zero-width spaces) on a public page.
  @unicode_controls ~r/[\x{80}-\x{9f}\x{061c}\x{200b}\x{200e}\x{200f}\x{202a}-\x{202e}\x{2066}-\x{2069}\x{feff}]/u

  @type system_log :: %{
          body: String.t(),
          byte_size: non_neg_integer(),
          truncated: boolean()
        }

  @doc """
  Sanitize a per-system build log, keeping the head and the tail.

  Both ends carry signal — dependency resolution at the head, the error at the
  tail — and the middle is `Generated <app> app` lines. `byte_size` is the size
  of the input, before any truncation, so the page can say what was dropped.
  """
  @spec system_log(binary()) :: system_log()
  def system_log(raw) when is_binary(raw) do
    original = byte_size(raw)
    {body, truncated} = raw |> scrub() |> strip_controls() |> truncate_head_tail()

    %{body: body, byte_size: original, truncated: truncated}
  end

  @doc """
  Sanitize a per-system build log read straight off disk.

  Reads at most `@head_bytes + @tail_bytes` however large the file is. The
  in-memory `system_log/1` needs the whole log as a binary first, which meant a
  runaway build that emitted gigabytes allocated all of it inside the ingest
  transaction only for the truncation below to throw away everything but 800 KB
  — on a three-wide ingest queue, three of those at once.

  `{:error, {:not_regular, type}}` for anything that is not a regular file. /out
  is a read-write bind mount and the container runs as the invoking host user,
  so package code can leave `logs/<system>.log` as a symlink to any file that
  user can read; `lstat` does not follow it.
  """
  @spec system_log_file(Path.t()) ::
          {:ok, system_log()} | {:error, {:not_regular, atom()} | File.posix()}
  def system_log_file(path), do: with_regular_file(path, &read_system_log/2)

  @doc """
  Sanitize a `runner.log` tail read straight off disk, without reading the head.

  Same bound, and the reason is sharper here: one caller is the crash path in
  `Portal.Workers.Build`, where what crashed the build is often a full disk.
  """
  @spec runner_excerpt_file(Path.t(), Path.t() | nil | [Path.t() | nil]) ::
          {:ok, String.t()} | {:error, {:not_regular, atom()} | File.posix()}
  def runner_excerpt_file(path, roots \\ default_roots()) do
    with_regular_file(path, &read_runner_excerpt(&1, &2, roots))
  end

  # `lstat` first: package code can leave a log as a symlink to a host file.
  defp with_regular_file(path, fun) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        fun.(fd, size)
      after
        :file.close(fd)
      end
    else
      {:ok, %File.Stat{type: type}} -> {:error, {:not_regular, type}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Strip before the truncation check, so ANSI noise alone never reads as truncated.
  defp read_system_log(fd, size) when size <= @head_bytes + @tail_bytes do
    with {:ok, raw} <- pread(fd, 0, size), do: {:ok, system_log(raw)}
  end

  defp read_system_log(fd, size) do
    with {:ok, head} <- pread(fd, 0, @head_bytes),
         {:ok, tail} <- pread(fd, size - @tail_bytes, @tail_bytes) do
      body = clean(head) <> elision(size - @head_bytes - @tail_bytes) <> clean(tail)
      {:ok, %{body: body, byte_size: size, truncated: true}}
    end
  end

  # Read twice the budget: stripping and masking shrink the text.
  defp read_runner_excerpt(fd, size, roots) do
    window = min(size, 2 * @runner_bytes)

    with {:ok, raw} <- pread(fd, size - window, window) do
      cleaned =
        raw
        |> scrub()
        |> strip_builder_header()
        |> mask_roots(roots)
        |> strip_controls()

      {:ok, truncate_tail(cleaned, @runner_bytes, size)}
    end
  end

  # `:file.pread/3` answers `:eof` for a zero-byte read.
  defp pread(_fd, _offset, 0), do: {:ok, ""}

  defp pread(fd, offset, bytes) do
    case :file.pread(fd, offset, bytes) do
      {:ok, data} -> {:ok, data}
      :eof -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp clean(raw), do: raw |> scrub() |> strip_controls()

  defp elision(bytes), do: "\n\n[... #{bytes} bytes elided by the portal ...]\n\n"

  @doc """
  Sanitize a `runner.log` tail for the run-level fallback.

  Tail only: a runner failure is always at the end. The `Portal.Builder` header
  is stripped explicitly rather than left for the tail cut to skip, because a
  short log makes the header part of the tail — and that header carries the
  full `docker run` argv and the host mount paths.

  The host roots are taken as an argument, defaulting to the builder's own, so
  the masking can be tested without reaching into application config.
  """
  @spec runner_excerpt(binary(), Path.t() | nil | [Path.t() | nil]) :: String.t()
  def runner_excerpt(raw, roots \\ default_roots()) when is_binary(raw) do
    raw
    |> scrub()
    |> strip_builder_header()
    |> mask_roots(roots)
    |> strip_controls()
    |> then(&truncate_tail(&1, @runner_bytes, byte_size(&1)))
  end

  defp scrub(binary) do
    if String.valid?(binary) do
      binary
    else
      do_scrub(binary, [])
    end
  end

  defp do_scrub(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_scrub(<<c::utf8, rest::binary>>, acc), do: do_scrub(rest, [<<c::utf8>> | acc])

  defp do_scrub(<<_invalid, rest::binary>>, acc), do: do_scrub(rest, ["�" | acc])

  # Escape sequences first, or the control sweep leaves `[31m` behind.
  defp strip_controls(text) do
    text
    |> then(&Regex.replace(@osc, &1, ""))
    |> then(&Regex.replace(@ansi, &1, ""))
    |> then(&Regex.replace(@controls, &1, ""))
    |> then(&Regex.replace(@unicode_controls, &1, ""))
  end

  # The width is not pinned: a builder change must never stop the strip and
  # ship the docker argv to a public page.
  defp strip_builder_header(text) do
    Regex.replace(~r/\A=+\n.*?\n=+\n\n/s, text, "", global: false)
  end

  # Docker errors echo bind source paths; the host layout and account name are
  # not for publishing. Every bind source: the caches are siblings of scratch.
  defp default_roots do
    [Builder.scratch_root(), Builder.nerves_cache(), Builder.hex_cache(), Builder.build_cache()]
  end

  # Longest first: roots can nest.
  defp mask_roots(text, roots) do
    roots
    |> List.wrap()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(text, &String.replace(&2, &1, "<host>"))
  end

  defp truncate_head_tail(text) do
    size = byte_size(text)

    if size <= @head_bytes + @tail_bytes do
      {text, false}
    else
      elided = size - @head_bytes - @tail_bytes

      # `binary_part/3` can cut a codepoint; scrub so Postgres accepts it.
      body =
        scrub(binary_part(text, 0, @head_bytes)) <>
          elision(elided) <>
          scrub(binary_part(text, size - @tail_bytes, @tail_bytes))

      {body, true}
    end
  end

  # `original`, not the text's size: the text may be a window of the file.
  defp truncate_tail(text, max, original) do
    size = byte_size(text)

    if size <= max do
      text
    else
      "[... truncated, showing the last #{max} bytes of #{original} ...]\n" <>
        scrub(binary_part(text, size - max, max))
    end
  end
end
