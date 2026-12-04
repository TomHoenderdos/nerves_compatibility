defmodule Portal.PrecompiledDocs.Render do
  @moduledoc """
  Renders one Markdown file of the `precompiled` Hex package as HTML.

  Whoever can publish the package controls the Markdown, and the HTML is
  served on the portal origin, where admin sessions live (see SECURITY.md).
  So the HTML is built here from EarmarkParser's AST, never taken from a
  Markdown renderer: every text and attribute value is escaped, only the
  tags and attributes this module writes are emitted, raw HTML shows as
  text, and a link keeps only a `#`, relative, `http` or `https` target.

  Heading ids follow ExDoc (`h2` and `h3`, the same id rule and the same
  `-1`, `-2` for duplicates), so HexDocs anchors resolve here too.
  """

  @type page :: %{
          title: String.t(),
          html: Phoenix.HTML.safe(),
          toc: [%{id: String.t(), text: String.t()}]
        }

  @guides Portal.PrecompiledDocs.Source.slugs() -- ["readme", "changelog"]
  @docs "/precompiled/docs"
  @hexdocs "https://hexdocs.pm/precompiled/"

  @tags ~w(p h1 h2 h3 h4 h5 h6 ul ol li blockquote pre code em strong del a table thead tbody tr th td hr br)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  @id_headings ~w(h2 h3)
  @html_void ~w(area base br col embed hr img input link meta source track wbr)

  @align %{
    "text-align: left;" => "n-doc-left",
    "text-align: center;" => "n-doc-center",
    "text-align: right;" => "n-doc-right"
  }

  @elixir {Makeup.Lexers.ElixirLexer, "elixir"}
  @erlang {Makeup.Lexers.ErlangLexer, "erlang"}
  @lexers %{
    "elixir" => @elixir,
    "ex" => @elixir,
    "exs" => @elixir,
    "iex" => @elixir,
    "erlang" => @erlang,
    "erl" => @erlang
  }

  @function_ref ~r/\A(Precompiled(?:\.[A-Z][A-Za-z0-9_]*)*)\.([a-z_][A-Za-z0-9_]*[?!]?)\/(\d+)\z/
  @module_ref ~r/\APrecompiled(?:\.[A-Z][A-Za-z0-9_]*)*\z/

  @doc """
  `markdown` as the page `slug` of release `version`, with relative links
  to other files pointing at `github` at the release's tag.

  It can raise (inside EarmarkParser) and can run for minutes on hostile
  Markdown, and Makeup's output can be many times its input, so a caller
  must isolate it: `Portal.PrecompiledDocs` renders each page in its own
  process under a heap cap and a deadline.
  """
  @spec page(String.t(), String.t(), String.t(), String.t()) :: page()
  def page(markdown, slug, version, github) do
    {_status, ast, _messages} = EarmarkParser.as_ast(markdown, gfm: true)
    {title, ast} = take_title(ast)
    {ast, _seen} = put_ids(ast, %{})
    ctx = %{version: version, github: github, in_link: false}

    %{
      title: if(title in [nil, ""], do: title_case(slug), else: title),
      html: {:safe, IO.iodata_to_binary(render(ast, ctx))},
      toc: toc(ast)
    }
  end

  ## Title, ids and table of contents

  defp take_title(ast) do
    case Enum.split_while(ast, &(not title?(&1))) do
      {before, [{_, _, children, _} | rest]} -> {text(children), before ++ rest}
      {_, []} -> {nil, ast}
    end
  end

  defp title?({"h1", _, _, meta}), do: not match?(%{verbatim: true}, meta)
  defp title?(_node), do: false

  defp title_case(slug) do
    slug |> String.split(["-", "_"], trim: true) |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp put_ids(nodes, seen) when is_list(nodes), do: Enum.map_reduce(nodes, seen, &put_ids/2)
  defp put_ids({_, _, _, %{verbatim: true}} = node, seen), do: {node, seen}

  defp put_ids({tag, attrs, children, meta}, seen) when is_binary(tag) do
    {children, seen} = put_ids(children, seen)

    with true <- tag in @id_headings,
         base when base != "" <- heading_id(text(children)) do
      count = Map.get(seen, base, 0)
      id = if count == 0, do: base, else: "#{base}-#{count}"
      {{tag, attrs, children, Map.put(meta, :heading_id, id)}, Map.put(seen, base, count + 1)}
    else
      _ -> {{tag, attrs, children, meta}, seen}
    end
  end

  defp put_ids(node, seen), do: {node, seen}

  defp heading_id(text) do
    text
    |> String.replace(~r/&#\d+;/, "")
    |> String.replace(~r/&[A-Za-z0-9]+;/, "")
    |> String.replace(~r/\W+/u, "-")
    |> String.trim("-")
    |> String.downcase()
  end

  defp toc(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &toc/1)
  defp toc({"h2", _, children, %{heading_id: id}}), do: [%{id: id, text: text(children)}]
  defp toc({_, _, _, %{verbatim: true}}), do: []
  defp toc({tag, _, children, _}) when is_binary(tag), do: toc(children)
  defp toc(_node), do: []

  defp text(ast), do: ast |> plain() |> String.trim()

  defp plain(text) when is_binary(text), do: text
  defp plain(nodes) when is_list(nodes), do: Enum.map_join(nodes, &plain/1)
  defp plain({tag, _, children, _}) when is_binary(tag), do: plain(children)
  defp plain(_node), do: ""

  ## HTML

  defp render(nodes, ctx) when is_list(nodes), do: Enum.map(nodes, &render(&1, ctx))
  defp render(text, _ctx) when is_binary(text), do: escape(text)

  defp render({tag, _, _, %{verbatim: true}} = node, _ctx) when is_binary(tag),
    do: ["<p>", escape(source(node)), "</p>"]

  defp render({"img", _, _, _}, _ctx), do: []
  defp render({"a", attrs, children, _}, ctx), do: link(attrs, children, ctx)

  defp render({"pre", _, [{"code", attrs, code, _}], _}, _ctx),
    do: code_block(language(attrs), plain(code))

  defp render({"code", _, code, _}, ctx), do: inline_code(plain(code), ctx)

  defp render({"p", _, children, _}, ctx) do
    inner = render(children, ctx)
    if blank?(inner), do: [], else: ["<p>", inner, "</p>"]
  end

  defp render({tag, _, children, meta}, ctx) when tag in @headings,
    do: ["<", tag, id_attr(meta), ">", render(children, ctx), "</", tag, ">"]

  defp render({tag, attrs, children, _}, ctx) when tag in ~w(th td),
    do: ["<", tag, align(attrs), ">", render(children, ctx), "</", tag, ">"]

  defp render({tag, _, _, _}, _ctx) when tag in ~w(hr br), do: ["<", tag, ">"]

  defp render({tag, _, children, _}, ctx) when tag in @tags,
    do: ["<", tag, ">", render(children, ctx), "</", tag, ">"]

  defp render({tag, _, children, _}, ctx) when is_binary(tag), do: render(children, ctx)
  defp render(_node, _ctx), do: []

  defp escape(text) do
    {:safe, iodata} = Phoenix.HTML.html_escape(text)
    iodata
  end

  defp blank?(iodata), do: iodata |> IO.iodata_to_binary() |> String.trim() == ""

  defp id_attr(%{heading_id: id}), do: [~s( id="), escape(id), ?"]
  defp id_attr(_meta), do: []

  defp align(attrs) do
    case Map.get(@align, attr(attrs, "style")) do
      nil -> []
      class -> [~s( class="), class, ?"]
    end
  end

  defp attr(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {_, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  # Raw HTML in the Markdown, put back together so it can be shown as text.
  defp source(text) when is_binary(text), do: text
  defp source(nodes) when is_list(nodes), do: Enum.map_join(nodes, "\n", &source/1)

  defp source({tag, attrs, children, _}) when is_binary(tag) do
    open =
      "<" <> tag <> Enum.map_join(attrs, fn {name, value} -> ~s( #{name}="#{value}") end) <> ">"

    if children == [] and tag in @html_void,
      do: open,
      else: open <> source(children) <> "</" <> tag <> ">"
  end

  defp source(_node), do: ""

  ## Code

  defp code_block(lang, source),
    do: [~s(<div class="doc-code">), label(lang), "<pre>", code(lang, source), "</pre></div>"]

  defp language(attrs) do
    case attr(attrs, "class") do
      nil -> nil
      class -> class |> String.split() |> List.first()
    end
  end

  defp label(nil), do: []
  defp label(lang), do: [~s(<span class="doc-code__lang">), escape(lang), "</span>"]

  defp code(lang, source) do
    case Map.get(@lexers, lang && String.downcase(lang)) do
      nil ->
        ["<code>", escape(source), "</code>"]

      # Makeup's formatter escapes every token it writes (see the render test).
      {lexer, name} ->
        [
          ~s(<code class="makeup ),
          name,
          ~s(">),
          Makeup.highlight_inner_html(source, lexer: lexer),
          "</code>"
        ]
    end
  end

  defp inline_code(code, %{in_link: true}), do: ["<code>", escape(code), "</code>"]

  defp inline_code(code, ctx) do
    html = ["<code>", escape(code), "</code>"]

    case api_ref(code, ctx.version) do
      nil -> html
      href -> anchor({:external, href}, html)
    end
  end

  defp api_ref(code, version) do
    base = @hexdocs <> version <> "/"

    case Regex.run(@function_ref, code) do
      [_, module, fun, arity] -> base <> module <> ".html#" <> fun <> "/" <> arity
      nil -> if code =~ @module_ref, do: base <> code <> ".html"
    end
  end

  ## Links

  defp link(_attrs, children, %{in_link: true} = ctx), do: render(children, ctx)

  defp link(attrs, children, ctx) do
    inner = render(children, %{ctx | in_link: true})

    cond do
      blank?(inner) -> []
      href = href(attr(attrs, "href"), ctx) -> anchor(href, inner)
      true -> inner
    end
  end

  defp anchor({kind, href}, inner) do
    rel = if kind == :external, do: ~s( rel="noopener noreferrer"), else: []
    [~s(<a href="), escape(href), ?", rel, ?>, inner, "</a>"]
  end

  defp href(nil, _ctx), do: nil

  defp href(raw, ctx) do
    url = raw |> String.replace(~r/[\x00-\x1F\x7F]/, "") |> String.trim() |> unwrap()

    cond do
      url == "" -> nil
      String.starts_with?(url, "#") -> {:internal, url}
      true -> by_scheme(scheme(url), url, ctx)
    end
  end

  defp unwrap(url) do
    case Regex.run(~r/\A<(.*)>\z/s, url) do
      [_, inner] -> String.trim(inner)
      nil -> url
    end
  end

  defp scheme(url) do
    case Regex.run(~r/\A([A-Za-z][A-Za-z0-9+.\-]*):/, url) do
      [_, scheme] -> String.downcase(scheme)
      nil -> nil
    end
  end

  defp by_scheme(nil, url, ctx), do: relative(url, ctx)

  defp by_scheme(scheme, url, _ctx) when scheme in ["http", "https"],
    do: hexdocs_page(url) || {:external, url}

  defp by_scheme(_scheme, _url, _ctx), do: nil

  defp hexdocs_page(url) do
    uri = URI.parse(url)

    with host when is_binary(host) <- uri.host,
         "hexdocs.pm" <- String.downcase(host),
         [_, name] <- Regex.run(~r{\A/precompiled/(?:[^/]+/)?([^/]+)\.html\z}, uri.path || ""),
         path when is_binary(path) <- page_path(name) do
      {:internal, path <> fragment(uri.fragment)}
    else
      _ -> nil
    end
  end

  defp fragment(nil), do: ""
  defp fragment(fragment), do: "#" <> fragment

  defp relative(url, ctx) do
    {path, fragment} =
      case String.split(url, "#", parts: 2) do
        [path, fragment] -> {normalize(path), "#" <> fragment}
        [path] -> {normalize(path), ""}
      end

    case md_page(path) do
      nil -> {:external, "#{ctx.github}/blob/v#{ctx.version}/#{path}#{fragment}"}
      page -> {:internal, page <> fragment}
    end
  end

  # Resolves `.` and `..` against the repository root, so `../LICENSE` from a
  # guide and `LICENSE` from the README name the same file.
  defp normalize(path) do
    path
    |> String.split("/")
    |> Enum.reduce([], fn
      segment, acc when segment in ["", "."] -> acc
      "..", acc -> Enum.drop(acc, 1)
      segment, acc -> [segment | acc]
    end)
    |> Enum.reverse()
    |> Enum.join("/")
  end

  defp md_page(path) do
    case String.split(path, "/") do
      ["README.md"] -> page_path("readme")
      ["CHANGELOG.md"] -> page_path("changelog")
      [file] -> guide_file(file)
      ["guides", file] -> guide_file(file)
      _ -> nil
    end
  end

  defp guide_file(file) do
    slug = String.replace_suffix(file, ".md", "")
    if slug in @guides and file == slug <> ".md", do: page_path(slug)
  end

  defp page_path("readme"), do: @docs
  defp page_path(slug) when slug == "changelog" or slug in @guides, do: @docs <> "/" <> slug
  defp page_path(_name), do: nil
end
