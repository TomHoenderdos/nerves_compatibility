# Fails unless every beam of a release was compiled by a compiler at or above
# MIN_COMPILER: the release's own modules, its dependencies' and Elixir's.
# The 2026-12-09 OTP security release fixed the compiler (CVE-2026-133560),
# and a module an affected compiler built keeps the faulty code until it is
# compiled again, so a release built on a fixed OTP with a prebuilt Elixir
# still ships Elixir's own modules from the old compiler. Fixed compiler
# versions: 8.6.1.9 (OTP 27.3.4.21), 9.0.6.5 (OTP 28.5.0.10), 10.0.9 (OTP 29.2).
#
# Usage: elixir ops/check-release-compiler.exs RELEASE_DIR MIN_COMPILER
#
# Run on the OTP the release was built with. OTP's own applications (each
# `<app>-<vsn>` directory this OTP installs under `code:root_dir()/lib`) are
# left out: OTP's build compiles them with its bootstrap compiler (OTP
# 28.5.0.10's record compiler 9.0.4), and only a new OTP release changes them.

defmodule CheckReleaseCompiler do
  def main([dir, min]) do
    floor = parts!(min)

    otp_apps =
      [to_string(:code.root_dir()), "lib", "*"]
      |> Path.join()
      |> Path.wildcard()
      |> MapSet.new(&Path.basename/1)

    beams =
      [dir, "lib", "*", "ebin", "*.beam"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.reject(
        &MapSet.member?(otp_apps, &1 |> Path.dirname() |> Path.dirname() |> Path.basename())
      )

    if beams == [] do
      fail("no beams under #{dir}/lib")
    end

    # A beam without a compiler record (stripped of its CInf chunk) is
    # unknown, and unknown fails: the release must keep CInf (mix.exs,
    # `strip_beams: [keep: ["CInf"]]`).
    below =
      Enum.flat_map(beams, fn beam ->
        case compiler(beam) do
          nil ->
            [{Path.relative_to(beam, dir), "unknown"}]

          version ->
            if compare(parts!(version), floor) == :lt,
              do: [{Path.relative_to(beam, dir), version}],
              else: []
        end
      end)

    enum = Enum.find(beams, &String.ends_with?(&1, "/Elixir.Enum.beam"))
    if enum == nil, do: fail("no Elixir.Enum.beam under #{dir}/lib")

    case below do
      [] ->
        IO.puts("compiler check: #{length(beams)} beams at or above #{min} (OTP's own left out)")

      list ->
        {shown, rest} = Enum.split(Enum.sort(list), 20)
        for {beam, v} <- shown, do: IO.puts(:stderr, "  #{beam}: compiler #{v}")
        if rest != [], do: IO.puts(:stderr, "  ... and #{length(rest)} more")
        fail("#{length(list)} of #{length(beams)} beams were compiled below #{min}")
    end
  end

  def main(_), do: fail("usage: check-release-compiler.exs RELEASE_DIR MIN_COMPILER")

  defp compiler(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:compile_info]) do
      {:ok, {_, [compile_info: info]}} ->
        case Keyword.get(info, :version) do
          v when is_list(v) -> List.to_string(v)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parts!(v) do
    if v =~ ~r/\A\d+(\.\d+)*\z/,
      do: v |> String.split(".") |> Enum.map(&String.to_integer/1),
      else: fail("not a version: #{inspect(v)}")
  end

  defp compare(a, b) do
    n = max(length(a), length(b))
    pad = fn l -> l ++ List.duplicate(0, n - length(l)) end

    cond do
      pad.(a) < pad.(b) -> :lt
      pad.(a) > pad.(b) -> :gt
      true -> :eq
    end
  end

  defp fail(message) do
    IO.puts(:stderr, "compiler check: " <> message)
    System.halt(1)
  end
end

CheckReleaseCompiler.main(System.argv())
