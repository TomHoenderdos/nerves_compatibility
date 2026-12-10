defmodule Portal.Precompiled.OtpFloors do
  @moduledoc """
  The lowest OTP release, per major, whose compiler a precompiled build may
  come from: the patches of the OTP security release of 2026-12-09
  (27.3.4.21, 28.5.0.10, 29.2). That release fixed a compiler bug
  (CVE-2026-133560) whose faulty code stays in every module an affected
  compiler built, so only a build compiled at or above its major's floor is
  free of it.

  Signed into every batch as `otp_compiler_floors` (`Portal.Precompiled.Batches`,
  PRECOMPILED_API.md), a map of OTP major to version. Each is a boundary
  (the client ships these and takes a higher batch entry as one more): a
  client takes a build only when the release that compiled it
  (`build.otp_compiler`) is known to be on the user's own side of every
  boundary of the major, both directions, and an unknown side on either
  misses (`toolchain_otp_compiler`). So the manifest keeps one build per side
  (`side/2`). A major the map does not name has no boundary.

  `ops/test_otp_floor.py` holds the release builders and the toolchain images
  to the same table; change both together.
  """

  @floors %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}

  @doc "The floors, OTP major to the lowest OTP version of that major."
  @spec floors() :: %{String.t() => String.t()}
  def floors, do: @floors

  @doc """
  Which side of its major's floor `release` (the full OTP release that
  compiled a build, `28.5.0.10`) is on, for a build of OTP major `major`:
  `:before` or `:with` the fix in OTP's version tree (`relation/2`: the
  floor or a descendant of it is with it, an ancestor before it),
  `:unknown` when the order is undefined (a release on another branch,
  such as 28.5.1 or 28.6 against 28.5.0.10), when it is not a release of
  that major (nil, a bare major, another major, not a version) or the major
  is not one, and `:none` for a major without a floor, where every build is
  on one side.

  The client takes a build only when it is known to be on the user's own
  side of every floor of the major, so the manifest keeps one build per
  side where it keeps one per key, and a build of unknown side serves no
  client on a major with a floor.
  """
  @spec side(term(), term()) :: :before | :with | :unknown | :none
  def side(release, major) when is_binary(major) do
    cond do
      not Regex.match?(~r/\A\d{1,4}\z/, major) -> :unknown
      floor = Map.get(@floors, major) -> side_of(release, major, floor)
      true -> :none
    end
  end

  def side(_release, _major), do: :unknown

  defp side_of(release, major, floor) when is_binary(release) do
    with true <- Regex.match?(~r/\A\d{1,4}(\.\d{1,6}){1,5}\z/, release),
         [^major | _] <- String.split(release, ".") do
      case relation(release, floor) do
        r when r in [:same, :descendant] -> :with
        :ancestor -> :before
        :undefined -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp side_of(_release, _major, _floor), do: :unknown

  @doc """
  How version `a` relates to version `b` in OTP's version tree, as OTP's
  `versions:compare/2` defines it (OTP's "Versions" guide, "Order of
  Versions"), and as the client's `Precompiled.OtpFloor.relation/2` reads
  it: `:same`, `:ancestor` (`b` holds every change of `a`), `:descendant`, or
  `:undefined` (another branch, or a value that is no version). A normal
  version (at most three parts) is read with its omitted trailing zeros put
  back. So 29.3 and 28.5.0.11 descend from their floors, while 28.5.1 and
  28.6 are on another branch than 28.5.0.10, and not known to hold its fix.
  """
  @spec relation(term(), term()) :: :same | :ancestor | :descendant | :undefined
  def relation(a, b) do
    with {:ok, a} <- tree_parts(a),
         {:ok, b} <- tree_parts(b) do
      cmp(normal(a), normal(b), length(a) <= 3, length(b) <= 3)
    else
      _ -> :undefined
    end
  end

  defp tree_parts(v) when is_binary(v) do
    if v =~ ~r/\A\d{1,6}(\.\d{1,6}){0,7}\z/,
      do: {:ok, v |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: :error
  end

  defp tree_parts(_v), do: :error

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
end
