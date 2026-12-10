defmodule Portal.Precompiled.OtpSideSqlTest do
  @moduledoc """
  Re-review L-c: the published-files SQL places an earlier build on a side
  of the compiler floor with `ncc_otp_side/3`, which must agree with
  `Portal.Precompiled.OtpFloors.side/2`, the manifest's, on every input.
  """
  use Portal.DataCase, async: true

  alias Portal.Precompiled.OtpFloors

  defp sql_side(release, major) do
    %{rows: [[side]]} =
      Repo.query!("SELECT ncc_otp_side($1, $2, #{Portal.Catalog.otp_floors_sql()})", [
        release,
        major
      ])

    String.to_existing_atom(side)
  end

  test "agrees with OtpFloors.side/2" do
    fixed = [
      {nil, "28"},
      {"28", "28"},
      {"28.5.0.10", nil},
      {"28.5.0.10", "x"},
      {"x.y", "28"},
      {"28.5.0.10", "28"},
      {"28.5.0.2", "28"},
      {"28.5.1", "28"},
      {"28.6", "28"},
      {"29.2", "28"},
      {"29.2.1", "29"},
      {"29.1.3", "29"},
      {"27.3.4.21", "27"},
      {"27.4", "27"},
      {"26.2.5", "26"},
      {nil, "26"},
      {"1234567.1", "28"}
    ]

    random =
      for major <- ~w(26 27 28 29), n <- 1..6, _ <- 1..60 do
        parts = for _ <- 1..n, do: Enum.random([0, 1, 2, 3, 4, 5, 9, 10, 11, 21, 22])
        {Enum.join([major | Enum.drop(parts, 1)], "."), major}
      end

    for {release, major} <- fixed ++ random do
      assert sql_side(release, major) == OtpFloors.side(release, major),
             "#{inspect(release)} #{inspect(major)}"
    end
  end
end
