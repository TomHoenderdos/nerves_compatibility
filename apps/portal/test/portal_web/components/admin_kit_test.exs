defmodule PortalWeb.AdminKitTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PortalWeb.AdminKit

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp texts(nodes), do: Enum.map(nodes, &String.trim(LazyHTML.text(&1)))
  defp attr_of(nodes, name), do: LazyHTML.attribute(nodes, name)

  describe "panel/1" do
    test "a titled section with a head, an aside and a padded body" do
      assigns = %{}

      doc =
        doc(~H"""
        <.panel id="recent-failures" title="Recent failures" data-test="x">
          <:aside><span class="n-lab">12 rows</span></:aside>
          <p id="inside">rows</p>
        </.panel>
        """)

      section = LazyHTML.query(doc, ~s(section#recent-failures.n-panel[data-test="x"]))
      assert Enum.count(section) == 1
      assert attr_of(section, "aria-labelledby") == ["recent-failures-title"]

      assert texts(
               LazyHTML.query(doc, "#recent-failures > .n-panel__head > h2#recent-failures-title")
             ) ==
               ["Recent failures"]

      assert texts(LazyHTML.query(doc, ".n-panel__head > .n-panel__aside .n-lab")) == ["12 rows"]

      assert LazyHTML.query(doc, "#recent-failures > .n-panel__body > #inside") |> Enum.count() ==
               1

      refute attr_of(section, "class") |> hd() =~ "n-panel--strong"
    end

    test "body={false} puts the content straight in the panel, for edge-to-edge tables" do
      assigns = %{}

      doc =
        doc(~H"""
        <.panel id="p" title="Rows" body={false}>
          <div id="tbl" class="n-tblbox"></div>
        </.panel>
        """)

      assert LazyHTML.query(doc, "#p > #tbl") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#p .n-panel__body") |> Enum.count() == 0
    end

    test "strong takes the ink variant; without a title it is labelled by `label`" do
      assigns = %{}

      doc =
        doc(~H"""
        <.panel id="temp-pw" label="Temporary password" strong>secret</.panel>
        """)

      section = LazyHTML.query(doc, "section#temp-pw.n-panel.n-panel--strong")
      assert Enum.count(section) == 1
      assert attr_of(section, "aria-label") == ["Temporary password"]
      assert LazyHTML.query(doc, "section[aria-labelledby]") |> Enum.count() == 0
      assert LazyHTML.query(doc, ".n-panel__head") |> Enum.count() == 0
    end
  end

  describe "kpis/1 and kpi/1" do
    test "cells with a value and a label; a cell with href is a link" do
      assigns = %{}

      doc =
        doc(~H"""
        <.kpis id="today" cols={5}>
          <.kpi value={3} label="Needs review" href="/admin/queue" id="kpi-review" />
          <.kpi value="23,604" label="On hex" />
          <.kpi value="12 min ago" label="Update check" text />
        </.kpis>
        """)

      grid = LazyHTML.query(doc, "div#today.n-kpis")
      assert attr_of(grid, "style") == ["--n-kpis: 5"]

      link = LazyHTML.query(doc, ~s(#today > a#kpi-review.n-kpi[href="/admin/queue"]))
      assert texts(LazyHTML.query(link, ".n-kpi__value")) == ["3"]
      assert texts(LazyHTML.query(link, ".n-kpi__label")) == ["Needs review"]

      assert LazyHTML.query(doc, "#today > div.n-kpi") |> Enum.count() == 2
      assert LazyHTML.query(doc, "#today > .n-kpi--text") |> Enum.count() == 1
    end

    test "class and style merge with the kit's own" do
      assigns = %{}

      doc =
        doc(~H"""
        <.kpis cols={3} style="margin-top: 4px" class="extra">
          <.kpi value="1" label="One" class="cell" />
          <.kpi value="2" label="Two" href="/admin" class="cell" />
        </.kpis>
        """)

      grid = LazyHTML.query(doc, ".n-kpis.extra")
      assert attr_of(grid, "style") == ["--n-kpis: 3; margin-top: 4px"]
      assert LazyHTML.query(doc, "div.n-kpi.cell, a.n-kpi.cell") |> Enum.count() == 2

      plain = doc(~H|<.kpis style="gap: 0"><.kpi value="1" label="One" /></.kpis>|)
      assert LazyHTML.query(plain, ".n-kpis") |> attr_of("style") == ["gap: 0"]
    end

    test "without cols the grid keeps the CSS default" do
      assigns = %{}
      doc = doc(~H|<.kpis><.kpi value="1" label="One" /></.kpis>|)
      assert LazyHTML.query(doc, ".n-kpis[style]") |> Enum.count() == 0
    end
  end

  describe "seg/1" do
    test "a radio group of buttons that push the event with the value" do
      assigns = %{}

      doc =
        doc(~H"""
        <.seg
          id="mode"
          name="mode"
          label="Mode"
          value={:auto}
          event="set_mode"
          options={[{:off, "off"}, {:auto, "auto"}, {:on, "on"}]}
        />
        """)

      group = LazyHTML.query(doc, ~s(div#mode.n-adm-seg[role="radiogroup"][aria-label="Mode"]))
      assert Enum.count(group) == 1

      buttons = LazyHTML.query(group, ~s(button[type="button"][role="radio"]))
      assert texts(buttons) == ["off", "auto", "on"]
      assert attr_of(buttons, "phx-click") == ["set_mode", "set_mode", "set_mode"]
      assert attr_of(buttons, "phx-value-mode") == ["off", "auto", "on"]
      assert attr_of(buttons, "aria-checked") == ["false", "true", "false"]

      on = LazyHTML.query(group, "button.is-on")
      assert texts(on) == ["auto"]
    end

    test "with patch_fun the options are patch links, the chosen one current" do
      assigns = %{}

      doc =
        doc(~H"""
        <.seg
          name="kind"
          label="Kind"
          value="toolchain"
          options={[{"build", "builds"}, {"toolchain", "toolchains"}]}
          patch_fun={fn kind -> "/admin/memory?kind=#{kind}" end}
        />
        """)

      group = LazyHTML.query(doc, ~s(.n-adm-seg[role="group"][aria-label="Kind"]))
      links = LazyHTML.query(group, "a")
      assert texts(links) == ["builds", "toolchains"]

      assert attr_of(links, "href") == [
               "/admin/memory?kind=build",
               "/admin/memory?kind=toolchain"
             ]

      assert attr_of(links, "data-phx-link") == ["patch", "patch"]
      assert LazyHTML.query(group, "a[aria-current]") |> attr_of("aria-current") == ["true"]
      assert texts(LazyHTML.query(group, "a.is-on")) == ["toolchains"]
      assert LazyHTML.query(doc, "button") |> Enum.count() == 0
      assert LazyHTML.query(group, "a[id]") |> Enum.count() == 0
    end

    test "option_id as a prefix ids every option, in each mode" do
      assigns = %{}

      doc =
        doc(~H"""
        <div id="patch">
          <.seg
            name="kind"
            value={:all}
            options={[{:all, "All"}, {:firmware, "Firmware"}]}
            patch_fun={fn kind -> "/admin/memory?kind=#{kind}" end}
            option_id="memory-kind"
          />
        </div>
        <div id="event">
          <.seg name="mode" value="on" event="set_mode" options={[{"on", "on"}]} option_id="mode" />
        </div>
        <div id="form">
          <.seg name="f[mode]" value="on" options={[{"on", "on"}]} option_id="f-mode" form />
        </div>
        """)

      assert attr_of(LazyHTML.query(doc, "#patch a.n-adm-seg__opt"), "id") ==
               ["memory-kind-all", "memory-kind-firmware"]

      assert LazyHTML.query(doc, ~s(#patch a#memory-kind-all.is-on[aria-current="true"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#event button#mode-on.is-on[aria-checked="true"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#form input#f-mode-on[type="radio"][checked]))
             |> Enum.count() == 1
    end

    test "option_id as a function names each option itself" do
      assigns = %{}

      doc =
        doc(~H"""
        <.seg
          name="view"
          value={:types}
          options={[{:checks, "By check"}, {:types, "By type"}]}
          patch_fun={fn view -> "/v/#{view}" end}
          option_id={&"view-#{&1}"}
          aria-labelledby="view-label"
        />
        """)

      group = LazyHTML.query(doc, ~s(.n-adm-seg[role="group"][aria-labelledby="view-label"]))
      assert attr_of(LazyHTML.query(group, "a"), "id") == ["view-checks", "view-types"]
      assert LazyHTML.query(doc, "[aria-label]") |> Enum.count() == 0
    end
  end

  describe "seg/1 as form fields" do
    test "a radio input per option, named for the form, the chosen one checked" do
      assigns = %{}

      doc =
        doc(~H"""
        <.seg
          id="mode-seg"
          name="remote_form[remote_mode]"
          label="Mode"
          value={:auto}
          options={[{"off", "off"}, {"auto", "auto"}, {"on", "on"}]}
          form
        />
        """)

      group =
        LazyHTML.query(doc, ~s(div#mode-seg.n-adm-seg[role="radiogroup"][aria-label="Mode"]))

      assert Enum.count(group) == 1

      inputs =
        LazyHTML.query(
          group,
          ~s(label.n-adm-seg__opt > input.sr-only[type="radio"][name="remote_form[remote_mode]"])
        )

      assert attr_of(inputs, "value") == ["off", "auto", "on"]
      assert texts(LazyHTML.query(group, "label.n-adm-seg__opt > span")) == ["off", "auto", "on"]
      assert LazyHTML.query(group, "input[checked]") |> attr_of("value") == ["auto"]
      assert LazyHTML.query(doc, "button") |> Enum.count() == 0
    end

    test "with no way to act it raises instead of rendering dead buttons" do
      assigns = %{}

      assert_raise ArgumentError, ~r/needs `event`, `patch_fun` or `form`/, fn ->
        doc(~H|<.seg name="mode" options={[{"a", "a"}]} value="a" />|)
      end
    end
  end

  describe "switch_input/1" do
    test "a checkbox drawn as the switch, passing id and attributes through" do
      assigns = %{}

      doc =
        doc(~H"""
        <.switch_input
          id="argus-enabled"
          name="argus[enabled]"
          checked
          label="Run argus on builds"
          data-x="y"
        />
        <.switch_input name="other" value="on" checked={false} label="Other" />
        """)

      on =
        LazyHTML.query(
          doc,
          ~s(input#argus-enabled.n-adm-switch[type="checkbox"][role="switch"][name="argus[enabled]"])
        )

      assert attr_of(on, "value") == ["true"]
      assert attr_of(on, "aria-label") == ["Run argus on builds"]
      assert attr_of(on, "data-x") == ["y"]
      assert LazyHTML.query(doc, "input#argus-enabled[checked]") |> Enum.count() == 1

      off = LazyHTML.query(doc, ~s(input[name="other"]))
      assert attr_of(off, "value") == ["on"]
      assert LazyHTML.query(doc, ~s(input[name="other"][checked])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(input[type="hidden"])) |> Enum.count() == 0
    end
  end

  describe "switch/1" do
    test "a button with role switch that passes phx attributes through" do
      assigns = %{}

      doc =
        doc(~H"""
        <.switch
          id="pub-1"
          checked
          label="Publish files from builder-1"
          phx-click="toggle_publishing"
          phx-value-id="1"
        />
        <.switch label="Off" checked={false} />
        """)

      on = LazyHTML.query(doc, ~s(button#pub-1.n-adm-switch[type="button"][role="switch"]))
      assert attr_of(on, "aria-checked") == ["true"]
      assert attr_of(on, "aria-label") == ["Publish files from builder-1"]
      assert attr_of(on, "phx-click") == ["toggle_publishing"]
      assert attr_of(on, "phx-value-id") == ["1"]

      off = LazyHTML.query(doc, ~s(button.n-adm-switch[aria-label="Off"]))
      assert attr_of(off, "aria-checked") == ["false"]
    end
  end

  describe "bulk_bar/1" do
    test "top: a sky strip with the count and the actions" do
      assigns = %{}

      doc =
        doc(~H"""
        <.bulk_bar id="appr-bulk" count={2}>
          <button id="approve">Approve (2)</button>
        </.bulk_bar>
        """)

      bar = LazyHTML.query(doc, "div#appr-bulk.n-bulk.n-bulk--top")
      assert texts(LazyHTML.query(bar, ".n-bulk__count")) == ["2 selected"]
      assert LazyHTML.query(bar, "#approve") |> Enum.count() == 1
    end

    test "bottom: a sheet strip headed With selected" do
      assigns = %{}

      doc =
        doc(~H"""
        <.bulk_bar position={:bottom}><button disabled>Move up</button></.bulk_bar>
        """)

      bar = LazyHTML.query(doc, ".n-bulk.n-bulk--bottom")
      assert Enum.count(bar) == 1
      assert texts(LazyHTML.query(bar, ".n-lab")) == ["With selected"]
      assert LazyHTML.query(bar, ".n-bulk__count") |> Enum.count() == 0
    end
  end
end
