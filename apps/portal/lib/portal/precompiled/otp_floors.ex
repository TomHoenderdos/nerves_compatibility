defmodule Portal.Precompiled.OtpFloors do
  @moduledoc """
  The lowest OTP release, per major, whose compiler a precompiled build may
  come from: the patches of the OTP security release of 2026-12-09
  (27.3.4.21, 28.5.0.10, 29.2). That release fixed a compiler bug
  (CVE-2026-133560) whose faulty code stays in every module an affected
  compiler built, so only a build compiled at or above its major's floor is
  free of it.

  Signed into every batch as `otp_compiler_floors` (`Portal.Precompiled.Batches`,
  PRECOMPILED_API.md), a map of OTP major to version, so a client can refuse a
  build compiled below its major's floor (miss reason `toolchain_otp_compiler`)
  without a client release when a floor moves. A major the map does not name
  has no floor.

  `ops/test_otp_floor.py` holds the release builders and the toolchain images
  to the same table; change both together.
  """

  @floors %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}

  @doc "The floors, OTP major to the lowest OTP version of that major."
  @spec floors() :: %{String.t() => String.t()}
  def floors, do: @floors
end
