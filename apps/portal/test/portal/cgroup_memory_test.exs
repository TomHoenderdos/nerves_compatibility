defmodule Portal.CgroupMemoryTest do
  use ExUnit.Case, async: true

  alias Portal.CgroupMemory

  @mb 1_048_576

  # A fake `/proc/self/cgroup` and `/sys/fs/cgroup` naming one service cgroup
  # with the given files.
  defp fake(files, cgroup \\ "0::/system.slice/portal.service\n") do
    root = Path.join(System.tmp_dir!(), "cgm-#{System.unique_integer([:positive])}")
    dir = Path.join(root, "sys/system.slice/portal.service")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(root) end)
    File.write!(Path.join(root, "cgroup"), cgroup)
    Enum.each(files, fn {name, text} -> File.write!(Path.join(dir, name), text) end)
    [proc: Path.join(root, "cgroup"), sys: Path.join(root, "sys")]
  end

  defp stat(anon), do: "anon #{anon}\nfile #{900 * @mb}\nkernel 0\n"

  test "reads anon of memory.stat against memory.high" do
    opts =
      fake(%{
        "memory.high" => "#{1000 * @mb}\n",
        "memory.current" => "#{990 * @mb}\n",
        "memory.stat" => stat(100 * @mb)
      })

    assert CgroupMemory.usage(opts) == {100 * @mb, 1000 * @mb}
    assert CgroupMemory.room?(0.7, opts)
  end

  test "no room from the fraction of memory.high up" do
    opts = fake(%{"memory.high" => "#{1000 * @mb}\n", "memory.stat" => stat(700 * @mb)})

    refute CgroupMemory.room?(0.7, opts)
    assert CgroupMemory.room?(0.71, opts)
  end

  test "memory.current when memory.stat has no anon" do
    opts = fake(%{"memory.high" => "#{1000 * @mb}\n", "memory.current" => "#{800 * @mb}\n"})

    assert CgroupMemory.usage(opts) == {800 * @mb, 1000 * @mb}
    refute CgroupMemory.room?(0.7, opts)
  end

  test "no limit is room" do
    opts = fake(%{"memory.high" => "max\n", "memory.stat" => stat(10_000 * @mb)})

    assert CgroupMemory.usage(opts) == {10_000 * @mb, :max}
    assert CgroupMemory.room?(0.7, opts)
  end

  test "missing or unreadable files are room" do
    assert CgroupMemory.room?(0.7, proc: "/nonexistent/cgroup", sys: "/nonexistent")
    assert CgroupMemory.usage(fake(%{})) == :unknown
    assert CgroupMemory.room?(0.7, fake(%{}))
    assert CgroupMemory.room?(0.7, fake(%{"memory.high" => "garbage"}))

    # cgroup v1 only: no `0::` line.
    v1 = fake(%{"memory.high" => "1", "memory.current" => "9"}, "1:memory:/x\n")
    assert CgroupMemory.usage(v1) == :unknown
    assert CgroupMemory.room?(0.7, v1)
  end

  test "this host's own cgroup reads without raising" do
    assert CgroupMemory.usage() == :unknown or match?({_, _}, CgroupMemory.usage())
    assert is_boolean(CgroupMemory.room?(0.7))
  end
end
