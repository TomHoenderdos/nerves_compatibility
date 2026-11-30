defmodule NccWorker.TargetScanTest do
  use ExUnit.Case, async: true

  alias NccWorker.TargetScan

  # Design S24 A5(a): the path-only half of `scanned/3`, which the rule-2
  # scan asks before a file's size. The two must never disagree.
  @paths ~w(
    README.md docs/guide.markdown NOTES.txt notes.TXT LICENSE LICENSE.md LICENSE-APACHE
    mix.exs sub/mix.exs lib/a.ex lib/a.exs src/a.erl include/a.hrl src/a.app.src
    rebar.config rebar.config.script priv/x.json lib/a.eex Makefile c_src/x.c
  )

  test "skipped?/2 is exactly scanned/3 giving nil, for every path kind" do
    code = "defmodule A do\n  @t 1\nend\n"

    for path <- @paths, opts <- [[], [erlang: :runtime]] do
      assert TargetScan.skipped?(path, opts) == (TargetScan.scanned(path, code, opts) == nil),
             "#{path} #{inspect(opts)}"
    end
  end

  test "doc files are skipped always; Erlang sources only with erlang: :runtime" do
    for path <- ~w(README.md NOTES.txt LICENSE CHANGELOG.markdown) do
      assert TargetScan.skipped?(path, [])
      assert TargetScan.skipped?(path, erlang: :runtime)
    end

    for path <- ~w(src/a.erl include/a.hrl) do
      refute TargetScan.skipped?(path, [])
      assert TargetScan.skipped?(path, erlang: :runtime)
    end

    for path <- ~w(mix.exs lib/a.ex src/a.app.src rebar.config.script priv/x.json) do
      refute TargetScan.skipped?(path, [])
      refute TargetScan.skipped?(path, erlang: :runtime)
    end
  end
end
