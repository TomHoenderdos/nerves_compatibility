defmodule NccWorker.Tracer.MixBase do
  @moduledoc """
  Per toolchain, the modules every way a user compiles a dependency has loaded by the
  earliest point package code runs: the evaluation of the first dependency's `mix.exs`.

  The lists are measured, not written by hand: `priv/mix_base/measure.exs` writes
  `priv/mix_base/<pair>.txt`, which is checked in and embedded at compile time (the
  worker is an escript and carries no `priv`). It measures `mix compile`,
  `mix deps.compile` and `Mix.install([dep])`, each with the shell's resolver and with
  Erlang's own (`ERL_INETRC` `{lookup, [file, dns]}`), because `inet_gethost_native`
  is not loaded on every user's machine. The list is their intersection. Livebook's
  runtime is not measured.

  `Version`, `Version.Parser`, `Version.Requirement`, `Kernel.Utils`, `List.Chars` and
  `List.Chars.BitString` are in the list because the Hex archive loads them before any
  Hex dependency's `mix.exs` is evaluated.

  The tracer does not trace a probe of a listed module that was loaded before it
  started (`NccWorker.Tracer`'s base list). A toolchain with no list has only the bare
  VM's modules.
  """

  @dir Path.expand("../../../priv/mix_base", __DIR__)
  @files Path.wildcard(Path.join(@dir, "*.txt"))
  for file <- @files, do: @external_resource(file)

  @lists Map.new(@files, fn file ->
           modules =
             file
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.reject(&String.starts_with?(&1, "#"))
             |> Enum.sort()

           {Path.basename(file, ".txt"), modules}
         end)

  @doc "The measured list of the toolchain `pair` (`\"1.20-29\"`), sorted; `[]` for one not measured."
  @spec modules(String.t()) :: [String.t()]
  def modules(pair) when is_binary(pair), do: Map.get(@lists, pair, [])

  @doc "The toolchain pair of an Elixir version and an OTP release: `1.20-29`."
  @spec pair(String.t(), String.t()) :: String.t()
  def pair(elixir_version, otp_release) do
    [major, minor | _] = String.split(elixir_version, [".", "-"])
    "#{major}.#{minor}-#{otp_release}"
  end
end
