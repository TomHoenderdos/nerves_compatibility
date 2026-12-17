defmodule Portal.Precompiled.Crc32cTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.Crc32c

  test "the Castagnoli check values" do
    assert Crc32c.checksum("123456789") == 0xE3069283
    assert Crc32c.checksum("") == 0
    assert Crc32c.checksum(:binary.copy(<<0>>, 32)) == 0x8A9136AA
    assert Crc32c.checksum(:binary.copy(<<0xFF>>, 32)) == 0x62A8AB43
    assert Crc32c.checksum(:binary.list_to_bin(Enum.to_list(0..31))) == 0x46DD794E
    assert Crc32c.checksum(:binary.list_to_bin(Enum.to_list(31..0//-1))) == 0x113FDB5C
  end
end
