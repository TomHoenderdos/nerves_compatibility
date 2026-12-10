defmodule Portal.Precompiled.OtpFloorsTest do
  # Reads the application's toolchain config, which other tests replace.
  use ExUnit.Case, async: false

  alias Portal.Precompiled.OtpFloors

  @ops_test Path.expand("../../../../../ops/test_otp_floor.py", __DIR__)
  @makefile Path.expand("../../../../../Makefile", __DIR__)

  test "the floors are the patches of the 2026-12-09 OTP security release" do
    assert OtpFloors.floors() == %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}
  end

  test "side/2 places a release of a major on one side of its floor" do
    assert OtpFloors.side("28.5.0.2", "28") == :before
    assert OtpFloors.side("28.5.0.10", "28") == :with
    assert OtpFloors.side("29.1.3", "29") == :before
    assert OtpFloors.side("29.2", "29") == :with
    assert OtpFloors.side("27.3.4.20", "27") == :before

    # Unknown: no release, a bare major, another major, not a version.
    for {v, major} <- [{nil, "28"}, {"28", "28"}, {"29.2", "28"}, {"x.y", "28"}, {28, "28"}],
        do: assert(OtpFloors.side(v, major) == :unknown, inspect(v))

    # OTP's version tree, not number order (review L-a; the client's
    # `OtpFloor.relation/2`): a later release on the fixed line holds the fix,
    # a release on another branch is unknown.
    for v <- ["29.2.1", "29.3", "29.2.0.1"], do: assert(OtpFloors.side(v, "29") == :with, v)
    for v <- ["28.5.0.11", "28.5.0.10.1"], do: assert(OtpFloors.side(v, "28") == :with, v)
    for v <- ["27.3.4.22"], do: assert(OtpFloors.side(v, "27") == :with, v)

    for v <- ["28.5", "28.4.2", "28.5.0", "28.0"],
        do: assert(OtpFloors.side(v, "28") == :before, v)

    for v <- ["29.1.3", "29.0"], do: assert(OtpFloors.side(v, "29") == :before, v)

    for {v, major} <- [
          {"28.5.1", "28"},
          {"28.6", "28"},
          {"28.5.1.3", "28"},
          {"27.3.5", "27"},
          {"27.4", "27"},
          {"27.3.3.9", "27"}
        ],
        do: assert(OtpFloors.side(v, major) == :unknown, v)

    # A major without a floor has one side.
    assert OtpFloors.side("26.2.5", "26") == :none
    assert OtpFloors.side(nil, "26") == :none

    # No major to place it in.
    assert OtpFloors.side("28.5.0.10", nil) == :unknown
    assert OtpFloors.side("28.5.0.10", 28) == :unknown
  end

  # The client's `relation/2` cases, version against version.
  test "relation/2 follows OTP's version tree" do
    for {a, b, r} <- [
          {"28.5.0.2", "28.5.0.10", :ancestor},
          {"28.5.0.10", "28.5.0.10", :same},
          {"28.5", "28.5.0", :same},
          {"28.5.1", "28.5.0.10", :undefined},
          {"28.5.0.10", "28.5.1", :undefined},
          {"29.3", "29.2", :descendant},
          {"29.1.3", "29.2", :ancestor},
          {"9.0.7", "9.0.6.5", :undefined},
          {"9.0.6.6", "9.0.6.5", :descendant},
          {"9.0.6", "9.0.6.5", :ancestor},
          {"x", "1.0", :undefined}
        ],
        do: assert(OtpFloors.relation(a, b) == r, "#{a} #{b}")
  end

  # ops/test_otp_floor.py holds the release builders and the toolchain
  # images to its own copy of the table.
  test "ops/test_otp_floor.py checks the same table" do
    [line] = Regex.run(~r/^FLOORS = (\{.*\})$/m, File.read!(@ops_test), capture: :all_but_first)
    assert JSON.decode!(line) == OtpFloors.floors()
  end

  # The 1.20/29 toolchain build and a full run's `pure_elixir` result share
  # one manifest key (Elixir minor and OTP major), so the toolchain image
  # installs the firmware image's Elixir patch: a newer one would raise the
  # patch floor its builds reach clients at (a client takes a build made on
  # x.y.N only on x.y.M >= N).
  test "every configured toolchain has an image in TOOLCHAIN_IMAGES, on its Elixir and OTP" do
    entries =
      Regex.scan(
        ~r/(ncc-worker:[\w.-]+)=hexpm\/erlang:([\d.]+)-[\w.-]+@sha256:[0-9a-f]{64}=v(\d+\.\d+\.\d+)-otp-(\d+)/,
        File.read!(@makefile),
        capture: :all_but_first
      )
      |> Map.new(fn [tag, otp, elixir, otp_major] -> {tag, {otp, elixir, otp_major}} end)

    worker = File.read!(Path.expand("../../../../ncc_worker/Dockerfile", __DIR__))

    [firmware_elixir] =
      Regex.run(~r{builds/elixir/v(\d+\.\d+\.\d+)-otp-29\.zip}, worker, capture: :all_but_first)

    for %{toolchain: toolchain, image: image} <-
          Application.fetch_env!(:portal, Portal.Toolchains)[:images] do
      assert {otp, elixir, otp_major} = Map.fetch!(entries, image)
      [minor, major] = String.split(toolchain, "/")
      assert String.starts_with?(elixir, minor <> ".")
      assert otp_major == major and hd(String.split(otp, ".")) == major
      if toolchain == "1.20/29", do: assert(elixir == firmware_elixir)
    end
  end
end
