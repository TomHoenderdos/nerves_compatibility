defmodule PortalWeb.SiteComponents do
  @moduledoc """
  Shared pieces every target grid and ledger table on the public pages is
  built from: the grid header, the target grid (squares on wide screens, a
  status bar when stacked), the legend, status/verdict pills, the kind tag,
  the board pass-rate card and the copy-command box, plus the rule that
  marks a line in a `--night` log panel. `docs/DESIGN_SYSTEM.md` section 6
  and the CSS in `apps/portal/assets/css/site.css` (`.n-mk*`, `.n-grid*`,
  `.n-bar`, `.n-seg*`, `.n-legend*`, `.n-tip*`, `.n-pill*`, `.n-board*`,
  `.n-log*`, `.n-cmd*`) are its visual half. Not imported into
  `PortalWeb.html_helpers/0`: pages that use it
  `alias PortalWeb.SiteComponents` or `import` it directly, the way
  `PortalWeb.SiteHeader` and `PortalWeb.SiteFooter` are kept out too.
  """

  use Phoenix.Component

  alias Portal.Catalog.BoardOrder
  alias PortalWeb.PrecompiledHomeHTML

  @doc """
  The group labels row above a target grid: one span per group
  (`Portal.Catalog.BoardOrder.groups/0`), each wide enough to sit over its
  boards (`size * 18 + (size - 1) * 3` px, 13px gap between groups).
  """
  def grid_header(assigns) do
    assigns = assign(assigns, :groups, BoardOrder.groups())

    ~H"""
    <span class="n-grid-header">
      <%= for g <- @groups do %>
        <span
          class="n-tip n-tip--label"
          data-tip={g.tip}
          style={"width:#{g.size * 18 + (g.size - 1) * 3}px"}
        >
          {g.label}
        </span>
      <% end %>
    </span>
    """
  end

  @doc """
  One row of status marks, one per board in `BoardOrder` order, plus the
  equivalent status bar CSS shows instead below 960px. `cells` is the result
  of `BoardOrder.cells/1`; `bar_label` is the bar's `aria-label` (e.g.
  "4 of 9 boards build"), computed by the caller from `BoardOrder.score/1`.
  Each mark's `aria-label` names the board and its status in the tooltip's
  words (`BoardOrder.status_word/1`): "rpi: not built in this run".
  """
  attr :cells, :list, required: true
  attr :bar_label, :string, required: true

  def target_grid(assigns) do
    assigns =
      assign(
        assigns,
        :built_cells,
        Enum.reject(assigns.cells, &(&1.status in [:not_built, :unknown]))
      )

    ~H"""
    <span class="n-grid">
      <%= for cell <- @cells do %>
        <span :if={cell.first_in_group?} class="n-grid__gap"></span>
        <span
          class={["n-mk", "n-mk--#{cell.status}", "n-tip"]}
          role="img"
          aria-label={"#{cell.name}: #{BoardOrder.status_word(cell.status)}"}
          data-tip={cell.tip}
        >{mark_glyph(cell.status)}</span>
      <% end %>
    </span>
    <span class="n-bar" role="img" aria-label={@bar_label}>
      <%= for cell <- @built_cells do %>
        <span class={"n-seg n-seg--#{cell.status}"}></span>
      <% end %>
    </span>
    """
  end

  @doc """
  The legend row above a target grid or ledger table: squares and glyphs on
  wide screens, bar swatches and a line about tapping a package once the
  grid stacks into a bar below 960px.
  """
  attr :id, :string, required: true

  def grid_legend(assigns) do
    ~H"""
    <div id={@id} class="n-legend">
      <span class="n-lab" style="color: var(--ink)">Targets</span>
      <span class="n-legend__item n-legend__for-grid">
        <span class="n-mk n-mk--pass" aria-hidden="true">✓</span>builds
      </span>
      <span class="n-legend__item n-legend__for-grid">
        <span class="n-mk n-mk--fail" aria-hidden="true">✕</span>fails
      </span>
      <span class="n-legend__item n-legend__for-grid">
        <span class="n-mk n-mk--skipped" aria-hidden="true">–</span>skipped
      </span>
      <span class="n-legend__item n-legend__for-grid">
        <span class="n-mk n-mk--not_built" aria-hidden="true"></span>not built
      </span>
      <span class="n-legend__for-grid" style="color: var(--muted)">
        One square per board: host, 7 × arm32, 4 × arm64, rv, x86.
      </span>
      <span class="n-legend__item n-legend__for-bar">
        <span class="n-legend__sw n-seg--pass" aria-hidden="true"></span>builds
      </span>
      <span class="n-legend__item n-legend__for-bar">
        <span class="n-legend__sw n-seg--fail" aria-hidden="true"></span>fails
      </span>
      <span class="n-legend__item n-legend__for-bar">
        <span class="n-legend__sw n-seg--skipped" aria-hidden="true"></span>skipped
      </span>
      <span class="n-legend__for-bar" style="color: var(--muted)">Tap a package to see each board.</span>
    </div>
    """
  end

  @doc """
  A status pill: the glyph `status` maps to, and either its default word or
  `label` (a /packages placeholder row says `in queue` for an `unknown`
  status and `build failed` for a `fail`, the glyph still coming from
  `status`).
  Global attributes pass through: a pill whose `label` is not a word (a
  count such as `3/9`) takes `role="img"` and an `aria-label` that says it.
  """
  attr :status, :any, required: true
  attr :label, :string, default: nil
  attr :rest, :global

  def status_pill(assigns) do
    status = normalize_status(assigns.status)

    assigns =
      assigns
      |> assign(:pill_status, status)
      |> assign(:pill_word, assigns.label || status_word(status))

    ~H"""
    <span class={["n-pill", "n-pill--#{@pill_status}"]} {@rest}>{mark_glyph(@pill_status)} {@pill_word}</span>
    """
  end

  @doc "A package verdict pill: compatible, issues, assumed compatible, or not checked yet."
  attr :verdict, :atom, required: true

  def verdict_pill(assigns) do
    assigns = assign(assigns, :verdict_style, verdict_style(assigns.verdict))

    ~H"""
    <span class={["n-pill", "n-pill--#{@verdict_style}"]}>{verdict_glyph(@verdict)} {verdict_word(
      @verdict
    )}</span>
    """
  end

  @doc """
  The package kind tag: the NIF language, "port", "pure Elixir" or
  "native deps", from a package's `native_components` map. It renders
  nothing for `nil`, and nothing for Nerves tooling, which is never built
  and which the "Native deps" filter (basis `firmware`) does not list.
  """
  attr :native, :any, required: true

  def kind_tag(assigns) do
    assigns = assign(assigns, :kind_label, kind_label(assigns.native))

    ~H"""
    <span :if={@kind_label} class="n-tag">{@kind_label}</span>
    """
  end

  @doc """
  The board cards for `rates` (`Portal.Catalog.pass_rate_per_system/0`): one
  map per board `BoardOrder` knows, in board order, except host, each with
  its rate. A board with no rate (nothing built for it yet) has no card, the
  same way a target grid shows `not_built` rather than a phantom 0%; a
  system `BoardOrder` does not know (a retired board, `forced@...`) never
  gets one.

  `arch` is `BoardOrder.groups/0`'s short label ("arm32", "arm64", "rv",
  "x86"), not the group atom stringified: `:riscv64` and `:x86_64` would
  otherwise print as "riscv64" and "x86_64".
  """
  @spec board_cards([map()]) :: [map()]
  def board_cards(rates) do
    by_pkg = Map.new(rates, &{&1.system_pkg, &1})
    arch_labels = Map.new(BoardOrder.groups(), &{&1.group, &1.label})

    for board <- BoardOrder.boards(),
        board.group != :host,
        rate = Map.get(by_pkg, board.system_pkg) do
      %{
        system_pkg: board.system_pkg,
        name: board.name,
        arch: Map.fetch!(arch_labels, board.group),
        pass: rate.pass,
        total: rate.total,
        rate: rate.rate
      }
    end
  end

  @doc """
  One board's pass-rate card: the bare board name (`mangopi_mq_pro`; the
  full system name would wrap in a narrow card), its arch label, the rate,
  a bar and "N of M pass". `board` is one of `board_cards/1`; `id` is the
  page's own (`home-board-<system_pkg>`, `stats-board-<system_pkg>`).
  """
  attr :id, :string, required: true
  attr :board, :map, required: true

  def board_card(assigns) do
    assigns = assign(assigns, :pct, PrecompiledHomeHTML.percent(assigns.board.rate * 100))

    ~H"""
    <div id={@id} class="n-card n-board">
      <span class="n-board__head">
        <span class="n-board__name">{@board.name}</span>
        <span class="n-board__arch">{@board.arch}</span>
      </span>
      <span class="n-board__pct">{@pct}</span>
      <span class="n-board__track" role="img" aria-label={"#{@board.name}: #{@pct} pass"}>
        <span class="n-board__fill" style={"width: #{@pct}"}></span>
      </span>
      <span class="n-board__of">
        {PrecompiledHomeHTML.delimit(@board.pass)} of {PrecompiledHomeHTML.delimit(@board.total)} pass
      </span>
    </div>
    """
  end

  @doc """
  The two chips that switch between the failure pages: by cause
  (`/failure_clusters`) and by package (`/failing`), until the two become
  one Failures page (`docs/DESIGN_SYSTEM.md` section 8). The header's
  "Failures" link opens the first; this is how a visitor finds the second.
  """
  attr :active, :atom, required: true, values: [:clusters, :failing]

  def failures_switch(assigns) do
    ~H"""
    <nav id="failures-switch" class="n-switch" aria-label="Failures">
      <a
        href="/failure_clusters"
        class={["n-chip", @active == :clusters && "is-on"]}
        aria-current={@active == :clusters && "page"}
      >
        By cause
      </a>
      <a
        href="/failing"
        class={["n-chip", @active == :failing && "is-on"]}
        aria-current={@active == :failing && "page"}
      >
        By package
      </a>
    </nav>
    """
  end

  @doc """
  When the newest build finished, as the KPI cards print it:
  `3 Dec 2026 · 10:00 UTC` from an ISO 8601 string, `n/a` when nothing has
  run, the string itself when it does not parse.
  """
  @spec last_run_label(String.t() | nil) :: String.t()
  def last_run_label(nil), do: "n/a"

  def last_run_label(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> Calendar.strftime(dt, "%-d %b %Y · %H:%M UTC")
      _ -> iso
    end
  end

  @doc """
  The pattern `log_hit?/2` matches with: the three literals of
  `~r/\\*\\* \\(|error:|fwup:/` (an exception, an `error:` and a `fwup:`
  line), compiled once. Build it once per log and pass it to every line's
  `log_hit?/2`: rebuilt per line from the list, 16,000 lines took 31 ms
  against 1.6 ms. A runtime value, so it cannot be a module attribute.
  """
  @spec log_hit_pattern() :: :binary.cp()
  def log_hit_pattern, do: :binary.compile_pattern(["** (", "error:", "fwup:"])

  @doc """
  Whether a log line names an error, by `pattern` from `log_hit_pattern/0`.
  A `--night` log panel (`.n-log`, `site.css`) marks such a line with
  `data-hit`.
  """
  @spec log_hit?(String.t(), :binary.cp()) :: boolean()
  def log_hit?(line, pattern), do: String.contains?(line, pattern)

  @doc """
  `{line, marked?}` for each of `lines`, only the first line that names an
  error (`log_hit?/2`) marked: a log excerpt (the package page's "Why it
  fails", a failure cluster's sample) points at where it went wrong, where
  the full log page marks every such line.
  """
  @spec mark_first_hit([String.t()]) :: [{String.t(), boolean()}]
  def mark_first_hit(lines) do
    pattern = log_hit_pattern()
    first = Enum.find_index(lines, &log_hit?(&1, pattern))

    lines
    |> Enum.with_index()
    |> Enum.map(fn {line, index} -> {line, index == first} end)
  end

  @doc """
  A copyable command: a readonly input holding `value` (it scrolls sideways
  rather than ellipsising) and a copy button carrying `hook`, a LiveView
  hook name a page's own JS wires up.
  """
  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :hook, :string, default: "PortalWeb.PackageLive.CopyToClipboard"

  def cmd(assigns) do
    ~H"""
    <div id={@id} class="n-cmd">
      <input
        id={"#{@id}-input"}
        type="text"
        class="n-cmd__input"
        value={@value}
        readonly
        aria-label={@label}
      />
      <button
        id={"#{@id}-copy"}
        type="button"
        class="n-cmd__copy"
        phx-hook={@hook}
        data-copy-target={"#{@id}-input"}
        aria-label={@label}
      >
        <svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true">
          <path d="M5.5 5.5h7v8h-7z" fill="none" stroke="currentColor" stroke-width="1.4" />
          <path d="M3.5 3.5h7v2h-6v6h-2z" fill="currentColor" />
        </svg>
      </button>
    </div>
    """
  end

  # Status mark / pill glyph, shared by `target_grid/1` and `status_pill/1`.
  defp mark_glyph(:pass), do: "✓"
  defp mark_glyph(:fail), do: "✕"
  defp mark_glyph(:error), do: "!"
  defp mark_glyph(:skipped), do: "–"
  defp mark_glyph(:unknown), do: "?"
  defp mark_glyph(:not_built), do: ""

  defp normalize_status(status) when status in [:pass, :fail, :error, :skipped], do: status

  defp normalize_status(status) do
    case to_string(status) do
      "pass" -> :pass
      "fail" -> :fail
      "error" -> :error
      "skipped" -> :skipped
      _ -> :unknown
    end
  end

  defp status_word(:pass), do: "pass"
  defp status_word(:fail), do: "fail"
  defp status_word(:error), do: "error"
  defp status_word(:skipped), do: "skipped"
  defp status_word(:unknown), do: "not checked"

  defp verdict_style(:compatible), do: "pass"
  defp verdict_style(:issues), do: "fail"
  defp verdict_style(:assumed), do: "assumed"
  defp verdict_style(:not_checked), do: "unknown"

  defp verdict_glyph(:compatible), do: "✓"
  defp verdict_glyph(:issues), do: "✕"
  defp verdict_glyph(:assumed), do: "✓"
  defp verdict_glyph(:not_checked), do: "?"

  defp verdict_word(:compatible), do: "compatible"
  defp verdict_word(:issues), do: "issues"
  defp verdict_word(:assumed), do: "assumed"
  defp verdict_word(:not_checked), do: "not checked"

  defp kind_label(nil), do: nil

  # `port_languages` is in every map the worker writes, an empty list when
  # the package ships no port program (`NccWorker.NativeLang`), so a port
  # is a non-empty list, not the key being there.
  defp kind_label(native) when is_map(native) do
    cond do
      label = nif_label(native["nif_language"]) -> label
      match?([_ | _], native["port_languages"]) -> "port"
      native["compatibility_basis"] in ["pure_elixir", "registry_deps"] -> "pure Elixir"
      native["compatibility_basis"] == "firmware" -> "native deps"
      true -> nil
    end
  end

  defp nif_label(lang) when is_binary(lang) do
    case String.downcase(lang) do
      "c" -> "C NIF"
      "rust" -> "Rust NIF"
      "zig" -> "Zig NIF"
      _ -> nil
    end
  end

  defp nif_label(_), do: nil
end
