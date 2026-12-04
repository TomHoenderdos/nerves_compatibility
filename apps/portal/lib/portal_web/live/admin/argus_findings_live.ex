defmodule PortalWeb.Admin.ArgusFindingsLive do
  @moduledoc """
  Internal triage of argus findings across packages. Admin (passkey) only;
  see `Portal.Catalog.FindingTriage`. Nothing here is public or sent anywhere.

  Four views, all in the URL: by check (the default), one row per analysis,
  title and severity with a group action; by finding (`?view=findings`), one
  row per finding with bulk selection; and by package (`?view=packages`) and
  by type (`?view=types`), the same finding rows under a folding header per
  package or per analysis, each header with its own group action. All take
  `?sort=` and keyboard shortcuts (see the `.TriageKeys` hook), which push the
  same events as the forms do.

  Every event that writes a triage (`triage_check`, `triage_package`,
  `triage_type`, `triage`, `set_status`, `bulk`) re-runs the admin policy
  against a freshly loaded user, as the controller actions this replaces did
  on every request: an admin demoted or stripped of their passkey while the
  page is open is refused and redirected on the next such event, not when the
  socket happens to reconnect. The freshly loaded user is the actor every
  `Catalog.triage_*` call records. Reads -- filtering, sorting, expanding a
  check, selecting rows -- are not re-checked, the same as the other admin
  LiveViews leave their own paging and filtering alone.
  """
  use PortalWeb, :live_view

  import PortalWeb.Admin.LiveAuth
  import PortalWeb.AdminComponents, only: [admin_layout: 1]
  import PortalWeb.AdminKit, only: [panel: 1, bulk_bar: 1]

  alias Portal.Catalog
  alias Portal.Catalog.FindingTriage

  @statuses [
    {:new, "new"},
    {:confirmed, "confirmed"},
    {:false_positive, "false positive"},
    {:reported, "reported"},
    {:ignored, "ignored"}
  ]
  @severities ~w(error warning info)

  # Explicit string-to-atom whitelists: `?sort=` and `?view=` come from the URL.
  @list_sorts [
    {"severity", :severity, "Severity"},
    {"package", :package, "Package"},
    # "Type" is argus's analysis; the URL keeps the column's name.
    {"analysis", :analysis, "Type"},
    {"confidence", :confidence, "Confidence"},
    {"newest", :newest, "Recently changed"}
  ]
  @check_sorts [{"count", :count, "Most findings"} | @list_sorts]
  # By package: which package comes first, and (Type) how findings order
  # inside each one.
  @package_sorts [
    {"new", :package_new, "Most new"},
    {"count", :package_count, "Most findings"},
    {"package", :package, "Package name"},
    {"analysis", :package_type, "Type"}
  ]
  # By type: which type comes first. Inside each, the Type order of the
  # finding list (severity, then package), which is also "Type name" -- so a
  # Type sort carries over between views.
  @type_sorts [
    {"new", :type_new, "Most new"},
    {"count", :type_count, "Most findings"},
    {"analysis", :analysis, "Type name"}
  ]
  @views %{
    "checks" => :checks,
    "findings" => :findings,
    "packages" => :packages,
    "types" => :types
  }
  # The views listing finding rows, each selectable.
  @list_views [:findings, :packages, :types]

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "argus findings",
       page_description: "Internal triage of argus findings.",
       # Kept from the session, for `as_admin/2` to re-check on every write;
       # see `PortalWeb.Admin.LiveAuth`'s moduledoc.
       user_id: session["user_id"],
       login_method: session["login_method"],
       session_started_at: session["session_started_at"],
       statuses: @statuses,
       status_options: Enum.map(@statuses, fn {atom, label} -> {label, atom} end),
       severities: @severities,
       selected: MapSet.new(),
       expanded: MapSet.new(),
       shown_ids: [],
       group_shown: %{},
       filter_options: %{analyses: [], packages: []},
       shown: 0,
       total: 0
     )
     |> stream_configure(:checks, dom_id: &check_dom_id/1)
     |> stream_configure(:findings, dom_id: &finding_dom_id/1)
     |> stream(:checks, [])
     |> stream(:findings, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    view = Map.get(@views, params["view"], :checks)
    filters = filters(params)

    {:noreply,
     socket
     |> assign(view: view, sort: sort(view, params["sort"]), filters: filters)
     |> assign(:filter_form, to_form(filter_params(filters), as: :f))
     |> assign(:counts, Catalog.triage_counts())
     |> load()}
  end

  @impl true
  def handle_event("filter", %{"f" => f}, socket) do
    filters =
      filters(%{
        "status" => f["status"],
        "severity" => f["severity"],
        "analysis" => f["analysis"],
        "package" => f["package"],
        "stale" => f["stale"]
      })

    %{view: view, sort: sort} = socket.assigns
    {:noreply, push_patch(socket, to: triage_path(filters, view, sort))}
  end

  def handle_event("sort", %{"sort" => sort}, socket) do
    %{filters: filters, view: view} = socket.assigns
    {:noreply, push_patch(socket, to: triage_path(filters, view, sort(view, sort)))}
  end

  def handle_event("toggle_check", params, socket) do
    check = check_ident(params)
    key = check_key(check)

    expanded =
      if MapSet.member?(socket.assigns.expanded, key),
        do: MapSet.delete(socket.assigns.expanded, key),
        else: MapSet.put(socket.assigns.expanded, key)

    {:noreply, socket |> assign(:expanded, expanded) |> refresh_check(check)}
  end

  def handle_event("triage_check", %{"check" => params}, socket),
    do: as_admin(socket, fn socket, user -> triage_check(socket, params, user) end)

  # By package and by type: the header's group action, the same as a check's
  # but for every finding of one package or one type within the filters.
  def handle_event("triage_package", %{"package" => params}, socket),
    do:
      as_admin(socket, fn socket, user ->
        triage_group(socket, params, user, &Catalog.triage_package!/5)
      end)

  def handle_event("triage_type", %{"type" => params}, socket),
    do:
      as_admin(socket, fn socket, user ->
        triage_group(socket, params, user, &Catalog.triage_type!/5)
      end)

  def handle_event("triage", %{"finding_id" => id, "triage" => triage}, socket) do
    as_admin(socket, fn socket, user ->
      row =
        Catalog.triage!(id, %{status: triage["status"], note: blank_to_nil(triage["note"])}, user)

      {:noreply, socket |> row_changed(row) |> put_flash(:info, "Saved.")}
    end)
  end

  # From the keyboard: a status only, so the note is kept.
  def handle_event("set_status", %{"id" => id, "status" => status}, socket) do
    as_admin(socket, fn socket, user ->
      with status when not is_nil(status) <- status_atom(status),
           %{triage: row} <- Catalog.triage_row(id) do
        row = Catalog.triage!(row.id, %{status: status}, user)
        {:noreply, row_changed(socket, row)}
      else
        _ -> {:noreply, socket}
      end
    end)
  end

  # Only rows on the page can be selected, so a stale or forged id never
  # reaches the bulk action.
  def handle_event("toggle_select", %{"id" => id}, socket) do
    if socket.assigns.view in @list_views and id in socket.assigns.shown_ids do
      selected = socket.assigns.selected

      selected =
        if MapSet.member?(selected, id),
          do: MapSet.delete(selected, id),
          else: MapSet.put(selected, id)

      {:noreply, socket |> assign(:selected, selected) |> insert_row(Catalog.triage_row(id))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_all", _params, socket) do
    %{selected: selected, shown_ids: shown} = socket.assigns
    all? = shown != [] and MapSet.size(selected) == length(shown)
    selected = if all?, do: MapSet.new(), else: MapSet.new(shown)
    {:noreply, socket |> assign(:selected, selected) |> load()}
  end

  def handle_event("bulk", %{"bulk" => params}, socket) do
    as_admin(socket, fn socket, user ->
      case status_atom(params["status"]) do
        nil ->
          {:noreply, put_flash(socket, :error, "Choose a status.")}

        status ->
          changed =
            Catalog.triage_many!(
              MapSet.to_list(socket.assigns.selected),
              %{status: status, note: blank_to_nil(params["note"])},
              user
            )

          {:noreply,
           socket
           |> assign(:selected, MapSet.new())
           |> reload()
           |> put_flash(:info, "Set #{findings(changed)}.")}
      end
    end)
  end

  @doc "A short stable id for a check (analysis, title and severity), used in DOM ids."
  def check_key(%{analysis: analysis, title: title, severity: severity}) do
    :sha256
    |> :crypto.hash([analysis, 0, title, 0, severity])
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  defp triage_check(socket, params, user) do
    case status_atom(params["status"]) do
      nil ->
        {:noreply, put_flash(socket, :error, "Choose a status.")}

      status ->
        changed =
          Catalog.triage_check!(
            socket.assigns.filters,
            check_ident(params),
            if(params["scope"] == "new", do: :new, else: :all),
            %{status: status, note: blank_to_nil(params["note"])},
            user
          )

        {:noreply, socket |> reload() |> put_flash(:info, "Set #{findings(changed)}.")}
    end
  end

  defp triage_group(socket, params, user, triage!) do
    with status when not is_nil(status) <- status_atom(params["status"]),
         name when is_binary(name) and name != "" <- params["name"] do
      changed =
        triage!.(
          socket.assigns.filters,
          name,
          if(params["scope"] == "new", do: :new, else: :all),
          %{status: status, note: blank_to_nil(params["note"])},
          user
        )

      {:noreply, socket |> reload() |> put_flash(:info, "Set #{findings(changed)}.")}
    else
      _ -> {:noreply, put_flash(socket, :error, "Choose a status.")}
    end
  end

  defp reload(socket), do: socket |> assign(:counts, Catalog.triage_counts()) |> load()

  # Every load refreshes the pickers' options with the list, so their counts
  # follow both the filters and any triage just done.
  defp load(socket) do
    socket
    |> assign(:filter_options, Catalog.triage_filter_options(socket.assigns.filters))
    |> load_list()
  end

  # The list views stream findings. By finding, one page of rows; by package
  # or type, each group's run of rows behind a header item, every group with
  # a matching finding, at most `group_cap/1` rows each.
  defp load_list(%{assigns: %{view: :findings} = assigns} = socket) do
    {rows, total} =
      Catalog.triage_page(Map.put(assigns.filters, :sort, assigns.sort), page_limit())

    socket
    |> assign(group_shown: %{})
    |> show_rows(rows, rows, total)
  end

  defp load_list(%{assigns: %{view: view} = assigns} = socket) when view in [:packages, :types] do
    summaries = group_summaries(view, assigns.filters)
    cap = summaries |> Enum.map(fn {_name, s} -> s.count end) |> group_cap()

    {rows, total} =
      assigns.filters
      |> Map.put(:sort, assigns.sort)
      |> Catalog.triage_grouped_page(group_column(view), cap)

    groups = Enum.chunk_by(rows, &group_of(view, &1.triage))
    group_shown = Map.new(groups, fn [%{triage: t} | _] = g -> {group_of(view, t), length(g)} end)

    items =
      Enum.flat_map(groups, fn [%{triage: t} | _] = group ->
        [group_header(view, group_of(view, t), summaries, group_shown) | group]
      end)

    socket
    |> assign(group_shown: group_shown)
    |> show_rows(rows, items, total)
  end

  defp load_list(%{assigns: assigns} = socket) do
    checks =
      assigns.filters
      |> Map.put(:sort, assigns.sort)
      |> Catalog.triage_checks()
      |> Enum.map(&check_item(&1, assigns))

    checks = if assigns.sort == :analysis, do: with_type_headers(checks), else: checks

    socket
    |> assign(shown_ids: [], selected: MapSet.new())
    |> stream(:checks, checks, reset: true)
  end

  defp show_rows(socket, rows, items, total) do
    shown_ids = Enum.map(rows, & &1.triage.id)

    socket
    |> assign(shown_ids: shown_ids, shown: length(rows), total: total)
    |> assign(:selected, MapSet.intersection(socket.assigns.selected, MapSet.new(shown_ids)))
    |> stream(:findings, items, reset: true)
  end

  # The most rows any one group shows: the largest cap under which all the
  # groups together fit `page_limit/0` -- groups smaller than it show whole and
  # leave their share to the bigger ones -- but never under `min_group_rows/0`,
  # so with very many groups each still shows a few. Narrowed to one group,
  # that group gets the whole page, which is what a header's "Showing" link
  # is for.
  defp group_cap(counts) do
    groups = length(counts)

    {cap, _budget, _left} =
      counts
      |> Enum.sort()
      |> Enum.reduce_while({nil, page_limit(), groups}, fn count, {_cap, budget, left} ->
        if count * left <= budget,
          do: {:cont, {count, budget - count, left - 1}},
          else: {:halt, {div(budget, left), budget, left}}
      end)

    max(cap || 1, min_group_rows())
  end

  defp group_column(:packages), do: :package_name
  defp group_column(:types), do: :analysis

  defp group_of(:packages, t), do: t.package_name
  defp group_of(:types, t), do: t.analysis

  # One query for every header's counts.
  defp group_summaries(:packages, filters), do: Catalog.triage_packages(filters)
  defp group_summaries(:types, filters), do: Catalog.triage_types(filters)

  # `shown` is how many of the group's rows are on the page, so a header can
  # say when its group was cut off.
  defp group_header(:packages, name, summaries, group_shown) do
    %{
      header: name,
      summary: Map.get(summaries, name, %{count: 0, new: 0, version: nil}),
      shown: Map.get(group_shown, name, 0)
    }
  end

  defp group_header(:types, analysis, summaries, group_shown) do
    %{
      type_group: analysis,
      key: type_key(analysis),
      summary: Map.get(summaries, analysis, %{count: 0, new: 0, packages: 0}),
      shown: Map.get(group_shown, analysis, 0)
    }
  end

  # The value a finding row's `data-group-row` carries: its header's key.
  defp group_row(:packages, t), do: t.package_name
  defp group_row(:types, t), do: type_key(t.analysis)
  defp group_row(_view, _t), do: nil

  defp with_type_headers(checks) do
    checks
    |> Enum.chunk_by(& &1.check.analysis)
    |> Enum.flat_map(fn [%{check: %{analysis: analysis}} | _] = group ->
      [%{type_header: analysis} | group]
    end)
  end

  defp finding_dom_id(%{header: name}), do: "package-#{name}"
  defp finding_dom_id(%{type_group: _, key: key}), do: "type-group-#{key}"
  defp finding_dom_id(%{triage: t}), do: "finding-#{t.id}"

  defp check_dom_id(%{type_header: analysis}), do: "type-#{type_key(analysis)}"

  defp check_dom_id(%{id: key}), do: "check-#{key}"

  # Analysis names are argus's own identifiers; anything else is hashed so
  # ids and attribute selectors built from it stay valid.
  defp type_key(analysis) do
    if analysis =~ ~r/\A[a-z0-9_]+\z/,
      do: analysis,
      else: Base.encode16(:crypto.hash(:sha256, analysis), case: :lower)
  end

  defp check_item(check, assigns) do
    key = check_key(check)

    rows =
      if MapSet.member?(assigns.expanded, key) do
        assigns.filters
        |> Map.merge(%{check: check_ident(check), sort: :package})
        |> Catalog.triage_page(page_limit())
      end

    %{id: key, check: check, rows: rows}
  end

  defp refresh_check(socket, check) do
    filters = Map.put(socket.assigns.filters, :check, check)

    case Catalog.triage_checks(filters) do
      [row] -> stream_insert(socket, :checks, check_item(row, socket.assigns))
      # The last check of a type takes its header with it, so rebuild.
      [] when socket.assigns.sort == :analysis -> load(socket)
      [] -> stream_delete_by_dom_id(socket, :checks, "check-#{check_key(check)}")
    end
  end

  defp row_changed(socket, row) do
    socket = assign(socket, :counts, Catalog.triage_counts())

    case socket.assigns.view do
      :findings ->
        insert_row(socket, %{triage: row, stale?: Catalog.triage_stale?(row)})

      view when view in [:packages, :types] ->
        summaries = group_summaries(view, socket.assigns.filters)

        socket
        |> insert_row(%{triage: row, stale?: Catalog.triage_stale?(row)})
        |> stream_insert(
          :findings,
          group_header(view, group_of(view, row), summaries, socket.assigns.group_shown)
        )

      :checks ->
        refresh_check(socket, check_ident(row))
    end
  end

  defp insert_row(socket, nil), do: socket
  defp insert_row(socket, row), do: stream_insert(socket, :findings, row)

  defp check_ident(%{analysis: analysis, title: title, severity: severity}),
    do: %{analysis: analysis, title: title, severity: severity}

  defp check_ident(params) do
    %{
      analysis: to_string(params["analysis"]),
      title: to_string(params["title"]),
      severity: to_string(params["severity"])
    }
  end

  defp triage_path(filters, view, sort),
    do: ~p"/admin/argus/findings?#{query(filters, view, sort)}"

  # The URL for the current state: a value equal to its default stays out, so
  # a shared link only says what was actually narrowed.
  defp query(filters, view, sort) do
    %{
      "status" => filters |> Map.get(:status, []) |> Enum.map(&Atom.to_string/1),
      "severity" => Map.get(filters, :severity, []),
      "analysis" => filters.analysis,
      "package" => filters.package,
      "stale" => if(filters.include_stale, do: "true"),
      "view" => if(view != :checks, do: Atom.to_string(view)),
      "sort" => if(sort != default_sort(view), do: sort_value(view, sort))
    }
    |> Enum.reject(fn {key, value} -> value in [nil, "", []] or default?(key, value) end)
    |> Map.new()
  end

  defp default?("status", value), do: Enum.sort(value) == ["confirmed", "new"]
  defp default?("severity", value), do: Enum.sort(value) == Enum.sort(@severities)
  defp default?(_key, _value), do: false

  defp sorts(:checks), do: @check_sorts
  defp sorts(:findings), do: @list_sorts
  defp sorts(:packages), do: @package_sorts
  defp sorts(:types), do: @type_sorts

  defp default_sort(view), do: view |> sorts() |> hd() |> elem(1)

  defp sort(view, value) do
    Enum.find_value(sorts(view), default_sort(view), fn {string, atom, _label} ->
      string == value && atom
    end)
  end

  # The URL value from the same table `sort/2` reads, never the atom's name:
  # by package the atoms (`:package_count`) differ from their values ("count").
  defp sort_value(view, sort) do
    Enum.find_value(sorts(view), fn {string, atom, _label} -> atom == sort && string end)
  end

  # A sort carries over to the other view when that view offers it, matched
  # by its URL value -- the same name in the dropdown -- since by package and
  # by type "Most new", "Most findings" and "Type" are their own atoms.
  defp switch_path(filters, sort, from, view) do
    triage_path(filters, view, sort(view, sort_value(from, sort)))
  end

  # The badges count every current finding, so their links drop the other
  # narrowing -- the list then matches the number clicked. View and sort stay.
  defp status_path(view, sort, status),
    do: triage_path(Map.put(filters(%{}), :status, [status]), view, sort)

  # Rows rendered at once. Each carries two inputs, so a page of every finding
  # in the catalogue would be slow to diff; narrow the filters to see more.
  defp page_limit, do: config(:page_limit, 500)

  # By package or type, the fewest rows a cut-off group still shows; see
  # `group_cap/1`. With more groups than the page holds at this many each,
  # the page runs over `page_limit/0` rather than leave a group empty.
  defp min_group_rows, do: config(:min_group_rows, 5)

  defp config(key, default),
    do: :portal |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  defp filters(params) do
    %{}
    |> put_list(:status, params["status"], &status_atom/1)
    |> put_list(:severity, params["severity"], &(&1 in @severities && &1))
    |> Map.put(:analysis, blank_to_nil(params["analysis"]))
    |> Map.put(:package, blank_to_nil(params["package"]))
    |> Map.put(:include_stale, params["stale"] == "true")
  end

  defp put_list(map, key, values, cast) do
    case values |> List.wrap() |> Enum.map(cast) |> Enum.filter(& &1) do
      [] -> map
      list -> Map.put(map, key, list)
    end
  end

  defp status_atom(value) do
    Enum.find_value(@statuses, fn {atom, _label} -> Atom.to_string(atom) == value && atom end)
  end

  defp filter_params(filters) do
    %{
      "status" => filters |> Map.get(:status, [:new, :confirmed]) |> Enum.map(&Atom.to_string/1),
      "severity" => Map.get(filters, :severity, @severities),
      "analysis" => filters.analysis,
      "package" => filters.package,
      "stale" => to_string(filters.include_stale)
    }
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp findings(n), do: "#{n} #{noun(n)}"

  defp noun(1), do: "finding"
  defp noun(_n), do: "findings"

  # "Only new" can only touch something when the status filter lets new
  # findings through and this check has some.
  defp new_scope?(filters, check),
    do: :new in Map.get(filters, :status, [:new, :confirmed]) and check.by_status.new > 0

  # Folding a package or type hides its rows on the client. Rows are flex
  # rows, so showing one must restore `flex`, not the default `block`. `id` is
  # the header's id prefix ("package", "type-group"), `key` its group key.
  defp fold_group(id, key) do
    JS.toggle(to: ~s([data-group-row="#{key}"]), display: "flex")
    |> JS.toggle_class("-rotate-90", to: "##{id}-chevron-#{key}")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{id}-toggle-#{key}")
  end

  defp fold_all(expanded?) do
    if expanded? do
      JS.show(to: "[data-group-row]", display: "flex")
      |> JS.remove_class("-rotate-90", to: "[data-group-chevron]")
      |> JS.set_attribute({"aria-expanded", "true"}, to: "[data-group-toggle]")
    else
      JS.hide(to: "[data-group-row]")
      |> JS.add_class("-rotate-90", to: "[data-group-chevron]")
      |> JS.set_attribute({"aria-expanded", "false"}, to: "[data-group-toggle]")
    end
  end

  defp group_new_scope?(filters, summary),
    do: :new in Map.get(filters, :status, [:new, :confirmed]) and summary.new > 0

  defp packages(1), do: "1 package"
  defp packages(n), do: "#{n} packages"

  # A check can fire in many packages; the row names the first few and counts
  # the rest, and expanding the check lists them all.
  @shown_package_names 6
  defp package_list(names) when length(names) > @shown_package_names do
    {shown, rest} = Enum.split(names, @shown_package_names)
    Enum.join(shown, ", ") <> " +#{length(rest)} more"
  end

  defp package_list(names), do: Enum.join(names, ", ")

  defp breakdown(by_status) do
    @statuses
    |> Enum.filter(fn {status, _label} -> Map.get(by_status, status, 0) > 0 end)
    |> Enum.map_join(" · ", fn {status, label} -> "#{by_status[status]} #{label}" end)
  end

  # One quiet summary per check: what is new (or, with nothing new, where its
  # findings stand), plus the totals only where they add something.
  defp check_summary(%{by_status: by_status, count: count, packages: packages}) do
    new = Map.get(by_status, :new, 0)

    lead =
      cond do
        new > 0 and count != new -> ["#{new} new", findings(count)]
        new > 0 -> ["#{new} new"]
        true -> [breakdown(by_status)]
      end

    Enum.join(lead ++ if(packages > 1, do: [packages(packages)], else: []), " · ")
  end

  # The filters on one line, so they can stay folded away.
  defp filter_summary(filters) do
    statuses = Map.get(filters, :status, [:new, :confirmed])
    severities = Map.get(filters, :severity, @severities)

    [
      if(length(statuses) == length(@statuses),
        do: "all statuses",
        else: Enum.map_join(statuses, ", ", &status_label/1)
      ),
      if(Enum.sort(severities) == Enum.sort(@severities),
        do: "all severities",
        else: Enum.join(severities, ", ")
      ),
      filters.analysis && "analysis: #{filters.analysis}",
      filters.package && "package: #{filters.package}",
      filters.include_stale && "including no longer seen"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
    |> then(&("Showing " <> &1))
  end

  defp status_label(status), do: @statuses |> List.keyfind(status, 0) |> elem(1)

  # Inside a check the title is the check's, so a row leads with argus's
  # detail for that finding.
  defp line_text(t), do: text(t.finding["detail"]) || t.title

  defp by_package(rows), do: Enum.chunk_by(rows, & &1.triage.package_name)

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_number(value), do: to_string(value)
  defp text(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp text(_), do: nil

  defp texts(value), do: value |> List.wrap() |> Enum.map(&text/1) |> Enum.filter(& &1)

  defp hints(finding), do: finding |> Map.get("help") |> List.wrap() |> Enum.filter(&is_binary/1)

  # Stored findings outlive the argus version that wrote them, so `related` is
  # narrowed to the strings and integers the template prints.
  defp related(finding) do
    for %{} = r <- List.wrap(finding["related"]) do
      %{label: text(r["label"]), file: text(r["file"]), line: text(r["line"])}
    end
  end

  defp location(%{file: file, line: line}) when is_binary(file) and is_integer(line),
    do: "#{file}:#{line}"

  defp location(%{file: file, line: line}) when is_binary(file) and is_binary(line),
    do: "#{file}:#{line}"

  defp location(%{file: file}), do: file

  # Pills from the public set: an error is a failure, a warning wants a look.
  defp severity_class("error"), do: "n-pill--fail"
  defp severity_class("warning"), do: "n-pill--warn"
  defp severity_class(_), do: "n-pill--skipped"

  defp view_tabs,
    do: [
      {:checks, "By check"},
      {:findings, "By finding"},
      {:packages, "By package"},
      {:types, "By type"}
    ]

  defp list_title(:checks), do: "Checks"
  defp list_title(:findings), do: "Findings"
  defp list_title(:packages), do: "Findings by package"
  defp list_title(:types), do: "Findings by type"

  # A status count is the current choice when the list shows that status
  # alone, which is where its link leads.
  defp only_status?(filters, status), do: Map.get(filters, :status) == [status]

  @impl true
  def render(assigns) do
    ~H"""
    <.admin_layout flash={@flash} current_user={@current_user} section={:triage} title="Triage">
      <:lede>Internal triage. Nothing here is public or sent to anyone.</:lede>

      <div class="n-tri__controls">
        <div class="n-tri__bar">
          <div id="triage-view" class="n-seg" role="group" aria-label="View">
            <.link
              :for={{view, label} <- view_tabs()}
              id={"view-#{view}"}
              patch={switch_path(@filters, @sort, @view, view)}
              class={["n-seg__opt", @view == view && "is-on"]}
              aria-current={if @view == view, do: "true"}
            >
              {label}
            </.link>
          </div>

          <div id="triage-counts" class="n-seg" role="group" aria-label="Status">
            <.link
              :for={{status, label} <- @statuses}
              id={"triage-count-#{status}"}
              patch={status_path(@view, @sort, status)}
              class={["n-seg__opt", only_status?(@filters, status) && "is-on"]}
              aria-current={if only_status?(@filters, status), do: "true"}
            >
              {Map.get(@counts, status, 0)} {label}
            </.link>
          </div>

          <%!-- A field of the folded filter form, shown here: `form` ties it to
          #triage-filters, so every filter change still sends it. --%>
          <label for={@filter_form[:stale].id} class="n-tri__check">
            <input
              type="hidden"
              name={@filter_form[:stale].name}
              value="false"
              form="triage-filters"
            />
            <input
              type="checkbox"
              id={@filter_form[:stale].id}
              name={@filter_form[:stale].name}
              value="true"
              form="triage-filters"
              checked={@filter_form[:stale].value == "true"}
            /> Include no longer seen
          </label>
        </div>

        <div class="n-tri__filterbar">
          <button
            type="button"
            id="triage-filters-toggle"
            phx-click={JS.toggle(to: "#triage-filters-panel")}
            class="n-btn n-btn--xs n-btn--ghost"
          >
            <.icon name="hero-funnel-mini" class="size-3.5" /> Filters
            <.icon name="hero-chevron-down-mini" class="size-3.5" />
          </button>
          <span id="triage-filter-summary" class="n-tri__summary">
            {filter_summary(@filters)}
          </span>
        </div>

        <%!-- Closed by default and on every load; the summary beside the
        toggle says what is active. JS.toggle keeps it open across patches. --%>
        <.panel id="triage-filters-panel" label="Filters" class="hidden">
          <.form
            for={@filter_form}
            id="triage-filters"
            phx-change="filter"
            class="n-tri__filters"
          >
            <%!-- Checkbox groups rather than multi-selects: a select box clips its
            options, so a selected status can sit out of sight. --%>
            <fieldset class="n-tri__fieldset">
              <legend class="n-lab">Status</legend>
              <label :for={{atom, label} <- @statuses} class="n-tri__check">
                <input
                  type="checkbox"
                  id={"filter-status-#{atom}"}
                  name="f[status][]"
                  value={atom}
                  checked={Atom.to_string(atom) in @filter_form[:status].value}
                /> {label}
              </label>
            </fieldset>
            <fieldset class="n-tri__fieldset">
              <legend class="n-lab">Severity</legend>
              <label :for={severity <- @severities} class="n-tri__check">
                <input
                  type="checkbox"
                  id={"filter-severity-#{severity}"}
                  name="f[severity][]"
                  value={severity}
                  checked={severity in @filter_form[:severity].value}
                /> {severity}
              </label>
            </fieldset>
            <%!-- Native datalists: searchable, keyboard-friendly, and still
            free text, so the package search keeps matching substrings. The
            value is the plain name; the label carries the count. --%>
            <label for={@filter_form[:analysis].id} class="n-adm__field">
              <span class="n-lab">Type</span>
              <input
                type="text"
                id={@filter_form[:analysis].id}
                name={@filter_form[:analysis].name}
                value={@filter_form[:analysis].value}
                list="triage-type-options"
                autocomplete="off"
                phx-debounce="300"
                class="n-input"
              />
            </label>
            <datalist id="triage-type-options">
              <option
                :for={{name, count} <- @filter_options.analyses}
                value={name}
                label={"#{name} (#{count})"}
              />
            </datalist>
            <label for={@filter_form[:package].id} class="n-adm__field">
              <span class="n-lab">Package</span>
              <input
                type="text"
                id={@filter_form[:package].id}
                name={@filter_form[:package].name}
                value={@filter_form[:package].value}
                list="triage-package-options"
                autocomplete="off"
                phx-debounce="300"
                data-triage-search
                class="n-input"
              />
            </label>
            <datalist id="triage-package-options">
              <option
                :for={{name, count} <- @filter_options.packages}
                value={name}
                label={"#{name} (#{count})"}
              />
            </datalist>
          </.form>
        </.panel>

        <.panel id="triage-shortcuts" label="Keyboard shortcuts" class="hidden">
          <dl class="n-tri__keys">
            <div>
              <dt><kbd class="n-kbd">j</kbd> <kbd class="n-kbd">k</kbd> / arrows</dt>
              <dd>next / previous row</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">Enter</kbd> <kbd class="n-kbd">o</kbd></dt>
              <dd>expand or collapse a check, package or type</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">c</kbd></dt>
              <dd>confirmed</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">f</kbd></dt>
              <dd>false positive</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">r</kbd></dt>
              <dd>reported</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">i</kbd></dt>
              <dd>ignored</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">n</kbd></dt>
              <dd>new</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">x</kbd></dt>
              <dd>select a finding</dd>
            </div>
            <div>
              <dt><kbd class="n-kbd">/</kbd></dt>
              <dd>search packages</dd>
            </div>
            <div>
              <dt>
                <kbd class="n-kbd">?</kbd> <kbd class="n-kbd">Ctrl</kbd> <kbd class="n-kbd">?</kbd>
              </dt>
              <dd>show or hide this panel (Ctrl+? also while typing)</dd>
            </div>
          </dl>
          <p class="n-panel__hint">
            On a finding, a status key sets that finding. On a check row, or a package or type
            header, it sets that group's new findings within the filters, after a confirm; it
            does nothing when there are none. Either way focus moves on: to the next row, or
            past the group's findings.
          </p>
        </.panel>
      </div>

      <.panel id="triage-panel" title={list_title(@view)} body={false}>
        <:aside>
          <button
            :if={@view in [:packages, :types]}
            type="button"
            id="groups-collapse-all"
            phx-click={fold_all(false)}
            class="n-btn n-btn--xs n-btn--ghost"
          >
            <.icon name="hero-chevron-double-up-mini" class="size-3.5" /> Collapse all
          </button>
          <button
            :if={@view in [:packages, :types]}
            type="button"
            id="groups-expand-all"
            phx-click={fold_all(true)}
            class="n-btn n-btn--xs n-btn--ghost"
          >
            <.icon name="hero-chevron-double-down-mini" class="size-3.5" /> Expand all
          </button>
          <form id="triage-sort" phx-change="sort" class="n-tri__sort">
            <label for="triage-sort-select" class="n-lab">Sort</label>
            <select id="triage-sort-select" name="sort" class="n-select n-tri__sel">
              <option
                :for={{value, atom, label} <- sorts(@view)}
                value={value}
                selected={atom == @sort}
              >
                {label}
              </option>
            </select>
          </form>
          <button
            type="button"
            id="triage-shortcuts-toggle"
            phx-click={JS.toggle(to: "#triage-shortcuts")}
            class="n-btn n-btn--xs n-btn--ghost"
          >
            Shortcuts <kbd class="n-kbd">?</kbd>
          </button>
        </:aside>

        <%!-- `.TriageKeys` works over every [data-triage-row] in here. --%>
        <div id="triage-list" phx-hook=".TriageKeys" class="n-tri">
          <%= if @view in [:findings, :packages, :types] do %>
            <div class="n-tri__selectall">
              <label class="n-tri__check">
                <input
                  type="checkbox"
                  id="select-all"
                  phx-click="select_all"
                  checked={@shown_ids != [] and MapSet.size(@selected) == length(@shown_ids)}
                /> Select all shown
              </label>
              <span :if={@total > @shown} id="triage-shown">
                Showing {@shown} of {@total}. Narrow the filters to see the rest.
              </span>
            </div>

            <%!-- Only once something is selected: until then it is noise. --%>
            <.form
              :if={MapSet.size(@selected) > 0}
              for={to_form(%{}, as: :bulk)}
              id="bulk-form"
              phx-submit="bulk"
            >
              <.bulk_bar count={MapSet.size(@selected)}>
                <select
                  id="bulk-status"
                  name="bulk[status]"
                  aria-label="Status for the selected findings"
                  class="n-select n-tri__sel"
                >
                  <option value="">Set status…</option>
                  {Phoenix.HTML.Form.options_for_select(@status_options, nil)}
                </select>
                <input
                  id="bulk-note"
                  name="bulk[note]"
                  type="text"
                  value=""
                  placeholder="Note (optional)"
                  aria-label="Note for the selected findings"
                  class="n-input n-tri__note"
                />
                <button
                  type="submit"
                  class="n-btn n-btn--xs"
                  data-confirm={"Set the status of #{findings(MapSet.size(@selected))}?"}
                >
                  Apply to selected
                </button>
              </.bulk_bar>
            </.form>

            <%!-- A ledger of rows rather than a <table>: each row is its own
            form, and the package and type folds show rows as flex. --%>
            <div class="n-tblbox">
              <div class="n-tri__ledger">
                <div class="n-tri__head" aria-hidden="true">
                  <span class="n-tri__boxcol"></span>
                  <span class="n-tri__line">
                    <span>Severity</span>
                    <span>{if @view == :packages, do: "Type", else: "Package"}</span>
                    <span>Finding</span>
                    <span>Location</span>
                    <span>Status</span>
                  </span>
                </div>
                <div id="findings" phx-update="stream" class="n-tri__rows">
                  <div id="findings-empty" class="n-tri__empty">
                    No findings match these filters.
                  </div>
                  <%= for {dom_id, item} <- @streams.findings do %>
                    <%!-- By package: the package leads its findings. A keyboard
                    item like a check row: Enter/o fold it, a status key sets its
                    new findings. `data-new` is 0 when there are none or new is
                    filtered out. --%>
                    <div
                      :if={item[:header]}
                      id={dom_id}
                      data-package-header
                      data-triage-row
                      data-package-key={item.header}
                      data-group-key={item.header}
                      data-new={
                        if group_new_scope?(@filters, item.summary), do: item.summary.new, else: 0
                      }
                      tabindex="-1"
                      class="n-tri__group"
                    >
                      <div class="n-tri__gname">
                        <%!-- Folding is client-side: the rows are already on the
                        page, and JS commands stay applied across patches. --%>
                        <button
                          type="button"
                          id={"package-toggle-#{item.header}"}
                          data-group-toggle
                          phx-click={fold_group("package", item.header)}
                          aria-expanded="true"
                          aria-label={"Fold #{item.header}"}
                          class="n-tri__fold"
                        >
                          <span
                            id={"package-chevron-#{item.header}"}
                            data-group-chevron
                            class="n-tri__chev"
                          >
                            <.icon name="hero-chevron-down-mini" class="size-4" />
                          </span>
                        </button>
                        <.link navigate={~p"/packages/#{item.header}"} class="n-tri__gtitle">
                          {item.header}
                        </.link>
                        <span class="n-tri__gmeta">
                          {findings(item.summary.count)} · {item.summary.new} new
                          <span :if={item.summary.version}>· {item.summary.version}</span>
                        </span>
                        <%!-- A big package is cut off so the others still show;
                        the package filter gives it the whole page. --%>
                        <span
                          :if={item.summary.count > item.shown}
                          id={"package-shown-#{item.header}"}
                          class="n-tri__gmeta"
                        >
                          · Showing {item.shown} of {item.summary.count}.
                          <.link patch={
                            triage_path(%{@filters | package: item.header}, :packages, @sort)
                          }>
                            Show only {item.header}
                          </.link>
                        </span>
                      </div>
                      <%!-- The package's group action, as on an expanded check: one
                      button per scope so each confirm names its exact count. --%>
                      <.form
                        for={to_form(%{}, as: :package)}
                        id={"package-form-#{item.header}"}
                        phx-submit="triage_package"
                        class="n-tri__gform"
                      >
                        <input type="hidden" name="package[name]" value={item.header} />
                        <select
                          id={"package-status-#{item.header}"}
                          name="package[status]"
                          aria-label="Status for the package"
                          class="n-select n-tri__sel"
                        >
                          <option value="">Set package…</option>
                          {Phoenix.HTML.Form.options_for_select(@status_options, nil)}
                        </select>
                        <input
                          id={"package-note-#{item.header}"}
                          name="package[note]"
                          type="text"
                          value=""
                          placeholder="Note (optional)"
                          class="n-input n-tri__note"
                        />
                        <button
                          :if={group_new_scope?(@filters, item.summary)}
                          type="submit"
                          id={"package-apply-new-#{item.header}"}
                          name="package[scope]"
                          value="new"
                          class="n-btn n-btn--xs"
                          data-confirm={"Set the status of #{item.summary.new} new #{noun(item.summary.new)} in #{item.header}?"}
                        >
                          Apply to {item.summary.new} new
                        </button>
                        <button
                          type="submit"
                          id={"package-apply-all-#{item.header}"}
                          name="package[scope]"
                          value="all"
                          class="n-btn n-btn--xs n-btn--ghost"
                          data-confirm={"Set the status of all #{findings(item.summary.count)} in #{item.header}?"}
                        >
                          Apply to all {item.summary.count}
                        </button>
                      </.form>
                    </div>
                    <.type_header
                      :if={item[:type_group]}
                      id={dom_id}
                      item={item}
                      filters={@filters}
                      sort={@sort}
                      status_options={@status_options}
                    />
                    <.finding_row
                      :if={item[:triage]}
                      id={dom_id}
                      t={item.triage}
                      stale?={item.stale?}
                      selected={MapSet.member?(@selected, item.triage.id)}
                      selectable
                      in_package={@view == :packages}
                      group_row={group_row(@view, item.triage)}
                      status_options={@status_options}
                    />
                  <% end %>
                </div>
              </div>
            </div>
          <% else %>
            <div class="n-tblbox">
              <div class="n-tri__ledger">
                <div class="n-tri__head" aria-hidden="true">
                  <span class="n-tri__cline">
                    <span></span>
                    <span>Severity</span>
                    <span>Type</span>
                    <span>Check</span>
                    <span>Findings</span>
                  </span>
                </div>
                <div id="checks" phx-update="stream" class="n-tri__rows">
                  <div id="checks-empty" class="n-tri__empty">
                    No findings match these filters.
                  </div>
                  <%= for {dom_id, item} <- @streams.checks do %>
                    <%!-- Sorted by type, each type opens with a quiet header. --%>
                    <div
                      :if={item[:type_header]}
                      id={dom_id}
                      data-type-header
                      class="n-tri__typehead"
                    >
                      {item.type_header}
                    </div>
                    <.check_row
                      :if={!item[:type_header]}
                      id={dom_id}
                      key={item.id}
                      c={item.check}
                      rows={item.rows}
                      filters={@filters}
                      status_options={@status_options}
                    />
                  <% end %>
                </div>
              </div>
            </div>
          <% end %>
        </div>
      </.panel>

      <p id="triage-export" class="n-panel__hint">
        Export NDJSON (one run per line):
        <a href={~p"/admin/argus/export.ndjson"}>latest run per package</a>
        · <a href={~p"/admin/argus/export.ndjson?scope=all"}>every run</a>
      </p>
    </.admin_layout>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".TriageKeys">
      // Keyboard triage over every [data-triage-row] in the list. Each key
      // pushes the same server events the forms and checkboxes do, so this
      // holds no state beyond which row has focus -- real DOM focus, which
      // survives LiveView patches where a class set from here would not.
      const STATUS_KEYS = {c: "confirmed", f: "false_positive", r: "reported", i: "ignored", n: "new"}
      const STATUS_LABELS = {
        confirmed: "confirmed",
        false_positive: "false positive",
        reported: "reported",
        ignored: "ignored",
        new: "new"
      }

      export default {
        mounted() {
          this.focused = null
          this.index = null
          this.onKey = e => this.handleKey(e)
          this.onFocus = e => this.remember(e.target.closest && e.target.closest("[data-triage-row]"))
          // A pointer press anywhere hands focus to the user: from then on a
          // drop to <body> is theirs, not ours to take back. Pressing on a row
          // focuses it (tabindex -1), which `focusin` remembers again.
          this.onPointer = () => (this.focused = null)
          window.addEventListener("keydown", this.onKey)
          document.addEventListener("pointerdown", this.onPointer, true)
          this.el.addEventListener("focusin", this.onFocus)
          // A patch can take the focused row's focus with it to <body>: the
          // row is removed (it left the filter), replaced, or moved by the
          // DOM patch -- Chrome blurs a focused node that is moved even though
          // it stays in the page. Not every such patch reaches `updated()`, so
          // watch the subtree too.
          this.observer = new MutationObserver(() => this.restore())
          this.observer.observe(this.el, {childList: true, subtree: true})
        },
        updated() {
          this.restore()
        },
        destroyed() {
          window.removeEventListener("keydown", this.onKey)
          document.removeEventListener("pointerdown", this.onPointer, true)
          this.observer.disconnect()
        },
        // Rows of a folded package or type are hidden (display: none) and skipped.
        rows() {
          return Array.from(this.el.querySelectorAll("[data-triage-row]")).filter(
            r => r.style.display !== "none"
          )
        },
        current() {
          const active = document.activeElement
          return active && active.closest ? active.closest("[data-triage-row]") : null
        },
        remember(row) {
          if (!row) return
          this.focused = row
          this.index = this.rows().indexOf(row)
        },
        focusAt(at) {
          const rows = this.rows()
          if (rows.length === 0) return
          const row = rows[Math.min(Math.max(at, 0), rows.length - 1)]
          row.focus()
          row.scrollIntoView({block: "nearest"})
          this.remember(row)
        },
        // Puts focus back on the row the keyboard last chose, after a patch
        // dropped it to <body>: the same node if it is still in the page, else
        // its re-rendered node by id, else whatever row now sits at its index.
        restore() {
          const active = document.activeElement
          if ((active && active !== document.body) || !this.focused) return
          const same = this.focused.isConnected ? this.focused : document.getElementById(this.focused.id)

          if (same && this.el.contains(same)) {
            same.focus({preventScroll: true})
            this.remember(same)
          } else if (this.index !== null) {
            this.focusAt(this.index)
          }
        },
        move(by) {
          const at = this.rows().indexOf(this.current())
          this.focusAt(at < 0 ? (by > 0 ? 0 : this.rows().length - 1) : at + by)
        },
        // After a status: the next row, or the previous one from the last.
        advance(row) {
          const rows = this.rows()
          const at = rows.indexOf(row)
          this.focusAt(at + 1 < rows.length ? at + 1 : at - 1)
        },
        // After a group key: the next row outside the group, so the next key
        // lands on the next check or group, not on a finding just set (or
        // on one that is about to leave the list with its header).
        advancePast(row, inGroup) {
          const rows = this.rows()
          const at = rows.indexOf(row)
          const next = rows.findIndex((r, i) => i > at && !inGroup(r))
          this.focusAt(next >= 0 ? next : at - 1)
        },
        checkIdent(row) {
          const {analysis, title, severity} = row.dataset
          return {analysis, title, severity}
        },
        // A status key on a check row sets the check's new findings within the
        // filters, through the same group action as its "Apply to N new"
        // button. `data-new` is 0 when there are none or new is filtered out.
        setCheckStatus(row, status) {
          const count = parseInt(row.dataset.new, 10) || 0
          if (count === 0) return
          const noun = count === 1 ? "finding" : "findings"
          const question = `Set the status of ${count} new ${noun} of this check to ${STATUS_LABELS[status]}?`
          if (!window.confirm(question)) return
          this.pushEvent("triage_check", {check: {...this.checkIdent(row), status, scope: "new", note: ""}})
          const check = row.closest("[data-check]")
          this.advancePast(row, r => check.contains(r))
        },
        // The same on a package or type header, through its "Apply to N new".
        // Its rows carry the header's group key in `data-group-row`.
        setGroupStatus(row, status) {
          const count = parseInt(row.dataset.new, 10) || 0
          if (count === 0) return
          const noun = count === 1 ? "finding" : "findings"
          const {packageKey, typeKey, groupKey} = row.dataset
          const [event, param, name, where] = packageKey !== undefined
            ? ["triage_package", "package", packageKey, `in ${packageKey}`]
            : ["triage_type", "type", typeKey, `of type ${typeKey}`]
          const question = `Set the status of ${count} new ${noun} ${where} to ${STATUS_LABELS[status]}?`
          if (!window.confirm(question)) return
          this.pushEvent(event, {[param]: {name, status, scope: "new", note: ""}})
          this.advancePast(row, r => r.dataset.groupRow === groupKey)
        },
        // The package search lives in the folded filters panel: open it first
        // (through its own toggle, so the panel's state stays LiveView's).
        focusSearch() {
          const search = document.querySelector("[data-triage-search]")
          if (!search) return
          if (search.offsetParent === null) {
            const toggle = document.getElementById("triage-filters-toggle")
            if (toggle) toggle.click()
          }
          requestAnimationFrame(() => search.focus())
        },
        // Typing in a field is never a shortcut; a focused checkbox still is,
        // since clicking one to select a row moves focus onto it.
        typing(target) {
          return target.closest && target.closest(
            "textarea, select, [contenteditable], input:not([type=checkbox]):not([type=radio])"
          )
        },
        // Escape leaves a field for the list: the last row, or the first.
        leaveField(target) {
          target.blur()
          if (this.focused && this.focused.isConnected) this.focused.focus()
          else this.focusAt(this.index === null ? 0 : this.index)
        },
        toggleShortcuts() {
          const panel = document.getElementById("triage-shortcuts")
          if (panel) this.js().toggle(panel)
        },
        handleKey(e) {
          // Ctrl+? (Ctrl+Shift+/) toggles the panel from anywhere, even while
          // typing in a filter. Ctrl rather than Cmd: Cmd+? is the browser's
          // Help menu on macOS and never reaches the page.
          if (e.ctrlKey && !e.metaKey && !e.altKey && (e.key === "?" || (e.shiftKey && e.code === "Slash"))) {
            this.toggleShortcuts()
            e.preventDefault()
            return
          }
          if (e.metaKey || e.ctrlKey || e.altKey) return
          if (this.typing(e.target)) {
            if (e.key === "Escape") {
              this.leaveField(e.target)
              e.preventDefault()
            }
            return
          }
          const row = this.current()

          // Arrows scroll the page as usual unless a finding has focus.
          if (e.key === "j" || (e.key === "ArrowDown" && row)) {
            this.move(1)
          } else if (e.key === "k" || (e.key === "ArrowUp" && row)) {
            this.move(-1)
          } else if (e.key === "/") {
            this.focusSearch()
          } else if (e.key === "?") {
            this.toggleShortcuts()
          } else if (row && row.dataset.checkKey && (e.key === "o" || (e.key === "Enter" && e.target === row))) {
            // Enter only on the row itself: on its buttons it still clicks them.
            this.pushEvent("toggle_check", this.checkIdent(row))
          } else if (row && row.dataset.groupKey && (e.key === "o" || (e.key === "Enter" && e.target === row))) {
            // Runs the toggle's own JS command, so the fold stays client-side.
            const toggle = row.querySelector("[data-group-toggle]")
            if (toggle) toggle.click()
          } else if (STATUS_KEYS[e.key] && row && row.dataset.groupKey) {
            this.setGroupStatus(row, STATUS_KEYS[e.key])
          } else if (STATUS_KEYS[e.key] && row && row.dataset.checkKey) {
            this.setCheckStatus(row, STATUS_KEYS[e.key])
          } else if (STATUS_KEYS[e.key] && row) {
            this.pushEvent("set_status", {id: row.dataset.id, status: STATUS_KEYS[e.key]})
            this.advance(row)
          } else if (e.key === "x" && row && row.dataset.id) {
            this.pushEvent("toggle_select", {id: row.dataset.id})
          } else {
            return
          }
          e.preventDefault()
        }
      }
    </script>
    """
  end

  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :c, :map, required: true, doc: "the check, from `Catalog.triage_checks/1`"
  attr :rows, :any, required: true, doc: "nil when collapsed, else `{rows, total}`"
  attr :filters, :map, required: true
  attr :status_options, :list, required: true

  defp check_row(assigns) do
    ~H"""
    <div id={@id} data-check class="n-tri__checkrow">
      <%!-- The check's keyboard item: `.TriageKeys` reads its identity
      and how many new findings a status key would set (0 when new is
      filtered out, so the key does nothing). --%>
      <div
        id={"#{@id}-item"}
        data-triage-row
        data-check-key={@key}
        data-analysis={@c.analysis}
        data-title={@c.title}
        data-severity={@c.severity}
        data-new={if new_scope?(@filters, @c), do: @c.by_status.new, else: 0}
        tabindex="-1"
        class="n-tri__item"
      >
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click="toggle_check"
          phx-value-analysis={@c.analysis}
          phx-value-title={@c.title}
          phx-value-severity={@c.severity}
          aria-expanded={to_string(@rows != nil)}
          class="n-tri__cline n-tri__toggle"
        >
          <.icon
            name={if @rows, do: "hero-chevron-down-mini", else: "hero-chevron-right-mini"}
            class="size-4 n-tri__muted"
          />
          <span><span class={["n-pill", severity_class(@c.severity)]}>{@c.severity}</span></span>
          <span class="n-tri__cell"><span class="n-tag">{@c.analysis}</span></span>
          <span class="n-tri__title" title={@c.title}>{@c.title}</span>
          <span class="n-tri__sum">
            <span data-check-summary>{check_summary(@c)}</span>
            <span aria-hidden="true"> · </span>
            <span data-check-packages class="n-tri__mono">
              {package_list(@c.package_names)}
            </span>
          </span>
        </button>
      </div>

      <div :if={@rows} id={"#{@id}-findings"} class="n-tri__expand">
        <%!-- The group action lives with the findings it touches, so
        a collapsed check is one quiet line. --%>
        <.form
          for={to_form(%{}, as: :check)}
          id={"check-form-#{@key}"}
          phx-submit="triage_check"
          class="n-tri__gform"
        >
          <input type="hidden" name="check[analysis]" value={@c.analysis} />
          <input type="hidden" name="check[title]" value={@c.title} />
          <input type="hidden" name="check[severity]" value={@c.severity} />
          <span class="n-tri__muted">Set the check:</span>
          <select
            id={"check-status-#{@key}"}
            name="check[status]"
            aria-label="Status for the check"
            class="n-select n-tri__sel"
          >
            <option value="">Set status…</option>
            {Phoenix.HTML.Form.options_for_select(@status_options, nil)}
          </select>
          <input
            id={"check-note-#{@key}"}
            name="check[note]"
            type="text"
            value=""
            placeholder="Note (optional)"
            class="n-input n-tri__note"
          />
          <%!-- One button per scope, so each confirm can name the
          exact number it touches. "only new" is first, so Enter in
          the note takes the narrower one; it is absent when the
          filters or the check leave no new finding for it to set. --%>
          <button
            :if={new_scope?(@filters, @c)}
            type="submit"
            id={"check-apply-new-#{@key}"}
            name="check[scope]"
            value="new"
            class="n-btn n-btn--xs"
            data-confirm={"Set the status of #{@c.by_status.new} new #{noun(@c.by_status.new)} of this check?"}
          >
            Apply to {@c.by_status.new} new
          </button>
          <button
            type="submit"
            id={"check-apply-all-#{@key}"}
            name="check[scope]"
            value="all"
            class="n-btn n-btn--xs n-btn--ghost"
            data-confirm={"Set the status of all #{findings(@c.count)} of this check?"}
          >
            Apply to all {@c.count}
          </button>
          <span :if={@c.confidence} class="n-tri__muted">
            confidence up to {text(@c.confidence)}
          </span>
        </.form>
        <p :if={elem(@rows, 1) > length(elem(@rows, 0))} class="n-tri__muted">
          Showing {length(elem(@rows, 0))} of {elem(@rows, 1)}.
        </p>
        <div
          :for={[%{triage: first} | _] = group <- by_package(elem(@rows, 0))}
          id={"#{@id}-package-#{first.package_name}"}
          class="n-tri__subgroup"
        >
          <div class="n-tri__subhead">
            <.link navigate={~p"/packages/#{first.package_name}"}>
              {first.package_name}
            </.link>
            <span>· {findings(length(group))}</span>
          </div>
          <.finding_row
            :for={%{triage: t, stale?: stale?} <- group}
            id={"finding-#{t.id}"}
            t={t}
            stale?={stale?}
            in_check
            status_options={@status_options}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true

  attr :item, :map,
    required: true,
    doc: "a type group: `type_group`, `key`, `summary` and `shown`"

  attr :filters, :map, required: true
  attr :sort, :atom, required: true
  attr :status_options, :list, required: true

  # By type: the type leads its findings, as a package header does by
  # package. A keyboard item: Enter/o fold it, a status key sets its new
  # findings (`data-new` is 0 when there are none or new is filtered out).
  # `data-type-key` is the name the group action sends; `data-group-key` the
  # selector-safe key its rows carry.
  defp type_header(assigns) do
    assigns =
      assign(assigns,
        name: assigns.item.type_group,
        key: assigns.item.key,
        summary: assigns.item.summary
      )

    ~H"""
    <div
      id={@id}
      data-type-group
      data-triage-row
      data-type-key={@name}
      data-group-key={@key}
      data-new={if group_new_scope?(@filters, @summary), do: @summary.new, else: 0}
      tabindex="-1"
      class="n-tri__group"
    >
      <div class="n-tri__gname">
        <button
          type="button"
          id={"type-group-toggle-#{@key}"}
          data-group-toggle
          phx-click={fold_group("type-group", @key)}
          aria-expanded="true"
          aria-label={"Fold #{@name}"}
          class="n-tri__fold"
        >
          <span id={"type-group-chevron-#{@key}"} data-group-chevron class="n-tri__chev">
            <.icon name="hero-chevron-down-mini" class="size-4" />
          </span>
        </button>
        <%!-- There is no page per type: the name narrows the Type filter. --%>
        <.link
          patch={triage_path(%{@filters | analysis: @name}, :types, @sort)}
          title={"Show only #{@name}"}
          class="n-tri__gtitle"
        >
          {@name}
        </.link>
        <span class="n-tri__gmeta">
          {findings(@summary.count)} · {@summary.new} new · {packages(@summary.packages)}
        </span>
        <%!-- A big type is cut off so the others still show; the Type filter
        gives it the whole page. --%>
        <span
          :if={@summary.count > @item.shown}
          id={"type-group-shown-#{@key}"}
          class="n-tri__gmeta"
        >
          · Showing {@item.shown} of {@summary.count}.
          <.link patch={triage_path(%{@filters | analysis: @name}, :types, @sort)}>
            Show only {@name}
          </.link>
        </span>
      </div>
      <.form
        for={to_form(%{}, as: :type)}
        id={"type-form-#{@key}"}
        phx-submit="triage_type"
        class="n-tri__gform"
      >
        <input type="hidden" name="type[name]" value={@name} />
        <select
          id={"type-status-#{@key}"}
          name="type[status]"
          aria-label="Status for the type"
          class="n-select n-tri__sel"
        >
          <option value="">Set type…</option>
          {Phoenix.HTML.Form.options_for_select(@status_options, nil)}
        </select>
        <input
          id={"type-note-#{@key}"}
          name="type[note]"
          type="text"
          value=""
          placeholder="Note (optional)"
          class="n-input n-tri__note"
        />
        <button
          :if={group_new_scope?(@filters, @summary)}
          type="submit"
          id={"type-apply-new-#{@key}"}
          name="type[scope]"
          value="new"
          class="n-btn n-btn--xs"
          data-confirm={"Set the status of #{@summary.new} new #{noun(@summary.new)} of type #{@name}?"}
        >
          Apply to {@summary.new} new
        </button>
        <button
          type="submit"
          id={"type-apply-all-#{@key}"}
          name="type[scope]"
          value="all"
          class="n-btn n-btn--xs n-btn--ghost"
          data-confirm={"Set the status of all #{findings(@summary.count)} of type #{@name}?"}
        >
          Apply to all {@summary.count}
        </button>
      </.form>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :t, FindingTriage, required: true
  attr :stale?, :boolean, default: false
  attr :selectable, :boolean, default: false
  attr :selected, :boolean, default: false
  attr :in_check, :boolean, default: false, doc: "inside an expanded check, which names the check"

  attr :in_package, :boolean,
    default: false,
    doc: "under a package header, which names the package"

  attr :group_row, :string,
    default: nil,
    doc: "the key of the package or type header that folds this row"

  attr :status_options, :list, required: true

  # One line per finding: what and where, and its status. Everything else --
  # the note, the source link, versions and argus's own details -- is behind
  # "Details". The form wraps both so the note still saves with the status;
  # the selection checkbox stays outside it, as it is not a triage field.
  # Rows alternate faintly (`.n-tri__row`): long lists of near-identical
  # findings are easier to follow across to their status select.
  defp finding_row(assigns) do
    assigns = assign(assigns, :source_url, FindingTriage.source_url(assigns.t))

    ~H"""
    <div
      id={@id}
      data-triage-row
      data-id={@t.id}
      data-group-row={@group_row}
      tabindex="-1"
      class={["n-tri__row", @selected && "is-selected"]}
    >
      <input
        :if={@selectable}
        type="checkbox"
        id={"select-#{@t.id}"}
        phx-click="toggle_select"
        phx-value-id={@t.id}
        checked={@selected}
        aria-label="Select finding"
        class="n-tri__box"
      />
      <.form
        for={to_form(%{"status" => Atom.to_string(@t.status), "note" => @t.note}, as: :triage)}
        id={"triage-form-#{@t.id}"}
        phx-change="triage"
        class="n-tri__form"
      >
        <input type="hidden" name="finding_id" value={@t.id} />
        <div class={["n-tri__line", @in_check && "n-tri__line--check"]}>
          <%= if @in_check do %>
            <span class="n-tri__loc" title={location(@t)}>{location(@t)}</span>
            <span class="n-tri__what">
              <span class="n-tri__title" title={line_text(@t)}>{line_text(@t)}</span>
              <span :if={@stale?} class="n-pill n-pill--skipped">no longer seen</span>
              <span :if={@t.note} class="n-tri__rownote">{@t.note}</span>
            </span>
          <% else %>
            <span><span class={["n-pill", severity_class(@t.severity)]}>{@t.severity}</span></span>
            <span class="n-tri__cell">
              <.link
                :if={!@in_package}
                navigate={~p"/packages/#{@t.package_name}"}
                class="n-tri__mono"
              >
                {@t.package_name}
              </.link>
              <span :if={@in_package} class="n-tag">{@t.analysis}</span>
            </span>
            <span class="n-tri__what">
              <span class="n-tri__title" title={@t.title}>{@t.title}</span>
              <span :if={@stale?} class="n-pill n-pill--skipped">no longer seen</span>
              <span :if={@t.note} class="n-tri__rownote">{@t.note}</span>
            </span>
            <%!-- The location gives way before the title does. --%>
            <span class="n-tri__loc" title={location(@t)}>{location(@t)}</span>
          <% end %>
          <select
            id={"triage-status-#{@t.id}"}
            name="triage[status]"
            aria-label="Status"
            class="n-select n-tri__sel"
          >
            {Phoenix.HTML.Form.options_for_select(@status_options, Atom.to_string(@t.status))}
          </select>
        </div>
        <details class="n-tri__details">
          <summary>Details</summary>
          <div class="n-tri__detailbody">
            <div class="n-tri__detailtop">
              <input
                id={"triage-note-#{@t.id}"}
                name="triage[note]"
                type="text"
                value={@t.note}
                placeholder="Note"
                aria-label="Note"
                phx-debounce="500"
                class="n-input n-tri__noteinput"
              />
              <a
                :if={@source_url}
                id={"source-#{@t.id}"}
                href={@source_url}
                target="_blank"
                rel="noopener noreferrer"
              >
                view source <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
              </a>
            </div>
            <p :if={!@in_check} class="n-tri__mono">{@t.analysis}</p>
            <p :if={@in_check}>{@t.title}</p>
            <p :if={text(@t.finding["at_label"])}>{text(@t.finding["at_label"])}</p>
            <p :if={text(@t.finding["detail"])}>{text(@t.finding["detail"])}</p>
            <ul :if={hints(@t.finding) != []} class="n-tri__hints">
              <li :for={hint <- hints(@t.finding)}>{hint}</li>
            </ul>
            <dl class="n-tri__facts">
              <dt>versions</dt>
              <dd class="n-tri__mono">{@t.first_seen_version} → {@t.last_seen_version}</dd>
              <dt :if={text(@t.finding["confidence"])}>confidence</dt>
              <dd :if={text(@t.finding["confidence"])}>{text(@t.finding["confidence"])}</dd>
              <dt :if={texts(@t.finding["provenance"]) != []}>provenance</dt>
              <dd :if={texts(@t.finding["provenance"]) != []}>
                {Enum.join(texts(@t.finding["provenance"]), ", ")}
              </dd>
              <dt :if={@t.updated_by}>triaged by</dt>
              <dd :if={@t.updated_by}>{@t.updated_by}</dd>
            </dl>
            <ul :if={related(@t.finding) != []} class="n-tri__mono">
              <li :for={rel <- related(@t.finding)}>
                {rel.label}<span :if={rel.label && location(rel)}> — </span>{location(rel)}
              </li>
            </ul>
          </div>
        </details>
      </.form>
    </div>
    """
  end
end
