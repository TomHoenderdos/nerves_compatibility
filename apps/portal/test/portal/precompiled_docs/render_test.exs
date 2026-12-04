defmodule Portal.PrecompiledDocs.RenderTest do
  use ExUnit.Case, async: true

  alias Portal.PrecompiledDocs.Render

  @version "0.10.6"
  @github "https://github.com/TomHoenderdos/elixir_precompiled"
  @fixtures Path.expand("../../fixtures/precompiled_docs/0.10.6", __DIR__)
  @slugs ~w(readme setup nerves device configuration matching trust troubleshooting limitations changelog)

  @tags ~w(p h1 h2 h3 h4 h5 h6 ul ol li blockquote pre code em strong del a table thead tbody tr th td hr br div span)

  defp page(markdown, slug \\ "setup"), do: Render.page(markdown, slug, @version, @github)

  defp html(markdown, slug \\ "setup") do
    markdown |> page(slug) |> Map.fetch!(:html) |> Phoenix.HTML.safe_to_string()
  end

  defp fixture("readme"), do: File.read!(Path.join(@fixtures, "README.md"))
  defp fixture("changelog"), do: File.read!(Path.join(@fixtures, "CHANGELOG.md"))
  defp fixture(slug), do: File.read!(Path.join([@fixtures, "guides", slug <> ".md"]))

  defp hrefs(html), do: for([_, href] <- Regex.scan(~r/ href="([^"]*)"/, html), do: href)
  defp ids(html), do: for([_, id] <- Regex.scan(~r/ id="([^"]*)"/, html), do: id)

  # Parses the output as a browser would and checks every element and
  # attribute against the allow-list, so nothing slips through as markup.
  defp assert_allow_listed(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.to_tree() |> Enum.each(&assert_node/1)
  end

  defp assert_node(text) when is_binary(text), do: :ok
  defp assert_node({:comment, _} = node), do: flunk("comment emitted: #{inspect(node)}")

  defp assert_node({tag, attrs, children}) do
    assert tag in @tags, "tag <#{tag}> emitted"
    Enum.each(attrs, fn {name, value} -> assert_attr(tag, name, value) end)
    Enum.each(children, &assert_node/1)
  end

  defp assert_attr("a", "href", href),
    do: assert(href =~ ~r{\A(#|/precompiled/docs(/|#|\z)|https?://)}, "href #{inspect(href)}")

  defp assert_attr("a", "rel", rel), do: assert(rel == "noopener noreferrer")
  defp assert_attr(tag, "id", _) when tag in ~w(h1 h2 h3 h4 h5 h6), do: :ok

  defp assert_attr(tag, "class", class) when tag in ~w(th td),
    do: assert(class =~ ~r/\An-doc-(left|center|right)\z/)

  defp assert_attr("div", "class", class), do: assert(class == "doc-code")

  defp assert_attr("code", "class", class),
    do: assert(class in ["makeup elixir", "makeup erlang"])

  defp assert_attr("span", "class", class), do: assert(class =~ ~r/\A[a-z0-9_ -]+\z/)
  defp assert_attr("span", "data-group-id", _), do: :ok
  defp assert_attr(tag, name, value), do: flunk("attribute #{name}=#{inspect(value)} on <#{tag}>")

  defp assert_inert(html) do
    refute html =~ ~r/<script/i
    refute html =~ ~r/<[a-z][^>]*\son[a-z]+\s*=/i
    refute html =~ ~r/href\s*=\s*["']?\s*(javascript|data|vbscript)\s*:/i
    assert_allow_listed(html)
  end

  describe "a hostile release" do
    @hostile [
      {"script block", "<script>alert(1)</script>", "&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"inline script", "text <script>alert(1)</script> more",
       "text &lt;script&gt;alert(1)&lt;/script&gt; more"},
      {"img onerror block", "<img src=x onerror=alert(1)>",
       "&lt;img src=&quot;x&quot; onerror=&quot;alert(1)&quot;&gt;"},
      {"inline img onerror", "a <img src=x onerror=alert(1)> b",
       "a &lt;img src=x onerror=alert(1)&gt; b"},
      {"div onmouseover", ~s[<div onmouseover="alert(1)">hover</div>],
       "&lt;div onmouseover=&quot;alert(1)&quot;&gt;hover&lt;/div&gt;"},
      {"multi-line html block", "<div>\n<script>alert(1)</script>\n</div>",
       "&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"raw a with javascript", ~s[<a href="javascript:alert(1)">x</a>],
       "&lt;a href=&quot;javascript:alert(1)&quot;&gt;x&lt;/a&gt;"},
      {"svg onload", "<svg onload=alert(1)>", "&lt;svg onload=&quot;alert(1)&quot;&gt;"},
      {"style block", "<style>body{display:none}</style>",
       "&lt;style&gt;body{display:none}&lt;/style&gt;"},
      {"iframe", ~s(<iframe src="https://evil.example"></iframe>),
       "&lt;iframe src=&quot;https://evil.example&quot;&gt;&lt;/iframe&gt;"},
      {"script inside a list", "- item\n\n  <script>alert(1)</script>\n- next",
       "&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"script inside a blockquote", "> quote <script>alert(1)</script>",
       "quote &lt;script&gt;alert(1)&lt;/script&gt;"},
      {"elixir fence closing the code tag",
       ~s[```elixir\nx = "</code><script>alert(1)</script>"\n</code><img src=x onerror=alert(1)>\n```],
       "&lt;/code&gt;&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"erlang fence closing the code tag", "```erlang\n%% </code><script>alert(1)</script>\n```",
       "&lt;/code&gt;&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"plain fence closing the code tag", "```\n</code><script>alert(1)</script>\n```",
       "&lt;/code&gt;&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"indented code closing the code tag", "    </code><script>alert(1)</script>",
       "&lt;/code&gt;&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"inline code", "`</code><script>alert(1)</script>`",
       "<code>&lt;/code&gt;&lt;script&gt;alert(1)&lt;/script&gt;</code>"},
      {"heading text", "## <script>alert(1)</script>",
       "&lt;script&gt;alert(1)&lt;/script&gt;</h2>"},
      {"IAL attributes",
       ~s[## Part{: onmouseover="alert(1)" style="x"}\n\npara\n{: onclick="alert(1)"}], "para"},
      {"table cell", "| a |\n|---|\n| <script>alert(1)</script> |",
       "&lt;script&gt;alert(1)&lt;/script&gt;"},
      {"comment", "<!-- <script>alert(1)</script> -->\n\nafter", "after"}
    ]

    for {name, markdown, expected} <- @hostile do
      test "#{name} renders inert text" do
        html = html(unquote(markdown))
        assert_inert(html)
        assert html =~ unquote(expected)
      end
    end

    @bad_hrefs [
      "javascript:alert(1)",
      "JavaScript:alert(1)",
      "JAVASCRIPT:alert(1)",
      " javascript:alert(1)",
      "\tjavascript:alert(1)",
      "<javascript:alert(1)>",
      "java\nscript:alert(1)",
      "\u0001javascript:alert(1)",
      "data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==",
      " DATA:text/html,hi",
      "vbscript:msgbox(1)",
      "VBScript:msgbox(1)",
      "file:///etc/passwd",
      "mailto:someone@example.com"
    ]

    for href <- @bad_hrefs do
      test "a #{inspect(href)} link keeps only its text" do
        html = html("[click me](#{unquote(href)})")
        assert_inert(html)
        refute html =~ "<a"
        assert html =~ "click me"
      end
    end

    # EarmarkParser turns NUL into U+FFFD, so no scheme is left and the
    # target is a path in the source on GitHub.
    test "a NUL inside javascript: leaves no scheme" do
      html = html("[click me](java\u0000script:alert(1))")
      assert_inert(html)
      assert [href] = hrefs_decoded(html)
      assert String.starts_with?(href, @github <> "/blob/v0.10.6/java")
    end

    test "a reference-style javascript: link keeps only its text" do
      html = html("[click me][r]\n\n[r]: javascript:alert(1)")
      assert_inert(html)
      refute html =~ "<a"
      assert html =~ "click me"
    end

    test "an image is dropped whatever its source" do
      html = html("![x](javascript:alert(1)) and ![y](https://evil.example/t.png)")
      assert_inert(html)
      refute html =~ "<img"
      refute html =~ "evil.example"
    end

    test "an attribute-breaking URL stays inside the href" do
      html = html(~s{[x](https://example.com/"onmouseover="alert(1))})
      assert_inert(html)
      assert ~s[https://example.com/"onmouseover="alert(1)] in hrefs_decoded(html)
    end

    test "an attribute-breaking fragment stays inside the href" do
      html = html(~s{[x](#a"onmouseover="alert(1))})
      assert_inert(html)
    end
  end

  defp hrefs_decoded(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("a")
    |> LazyHTML.attribute("href")
  end

  describe "links" do
    test "an internal fragment stays as it is (device.md)" do
      html =
        html(
          ~s{instead (see [The cache](#the-cache)). Documents are the root, the batch,},
          "device"
        )

      assert html =~ ~s(<a href="#the-cache">The cache</a>)
    end

    test "guide links become portal paths and keep their fragment" do
      html =
        html(
          "needs ([What matches](matching.md#the-fine-print)). The exact version\n" <>
            "CA certificates of its own (see [CA certificates](trust.md#ca-certificates)):\n" <>
            "| `:deadline_seconds` | as on the host | See [Configuration](configuration.md). |",
          "device"
        )

      assert html =~ ~s(<a href="/precompiled/docs/matching#the-fine-print">What matches</a>)
      assert html =~ ~s(<a href="/precompiled/docs/trust#ca-certificates">CA certificates</a>)
      assert html =~ ~s(<a href="/precompiled/docs/configuration">Configuration</a>)
    end

    test "README, CHANGELOG and guides/ paths map to the portal pages" do
      hrefs =
        hrefs(
          html(
            "[a](README.md) [b](CHANGELOG.md#v0-10-6-2026-11-30) [c](guides/setup.md) " <>
              "[d](../guides/setup.md#ci) [e](./nerves.md) [f](../README.md)"
          )
        )

      assert hrefs == [
               "/precompiled/docs",
               "/precompiled/docs/changelog#v0-10-6-2026-11-30",
               "/precompiled/docs/setup",
               "/precompiled/docs/setup#ci",
               "/precompiled/docs/nerves",
               "/precompiled/docs"
             ]
    end

    test "HexDocs links to the guides become portal paths (README.md)" do
      html =
        html(
          "[Configuration](https://hexdocs.pm/precompiled/configuration.html)).\n" <>
            "[a](https://hexdocs.pm/precompiled/device.html#the-cache) " <>
            "[b](https://hexdocs.pm/precompiled/0.10.6/trust.html#batch-checks) " <>
            "[c](https://hexdocs.pm/precompiled/readme.html) " <>
            "[d](https://hexdocs.pm/precompiled/changelog.html)",
          "readme"
        )

      assert hrefs(html) == [
               "/precompiled/docs/configuration",
               "/precompiled/docs/device#the-cache",
               "/precompiled/docs/trust#batch-checks",
               "/precompiled/docs",
               "/precompiled/docs/changelog"
             ]
    end

    test "other HexDocs pages and other sites stay external with rel" do
      html =
        html(
          "[`mix phx.server`](https://hexdocs.pm/phoenix/Mix.Tasks.Phx.Server.html) and " <>
            "[mix_install](https://hexdocs.pm/precompiled/Precompiled.html#mix_install/2) " <>
            "[TUF](https://theupdateframework.io)",
          "readme"
        )

      assert html =~
               ~s(<a href="https://hexdocs.pm/phoenix/Mix.Tasks.Phx.Server.html" rel="noopener noreferrer"><code>mix phx.server</code></a>)

      assert html =~
               ~s(<a href="https://hexdocs.pm/precompiled/Precompiled.html#mix_install/2" rel="noopener noreferrer">mix_install</a>)

      assert html =~ ~s(<a href="https://theupdateframework.io" rel="noopener noreferrer">TUF</a>)
    end

    test "other relative paths point at the source on GitHub at the version" do
      hrefs =
        hrefs(
          html("[a](lib/x.ex) [b](LICENSE) [c](../LICENSE#L3) [d](CONTRIBUTING.md) [e](nope.md)")
        )

      blob = @github <> "/blob/v0.10.6/"

      assert hrefs == [
               blob <> "lib/x.ex",
               blob <> "LICENSE",
               blob <> "LICENSE#L3",
               blob <> "CONTRIBUTING.md",
               blob <> "nope.md"
             ]
    end

    test "a link with no text is dropped" do
      refute html("[](https://example.com) text") =~ "<a"
    end
  end

  describe "README" do
    test "the badges disappear and the h1 becomes the title" do
      page = page(fixture("readme"), "readme")
      html = Phoenix.HTML.safe_to_string(page.html)

      assert page.title == "Precompiled"
      refute html =~ "<h1"
      refute html =~ "<img"
      refute html =~ "img.shields.io"
      refute html =~ "badge"
      refute html =~ "actions/workflows/ci.yml"
      refute html =~ ~r{<p>\s*</p>}
      assert html =~ ~r{\A<p>Install signed, verified precompiled builds}
    end
  end

  describe "headings" do
    test "matching.md: title, ids and the h2 toc" do
      page = page(fixture("matching"), "matching")
      html = Phoenix.HTML.safe_to_string(page.html)

      assert page.title == "What matches"
      refute html =~ "<h1"
      assert html =~ ~s(<h3 id="the-fine-print">The fine print</h3>)

      assert page.toc == [
               %{
                 id: "which-dependencies-are-considered",
                 text: "Which dependencies are considered"
               },
               %{id: "the-rules", text: "The rules"},
               %{id: "when-several-builds-match", text: "When several builds match"},
               %{id: "every-run-checks-again", text: "Every run checks again"},
               %{id: "host-native-builds-opt-in", text: "Host-native builds (opt-in)"},
               %{
                 id: "foreign-priv-builds-kino-js-writers",
                 text: "Foreign priv builds (Kino.JS writers)"
               },
               %{
                 id: "relocated-builds-paths-in-the-beams",
                 text: "Relocated builds (paths in the beams)"
               },
               %{id: "on-a-device", text: "On a device"},
               %{id: "when-nothing-matches", text: "When nothing matches"}
             ]

      for %{id: id} <- page.toc, do: assert(html =~ ~s(<h2 id="#{id}">))
    end

    test "duplicate headings get -1, -2" do
      page = page("## Setup\n\n### Setup\n\n## Setup\n\n## Mix.install & `Precompiled.Host`")

      assert ids(Phoenix.HTML.safe_to_string(page.html)) ==
               ["setup", "setup-1", "setup-2", "mix-install-precompiled-host"]

      assert Enum.map(page.toc, & &1.id) == ["setup", "setup-2", "mix-install-precompiled-host"]
      assert List.last(page.toc).text == "Mix.install & Precompiled.Host"
    end

    test "without an h1 the title is the slug title-cased" do
      page = page("Some text.\n\n## Part", "troubleshooting")
      assert page.title == "Troubleshooting"
      assert Phoenix.HTML.safe_to_string(page.html) =~ "<p>Some text.</p>"
    end

    test "every internal #fragment link in the fixtures points at an id on its target page" do
      pages = Map.new(@slugs, fn slug -> {slug, html(fixture(slug), slug)} end)
      ids = Map.new(pages, fn {slug, html} -> {slug, ids(html)} end)

      links =
        for {from, html} <- pages,
            href <- hrefs(html),
            target = internal(from, href),
            target != nil,
            do: {from, href, target}

      assert Enum.count(links, fn {_, _, {_, fragment}} -> fragment end) > 20

      for {from, href, {to, fragment}} <- links do
        assert to in @slugs, "#{from}: #{href} points at an unknown page"

        if fragment do
          assert fragment in Map.fetch!(ids, to), "#{from}: #{href} has no target id"
        end
      end
    end
  end

  defp internal(from, "#" <> fragment), do: {from, fragment}

  defp internal(_from, "/precompiled/docs" <> rest) do
    {path, fragment} =
      case String.split(rest, "#", parts: 2) do
        [path, fragment] -> {path, fragment}
        [path] -> {path, nil}
      end

    case path do
      "" -> {"readme", fragment}
      "/" <> slug -> {slug, fragment}
    end
  end

  defp internal(_from, _href), do: nil

  describe "API references" do
    test "a backticked module or function links to HexDocs at the version" do
      html =
        html(
          "`Precompiled.Host.install/2`, `Precompiled.Host`, `Precompiled.clean/0` and `Precompiled`"
        )

      docs = "https://hexdocs.pm/precompiled/0.10.6/"

      assert html =~
               ~s(<a href="#{docs}Precompiled.Host.html#install/2" rel="noopener noreferrer"><code>Precompiled.Host.install/2</code></a>)

      assert html =~
               ~s(<a href="#{docs}Precompiled.Host.html" rel="noopener noreferrer"><code>Precompiled.Host</code></a>)

      assert html =~
               ~s(<a href="#{docs}Precompiled.html#clean/0" rel="noopener noreferrer"><code>Precompiled.clean/0</code></a>)

      assert html =~
               ~s(<a href="#{docs}Precompiled.html" rel="noopener noreferrer"><code>Precompiled</code></a>)
    end

    test "other inline code is not linked" do
      html =
        html(
          "`Precompiled.Host.install(deps)` `MyApp.Precompiled` `mix precompiled.clean` " <>
            "`Precompiled.Host.install/two` `precompiled`"
        )

      refute html =~ "<a"
    end

    test "a reference inside a link is not linked again" do
      html = html("[`Precompiled.Host`](https://example.com)")

      assert html =~
               ~s(<a href="https://example.com" rel="noopener noreferrer"><code>Precompiled.Host</code></a>)

      assert length(Regex.scan(~r/<a /, html)) == 1
    end
  end

  describe "code blocks" do
    test "an Elixir block is highlighted with Makeup" do
      html = html("```elixir\ndefmodule Foo do\n  def bar, do: :ok\nend\n```")

      assert html =~
               ~s(<div class="doc-code"><span class="doc-code__lang">elixir</span><pre><code class="makeup elixir">)

      assert html =~ ~r{<span class="[a-z0-9]+">defmodule</span>}
      assert html =~ "</code></pre></div>"
      assert_inert(html)
    end

    test "iex and erlang blocks use their lexers" do
      assert html("```iex\niex> 1 + 1\n```") =~
               ~s(<span class="doc-code__lang">iex</span><pre><code class="makeup elixir">)

      assert html("```erlang\n-module(x).\n```") =~
               ~s(<span class="doc-code__lang">erlang</span><pre><code class="makeup erlang">)
    end

    test "a shell block stays plain and escaped" do
      html = html(~s(```shell\nmix deps.get && echo "<b>done</b>"\n```))

      assert html ==
               ~s(<div class="doc-code"><span class="doc-code__lang">shell</span><pre><code>) <>
                 "mix deps.get &amp;&amp; echo &quot;&lt;b&gt;done&lt;/b&gt;&quot;</code></pre></div>"
    end

    test "a block without a language has no label" do
      assert html("```\nmix test\n```") ==
               ~s(<div class="doc-code"><pre><code>mix test</code></pre></div>)
    end
  end

  test "table cell alignment becomes a class" do
    html = html("| a | b | c |\n|:--|:-:|--:|\n| 1 | 2 | 3 |")

    assert html =~
             ~s(<th class="n-doc-left">a</th><th class="n-doc-center">b</th><th class="n-doc-right">c</th>)

    assert html =~ ~s(<td class="n-doc-left">1</td>)
    refute html =~ "style"
    assert_inert(html)
  end

  test "all ten fixture files render, inert and allow-listed" do
    titles =
      Map.new(@slugs, fn slug ->
        page = page(fixture(slug), slug)
        assert {:safe, html} = page.html
        assert is_binary(html)
        assert_inert(html)
        assert page.toc != []
        {slug, page.title}
      end)

    assert titles == %{
             "readme" => "Precompiled",
             "setup" => "Setup",
             "nerves" => "Nerves",
             "device" => "On a device",
             "configuration" => "Configuration",
             "matching" => "What matches",
             "trust" => "Trust",
             "troubleshooting" => "Troubleshooting",
             "limitations" => "Known limitations",
             "changelog" => "Changelog"
           }
  end
end
