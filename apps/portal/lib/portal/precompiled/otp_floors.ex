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
  `:before` or `:with` the fix, `:unknown` when it is not a release of that
  major (nil, a bare major, another major, not a version) or the major is
  not one, and `:none` for a major without a floor, where every build is on
  one side.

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
         [^major | _] = parts <- String.split(release, ".") do
      if compare(Enum.map(parts, &String.to_integer/1), parts(floor)) == :lt,
        do: :before,
        else: :with
    else
      _ -> :unknown
    end
  end

  defp side_of(_release, _major, _floor), do: :unknown

  defp parts(v), do: v |> String.split(".") |> Enum.map(&String.to_integer/1)

  defp compare(a, b) do
    n = max(length(a), length(b))
    pad = fn l -> l ++ List.duplicate(0, n - length(l)) end
    if pad.(a) < pad.(b), do: :lt, else: :ge
  end
end
