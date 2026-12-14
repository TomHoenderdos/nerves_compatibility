defmodule Compatibility.RecordedValue do
  @moduledoc """
  Whether a manifest-recorded `compile_env` value is plain, small ETF.

  The client decodes a recorded value with `:erlang.binary_to_term(bin,
  [:safe])`, and a malicious package can set any term as its app env before
  the read is recorded. `[:safe]` alone does not stop:

    * compressed ETF, which inflates first: a memory bomb at install;
    * funs of loaded modules, pids, ports and references, which no client
      can usefully compare;
    * unknown atoms, which raise, so acceptance would depend on the atom
      table of whichever VM decodes (the worker's escript VM is not the
      client's).

  So this module never calls `binary_to_term`: it walks the raw ETF by tag
  and creates no atom. The worker and portal run it before recording or
  re-serving a value; the client runs the same rule (`PRECOMPILED_API.md`).

  A value, after base64url decode, is acceptable only when:

    1. it is at most 65,536 bytes and starts with `131`, not `131, 80`;
    2. every term is an integer, float, atom (length-checked), `nil`,
       string, binary, bitstring, bignum, tuple, list (proper or improper)
       or map;
    3. nothing is a fun, pid, port, reference, atom cache reference or
       unknown tag;
    4. the bytes are consumed exactly: no trailing bytes, and a length that
       runs past the buffer matches no clause and is refused.
  """

  @max_bytes 65_536

  @doc "Whether `base64` is an acceptable recorded `compile_env` value."
  @spec acceptable?(term()) :: boolean()
  def acceptable?(base64) when is_binary(base64) do
    case Base.url_decode64(base64, padding: false) do
      {:ok, <<131, rest::binary>> = bin} when byte_size(bin) <= @max_bytes ->
        walk(rest, 1)

      _ ->
        false
    end
  end

  def acceptable?(_base64), do: false

  # `n` is the count of terms still owed; containers add their elements.
  defp walk(<<>>, 0), do: true
  defp walk(_rest, 0), do: false

  # SMALL_INTEGER_EXT
  defp walk(<<97, _byte, rest::binary>>, n), do: walk(rest, n - 1)
  # INTEGER_EXT
  defp walk(<<98, _int::32, rest::binary>>, n), do: walk(rest, n - 1)
  # NEW_FLOAT_EXT
  defp walk(<<70, f::64-float, rest::binary>>, n) when is_float(f), do: walk(rest, n - 1)
  # FLOAT_EXT (old, fixed 31-byte ASCII)
  defp walk(<<99, _digits::binary-size(31), rest::binary>>, n), do: walk(rest, n - 1)
  # ATOM_EXT, ATOM_UTF8_EXT (16-bit length)
  defp walk(<<tag, len::16, atom::binary-size(len), rest::binary>>, n)
       when tag in [100, 118] do
    if plain_atom?(tag, atom), do: walk(rest, n - 1), else: false
  end

  # SMALL_ATOM_EXT, SMALL_ATOM_UTF8_EXT (8-bit length)
  defp walk(<<tag, len::8, atom::binary-size(len), rest::binary>>, n)
       when tag in [115, 119] do
    if plain_atom?(tag, atom), do: walk(rest, n - 1), else: false
  end

  # NIL_EXT (empty list)
  defp walk(<<106, rest::binary>>, n), do: walk(rest, n - 1)
  # STRING_EXT (a list of bytes, stored as a raw byte string)
  defp walk(<<107, len::16, _string::binary-size(len), rest::binary>>, n), do: walk(rest, n - 1)
  # BINARY_EXT
  defp walk(<<109, len::32, _bin::binary-size(len), rest::binary>>, n), do: walk(rest, n - 1)
  # BIT_BINARY_EXT
  defp walk(<<77, len::32, bits, _bin::binary-size(len), rest::binary>>, n)
       when len > 0 and bits in 1..8 do
    walk(rest, n - 1)
  end

  # SMALL_BIG_EXT
  defp walk(<<110, len::8, sign, _digits::binary-size(len), rest::binary>>, n)
       when sign in 0..1 do
    walk(rest, n - 1)
  end

  # LARGE_BIG_EXT
  defp walk(<<111, len::32, sign, _digits::binary-size(len), rest::binary>>, n)
       when sign in 0..1 do
    walk(rest, n - 1)
  end

  # SMALL_TUPLE_EXT
  defp walk(<<104, arity::8, rest::binary>>, n), do: walk(rest, n - 1 + arity)
  # LARGE_TUPLE_EXT
  defp walk(<<105, arity::32, rest::binary>>, n), do: walk(rest, n - 1 + arity)
  # LIST_EXT: elements plus one tail term
  defp walk(<<108, len::32, rest::binary>>, n), do: walk(rest, n + len)
  # MAP_EXT
  defp walk(<<116, arity::32, rest::binary>>, n), do: walk(rest, n - 1 + 2 * arity)

  # Compressed, funs, pids, ports, references, atom cache refs, LOCAL_EXT,
  # unknown tags and out-of-bounds lengths.
  defp walk(_rest, _n), do: false

  defp plain_atom?(tag, atom) when tag in [100, 115], do: byte_size(atom) <= 255
  defp plain_atom?(_tag, atom), do: String.valid?(atom) and String.length(atom) <= 255
end
