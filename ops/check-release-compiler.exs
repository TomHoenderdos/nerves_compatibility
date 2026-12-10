# Fails unless every beam of a release was compiled by MIN_COMPILER or a
# compiler that descends from it in OTP's version tree (versions:compare/2,
# as Portal.Precompiled.OtpFloors.relation/2): the release's own modules, its
# dependencies' and Elixir's. Of the floor's own series only: a 10.0.x
# compiler (OTP 29 before 29.2) is no descendant of 9.0.6.5, and nor is 9.0.7,
# on another branch; neither is known to hold the fix.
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
    _ = parts!(min)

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
            if holds_fix?(version, min),
              do: [],
              else: [{Path.relative_to(beam, dir), version}]
        end
      end)

    enum = Enum.find(beams, &String.ends_with?(&1, "/Elixir.Enum.beam"))
    if enum == nil, do: fail("no Elixir.Enum.beam under #{dir}/lib")

    case below do
      [] ->
        IO.puts("compiler check: #{length(beams)} beams compiled by #{min} or a descendant (OTP's own left out)")

      list ->
        {shown, rest} = Enum.split(Enum.sort(list), 20)
        for {beam, v} <- shown, do: IO.puts(:stderr, "  #{beam}: compiler #{v}")
        if rest != [], do: IO.puts(:stderr, "  ... and #{length(rest)} more")

        fail(
          "#{length(list)} of #{length(beams)} beams were compiled by a compiler not known to hold #{min}"
        )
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

  # The floor itself or a descendant of it, of the floor's own series.
  defp holds_fix?(version, floor) do
    hd(parts!(version)) == hd(parts!(floor)) and
      relation(parts!(version), parts!(floor)) in [:same, :descendant]
  end

  # OTP's version tree (versions:compare/2): a normal version (at most three
  # parts) is read with its omitted trailing zeros put back.
  defp relation(a, b), do: cmp(normal(a), normal(b), length(a) <= 3, length(b) <= 3)

  defp normal(v) when length(v) < 3, do: v ++ List.duplicate(0, 3 - length(v))
  defp normal(v), do: v

  defp cmp([x | a], [x | b], an, bn), do: cmp(a, b, an, bn)
  defp cmp([], [], _an, _bn), do: :same
  defp cmp([], _b, _an, _bn), do: :ancestor
  defp cmp(_a, [], _an, _bn), do: :descendant

  defp cmp([x | a], [y | _], an, _bn) when x < y,
    do: if(an or a == [], do: :ancestor, else: :undefined)

  defp cmp([_ | _], [_ | b], _an, bn),
    do: if(bn or b == [], do: :descendant, else: :undefined)

  defp fail(message) do
    IO.puts(:stderr, "compiler check: " <> message)
    System.halt(1)
  end
end

CheckReleaseCompiler.main(System.argv())
