defmodule Portal.Catalog.BoardOrderTest do
  use ExUnit.Case, async: true
  alias Portal.Catalog.BoardOrder

  test "fourteen boards in the fixed order" do
    assert Enum.map(BoardOrder.boards(), & &1.name) ==
             ~w(host rpi rpi0 rpi2 rpi3 rpi3a bbb trellis rpi0_2 rpi4 rpi5 qemu_aarch64 mangopi_mq_pro x86_64)
  end

  test "cells read versioned keys, mark missing boards not built and ignore unknown systems" do
    cells =
      BoardOrder.cells(%{
        "nerves_system_rpi4@2.2.4" => "pass",
        "nerves_system_bbb@2.31.1" => :fail,
        "nerves_system_grisp2@1.0.0" => "pass",
        "forced@admin@unknown@" => "skipped"
      })

    assert length(cells) == 14
    assert Enum.find(cells, &(&1.name == "rpi4")).status == :pass
    assert Enum.find(cells, &(&1.name == "bbb")).status == :fail
    assert Enum.find(cells, &(&1.name == "rpi")).status == :not_built
    refute Enum.any?(cells, &(&1.name == "grisp2"))
  end

  test "group starts and tooltips" do
    cells = BoardOrder.cells(%{"nerves_system_rpi0" => "fail"})

    assert Enum.filter(cells, & &1.first_in_group?) |> Enum.map(& &1.name) ==
             ~w(rpi rpi0_2 mangopi_mq_pro x86_64)

    assert Enum.find(cells, &(&1.name == "rpi0")).tip == "rpi0 · arm32 · fails"
    assert hd(cells).tip == "host build · not built in this run"
  end

  # The tooltip names the group the way the grid header does ("rv", "x86"),
  # not by its atom ("riscv64", "x86_64").
  test "tooltips use the header's group labels" do
    cells =
      BoardOrder.cells(%{
        "nerves_system_mangopi_mq_pro" => "fail",
        "nerves_system_x86_64" => "pass"
      })

    assert Enum.find(cells, &(&1.name == "mangopi_mq_pro")).tip == "mangopi_mq_pro · rv · fails"
    assert Enum.find(cells, &(&1.name == "x86_64")).tip == "x86_64 · x86 · builds"
    assert Enum.find(cells, &(&1.name == "rpi4")).tip == "rpi4 · arm64 · not built in this run"
  end

  test "status_word/1 says what a status means, in the tooltip's words" do
    assert BoardOrder.status_word(:pass) == "builds"
    assert BoardOrder.status_word(:fail) == "fails"
    assert BoardOrder.status_word(:error) == "our build errored"
    assert BoardOrder.status_word(:skipped) == "skipped"
    assert BoardOrder.status_word(:unknown) == "not checked yet"
    assert BoardOrder.status_word(:not_built) == "not built in this run"
  end

  test "score counts Nerves boards that were built" do
    cells =
      BoardOrder.cells(%{
        "host" => "pass",
        "nerves_system_rpi4" => "pass",
        "nerves_system_bbb" => "fail",
        "nerves_system_rpi2" => "skipped"
      })

    assert BoardOrder.score(cells) == {1, 2}
  end

  test "groups span the right number of boards" do
    assert Enum.map(BoardOrder.groups(), &{&1.label, &1.size}) == [
             {"host", 1},
             {"arm32", 7},
             {"arm64", 4},
             {"rv", 1},
             {"x86", 1}
           ]
  end
end
