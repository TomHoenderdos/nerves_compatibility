# Design system: one look with nerves-project.org

Status: **draft for review** (2026-12-03). Nothing in the portal uses it yet.

The Nerves Project site (nerves-project.org, also served from nerv.es) has a new
look. This document moves both of our public sites onto that look:

- **Compatibility**: the Phoenix portal at compatibility.nerves-project.org
  (`/`, `/packages`, `/packages/:name`, failures, stats, request a scan, API
  docs, sign-in and settings).
- **Precompiled**: the `/precompiled` landing page, today a self-contained dark
  page with inline styles (`precompiled_home_html/index.html.heex`).

The admin UI (`/admin/*`) follows in a later phase, with the same tokens and a
denser layout (see "Admin, later").

The wireframes and style examples live on a design canvas that is linked from
the review thread, not from this file. Where the canvas and this document
disagree, this document wins.

## 1. Source of truth

The tokens below are copied from the live stylesheet of nerves-project.org
(Hugo 0.170.1, `/css/main.min.<hash>.css`, fetched 2026-12-03). The names are
kept on purpose: a token that exists on nerves-project.org has the same name and
value here, so a later shared stylesheet is a copy, not a translation.

Tokens that we add (status colours, text-safe layer inks, the data table) are
marked **NCC**.

## 2. Principles

1. **Paper and ink.** A warm paper ground, near-black ink, and thin rules. No
   gradients, no glass, no glow. Colour is for meaning.
2. **Engineering notebook.** Mono uppercase labels ("eyebrows"), ruled lists,
   a handwritten aside now and then, and "ink" objects with a hard offset
   shadow. It should feel like a bench notebook next to a dev board.
3. **The board is the hero.** nerves-project.org draws a PCB with four layers
   (Application, BEAM, System, Tooling). Our pages show targets (boards) and
   their results. The target grid is our main illustration, made of real data.
4. **Quiet pass, loud failure.** Most results are a pass. A pass is a light
   tint with a check. A failure is a solid red mark with a cross. The eye goes
   to what needs attention.
5. **Mono for data, sans for prose, hand for asides.** Package names, versions,
   targets, sizes and run ids are mono. Sentences are Nunito Sans. Caveat is
   for one short aside per section at most, never for data or controls.
6. **A tool first.** The compatibility pages are a tool, not a brochure. The
   first data (a results table) shows on the first screen at 1440×900. The
   hero stays short (about 450px with the header). The look stays the same as
   nerves-project.org; only the amount of presentation goes down. The
   precompiled landing page may use more space, because it sells.
7. **Accessible as drawn.** Text meets WCAG AA (4.5:1) at its size. Status
   never depends on colour alone: each status mark has a glyph and a text label
   nearby. Touch targets are 44px or more on phones.

## 3. Colour

### 3.1 Ground and ink (nerves-project.org)

| Token | Value | Use |
|---|---|---|
| `--paper` | `#f4efe4` | Page ground, `theme-color` |
| `--paper-deep` | `#eae3d4` | Footer ground, alternating band |
| `--sheet` | `#fbf8f1` | Cards, table body, light band |
| `--card` | `#fffdf6` | Raised card on a sheet band, menus |
| `--white` | `#ffffff` | Inputs, `btn--ink` face |
| `--ink` | `#26221f` | Body text, headings, ink borders and shadows |
| `--ink-2` | `#3b3631` | Secondary heading text |
| `--pencil` | `#4a453f` | Lede and descriptions |
| `--pencil-2` | `#5b5650` | Secondary text, nav icons |
| `--muted` | `#6e685f` | Small meta text (the lightest grey for text under 18px) |
| `--faint` | `#8a847b` | Decoration only: dividers, disabled icons. **Not for text** (3.2:1 on paper) |
| `--rule` / `--rule-2` / `--line` | `#ddd4c3` / `#d3cab8` / `#e2daca` | Rules, card borders, table row lines |
| `--tag` | `#eae3d4` | Mono tag ground |
| `--blue` | `#33647e` | Links, primary button, eyebrows |
| `--blue-dark` | `#1f4152` | Primary button bottom edge |
| `--night` | `#1f3742` | Dark band, terminal and log panels |
| `--sky` | `#42a7c6` | Focus ring, highlighter, accents on `--night` (large text only) |
| `--sky-tint` | `#d9eaf0` | Active item in menus, info callout ground |
| `--heart` | `#e4573d` | The heart in "Elixir ❤ Embedded"; base of `--fail` |

### 3.2 Layer colours (nerves-project.org)

| Layer | Fill | Ink (theirs) | **NCC text-safe ink** |
|---|---|---|---|
| Application | `--app` `#42c6e8` | `--app-ink` `#378498` (3.7:1) | `--app-text` `#2a6878` |
| BEAM | `--beam` `#a46fe0` | `--beam-ink` `#725093` (5.6:1) | `--beam-ink` as is |
| System | `--system` `#f0a03c` | `--system-ink` `#9f6e30` (3.9:1) | `--system-text` `#7d561f` |
| Tooling | `--tooling` `#4fd18b` | `--tooling-ink` `#3f8b60` (3.8:1) | `--tooling-text` `#2e6b4a` |

nerves-project.org uses the three low-contrast inks for 12px mono labels. We
use the text-safe variant for any text under 18px.

Layer colours are **decoration and category**, never status. We use them for:

- the four-colour strip on the top edge of a group card (as on `/code`);
- package kind: **BEAM** purple for pure Elixir, **System** orange for native
  code (NIF or port), **Application** blue for precompiled builds.

Tooling green is not a category on our sites, because green means pass.

### 3.3 Status colours (NCC)

| Status | Mark | Fill | Ink / text | Border | Glyph | Contrast |
|---|---|---|---|---|---|---|
| `pass` | quiet | `#e3f1e6` | `#2e6b4a` | `#9cc8ab` | ✓ | 5.4:1 |
| `fail` | loud | `#b8432b` (solid) | `#ffffff` | none | ✕ | 5.4:1 |
| `fail` tint (callouts, triple tags; not pills) | | `#fbe6e0` | `#a5361f` | `#e8a593` | ✕ | 5.6:1 |
| `error` | medium | `#f8ead3` | `#8a5a1c` | dashed `#d2a462` | ! | 5.0:1 |
| `skipped` | flat | `--tag` | `--pencil-2` | none | – | 5.7:1 |
| `unknown` / queued | outline | none | `--pencil-2` | dotted `--rule-2` | ? | 6.9:1 |

- `fail` means the package does not build for that target: the package or
  its dependencies need work.
- `error` means our build infrastructure could not give a verdict. It is
  amber, not red, because it is not the package's fault.
- Pass and fail differ in lightness (light tint against solid), in glyph and
  in label, so they stay apart for red-green colour blindness.

Package verdicts reuse the same marks: **compatible** = pass, **issues** =
fail, **assumed compatible** (pure Elixir, registry-only deps) = pass with a
dashed border and the label "assumed", **not checked** = unknown.

### 3.4 Dark mode

nerves-project.org is light only. The portal today has a light and a dark
theme with a three-way toggle.

**Proposal:** ship light only, the same as nerves-project.org, and remove the
toggle. Logs and terminals already sit on `--night` panels. The tokens are
structured so that a dark set can come later under
`:root[data-theme="dark"]` without page changes. (Open question 1.)

## 4. Type

Fonts: **Nunito Sans** (400–900, with italic), **JetBrains Mono** (400–700),
**Caveat** (500–700). nerves-project.org self-hosts them as woff2 with
`font-display: swap` and preloads Nunito Sans Latin. We do the same from
`priv/static/fonts` (no Google Fonts request; the CSP stays tight).

| Role | Spec | Notes |
|---|---|---|
| `.display` | 900 64/68, tracking −0.035em | 52/56 under 1024px, 40/44 under 720px. One per page |
| `.h2` | 900 46/50, −0.03em | 34/38 under 720px |
| `.h3` | 900 24/30, −0.015em | Card and section titles |
| Card title | 900 22/28 | As `.code-cat__title` |
| `.lede` | 400 19/30, `--pencil` | 17/27 on phones |
| Body | 400 17/1.6 | |
| UI / table | 400 15/22 | **NCC** default inside data tables |
| `.eyebrow` | mono 500 13/16, uppercase, +0.08em, `--blue` | Above every `h2` |
| Mono data | mono 500–600 13/16 | Package names, versions, targets |
| Meta | mono 400 12/16, `--muted` | Never `--faint` |
| `.note` | Caveat 600 23/1.05, `--blue`, rotate −2deg | Aside, at most one per section |

Numbers in tables use `font-variant-numeric: tabular-nums`. Sizes are shown
human-readable (`71.3 MB`, not `71325267`).

## 5. Space, layout, shape

- Content width `--content: 1248px`, gutter `clamp(20px, 6.67vw, 96px)`
  (`.wrap`). Data pages may use the full width; prose stays near 680px.
- Section rhythm: `.section` 104px block padding, `--tight` 72px, 64px on
  phones. Data pages use 48px between blocks.
- `.section-head`: eyebrow + title left, aside (420px, `--pencil-2`) right,
  stacking under 1024px.
- Breakpoints: 1180px (the package table drops columns), 1024px (layout
  stacks), 960px (tables with the target grid stack), 720px (phone type
  sizes; the header shrinks its logo). The header's other steps follow the
  width of its own bar, not of the screen (section 6).
- Radius: 16px cards (`--radius`), 18px flat cards, 12px buttons, 10px small
  buttons and inputs, 6px tags, 999px chips and pills.

### Elevation

Two kinds of surface, never more:

| Surface | Spec | Use |
|---|---|---|
| Flat card `.card` | `--sheet`, 1px `--line`, radius 18 | Repeated items, secondary panels |
| Ink card `.ink-card` | `--sheet`, 2px `--ink`, radius 16, `5px 5px 0 --ink` (6px for heroes) | The main object of a page: the result grid, a catalog group, the request form |

Soft blur shadows are not used, except the stacked-paper illustration.

## 6. Components

Every component below exists on nerves-project.org unless marked **NCC**.

- **Site header** (`.site-header`): one row that never wraps. Logo, then
  the main nav (Packages, Failures, Stats, Precompiled); GitHub (icon and
  word) and the account links right. No button: "Request a scan" lives on
  `/packages` and in the footer, the API docs in the footer. At least 80px
  high with 16px block padding, not sticky. Nav links 600 16/20 in
  `--ink`, blue on hover; the right-hand links use the same type. Active
  link: 800 weight, blue, 2px underline. Gaps as on `/precompiled`: 40px
  logo to nav, 26px in the nav, at least 24px from the nav to the account
  links, 20px between the right-hand items and before the burger. When
  the row no longer fits, it folds in five steps:
  1. Failures and Stats leave the bar and a burger appears. It opens an ink
     card under the bar: as wide as the content, one link per line.
  2. The GitHub link keeps only its icon (`aria-label="GitHub"` keeps its
     name).
  3. GitHub moves into the card, under a rule after the nav links. The bar
     keeps Packages, Precompiled, the account links and the burger.
  4. The account links (Sign in, or Settings, Log out and Admin) move into
     the card, under GitHub. The bar keeps Packages, Precompiled and the
     burger (logo 260 + 40 + "Packages" 69 + 26 + "Precompiled ↗" 115 + 20
     + burger 44 = 574px).
  5. Precompiled moves into the card. The bar keeps the logo, "Packages"
     and the burger.

  The card shows exactly the links the bar does not: it has its own copy of
  each link that can leave the bar, hidden until the step that hides the
  bar's copy. "Packages" never leaves the bar and has no copy. A card left
  open while the window grows back to the full row hides with the burger.

  Below 720px the logo shrinks to 116x25 with a 20px wordmark. Every bar
  there is narrower than step 4's widths, so it is in step 4 (logo 213 + 12
  + "Packages" 69 + 26 + "Precompiled ↗" 115 + 12 + burger 44, 490.5px) or
  step 5. Step 5 counts this phone row, because a bar below about 607px
  only exists below a 720px screen: it starts below a 510px bar, about a
  588px screen, for every account state. In step 5 the bar is logo 213 +
  12 + "Packages" 71 + 12 + burger 44 = 352px. Two more steps follow the
  bar's width. Below a 360px bar (a screen below about 415px) the logo is
  98x21 with a 17px wordmark, its gap 8px, "Packages" 15px and the bar's
  gaps 8px: 306px, which fits the 312px bar of a 360px screen. Below a
  311px bar (about 359px) the wordmark goes and the logo link keeps its
  name in `aria-label`: 225 of 277px at 320px. The steps are container
  queries on the bar, because the bar of a normal page is 1056-1082px wide
  on every desktop screen, and each account state has its own widths: its
  row before the step, measured from the vendored fonts (the active link
  counted at 800; "Precompiled ↗" with ~20px for the arrow in a fallback
  font), plus at least 16px, rounded up to 10.

  | Account state | Row: full / step 1 / step 2 / step 3 | Step 1 below | Step 2 below | Step 3 below | Step 4 below | Step 5 below |
  |---|---|---|---|---|---|---|
  | Signed out | 829 / 746 / 686 / 648px | 850px | 770px | 710px | 670px | 510px |
  | Signed in (`.n-header--member`) | 915 / 832 / 772 / 734px | 940px | 850px | 790px | 750px | 510px |
  | Admin (`.n-header--admin`) | 983 / 900 / 840 / 802px | 1000px | 920px | 860px | 820px | 510px |

  These are bar widths. Below a 1248px screen the bar is 86.7% of the
  screen, so the full row holds down to about a 981px screen signed out,
  1085px signed in and 1154px for an admin. GitHub leaves the bar below
  about an 819px screen signed out (912px signed in, 992px admin), the
  account links below about 773px (865px, 946px), and Precompiled below
  about 588px for everyone. From a 1248px screen up the
  bar is 1056-1082px on a normal page and up to 1248px on a wide page, so
  every state keeps the full row on every desktop screen.

  The precompiled header (`/precompiled` and its docs) folds the same way,
  with the same burger, card and phone step. Its row (logo, Docs, Packages ↗,
  Discord ↗, GitHub ↗, "Get started") is about 762px with the GitHub word
  and 682px with its icon only, so its steps are 780px and 700px of bar
  width. Docs stays in the bar beside the burger at every width, and below
  380px the wordmark steps down to 14px so the bar fits 320px. Below 720px
  "Get started" moves into the menu. Its menu is a `<details>`, not a button: the
  `:precompiled_home` CSP forbids every script.
- **Site footer** (`.site-footer`): `--paper-deep`, brand blurb + four link
  columns with mono headings, legal line, "Elixir ❤ Embedded" in Caveat.
- **Buttons**: `.btn` primary blue with a 2px bottom edge; `.btn--ghost` with a
  1.5px ink ring; `.btn--ink` white with an ink border and offset shadow;
  `.btn--sm`. One primary button per view.
- **Arrow link** (`.arrow-link`): blue 800 with a → that moves 3px on hover.
- **Chips** (`.chip`): 1.5px ink pill, mono 13. Active = ink fill, paper text,
  `3px 3px 0 --blue` shadow. Used for filters and target pickers.
- **Tags** (`.tag`, `.board-chip`): mono 12 in `--pencil` on `--tag`, or
  outlined mono 13. Used for versions, architectures, languages. `--muted` on
  `--tag` is 4.3:1 and fails AA.
- **Command** (`.cmd`): `$` prompt, mono command, copy button. Used for
  install lines and badge snippets. A command is never cut with an
  ellipsis: give it a column where it fits (max-width 440px), let it scroll
  sideways inside the box, and drop to 12.5px under 720px.
- **Highlighter** (`.hl`): the sky marker under one or two words of a title.
- **Notebook card** (`.ruled`): ruled paper with a red margin line. We use it
  for "What does compatible mean?".
- **Status mark** (NCC): 18px square, radius 4, glyph centred; fill and border
  from 3.3. Has `aria-label="<target>: <status>"`.
- **Status pill** (NCC): radius 999, 800 12/16 sans, glyph + word.
- **Target grid** (NCC): one row of status marks per package, in a fixed order
  grouped by architecture: host, arm32 (rpi, rpi0, rpi2, rpi3, rpi3a, bbb,
  trellis), arm64 (rpi0_2, rpi4, rpi5, qemu_aarch64), riscv64 (mangopi_mq_pro),
  x86_64. A thin rule separates the groups. The order is the same on every
  page, so a column always means the same board. On hover (wide screens),
  each square shows a tooltip "rpi0 · arm32 · fails" (`host build · builds`
  for the host), and each group label in the header explains its group
  ("rv · RISC-V 64-bit · mangopi_mq_pro"). Labels with a tooltip get a
  dotted underline and the help cursor. Tooltip: `--ink` ground, paper text,
  12/16, radius 7, small arrow, above the element.
- **Package table columns** (`/packages`, wide screens): Package, Kind,
  board grid (host · arm32 · arm64 · rv · x86), Builds (`4/9`, its own
  column), Verdict, Checked. Below 1180px Kind and Checked go. Labels above the columns:
  `host`, `arm32`, `arm64`, `rv`, `x86`, mono 10px, 13px apart (the 7px group
  gap plus two 3px cell gaps), so each label sits over its group.
- **Result table** (NCC): on the package page, one row per target in the
  ledger table style. Columns: Target / check (system and version), Status,
  Result (failure class in plain words, then one plain sentence; "Firmware
  builds" for a pass), and View log at the far right. No run id, firmware
  size or per-row "from the <date> build" in the rows: visitors and owners
  do not act on them. A single line under the table names the date of the
  oldest failing result with a "Request a new scan" link, and gives the run
  id in small mono text. Target triples such as `arm-unknown-linux-gnueabihf`
  appear only in "Why it fails".
- **Why it fails** (NCC): built only from stored data. One card per
  `failure_category` among the failed rows, each with: the category title and
  its text from `@failure_meta` (`Portal.Catalog`), the boards in the group,
  the package's `native_components.evidence` line, and a `--night` excerpt of
  the first board's log (`log_tail`, line numbers from the stored full log).
  For "Precompiled NIF missing", a "For maintainers" box gives the missing
  triples as one copyable line, parsed at render time from `log_tail`
  (`rustler_precompiled`'s "not available for this target" message only; the
  box is left out when nothing parses). A new classifier rule turns
  `fwup: file size assertion failed` into "Too big for the root partition";
  `mix portal.reclassify` applies it to stored rows.
- **Terminal** (precompiled): full width under the hero, `white-space: pre`
  with horizontal scroll so no column is cut. It plays once, as the live page
  does: lines appear one by one (`steps(21)` over 6.3 s), then the cursor
  blinks; the race bars grow at speeds in proportion to their times. All
  motion stops under `prefers-reduced-motion`.
- **Ledger table** (NCC, based on `.code-cat__row`): rows on `--sheet` with 1px
  row rules, mono first column, hover tint `rgba(38,34,31,.035)`, header in mono
  uppercase 12 `--muted`. A table with the target grid (330px) turns into
  stacked rows below 960px: name and verdict on the first line, and on the
  second a **status bar** in place of the grid, as in production today: one
  rounded 8px segment per built target (no labels, no glyphs; the bar is
  at most 75% of the row wide), `#3f8b60`
  builds, `#b8432b` fails, `#9f6e30` error, `#8a847b` skipped, with an
  `aria-label` such as "4 of 9 boards build". The whole row links to the
  package page (the name link's `::after` covers the row), where the
  per-board table lives. A legend row sits at the top of the table at every
  width: squares and glyphs on wide screens, bar swatches and "Tap a package
  to see each board" when stacked. The first column never overlaps the next
  one: long names end in "…" and show in full in a `title`.
- **Search field** (NCC): white, 2px ink border, radius 12, 56px high in the
  hero, 44px elsewhere, search glyph left, `/` key hint right. Focus: 2px sky
  outline.
- **Inputs** (NCC): white, 1.5px `--rule-2` border, radius 10, 44px high;
  focus ink border + sky outline. Labels 800 15/20 above the field.
- **Terminal / log** (NCC, after the dark card on the home page): `--night`
  or `--ink` ground, paper text, mono 13/20, line numbers in `--muted` on dark
  (check contrast: use `#9fb3bd`), the failing line highlighted with a
  `--fail` left bar and a tinted row.
- **Flash** (NCC): a small ink card in the top right with a status pill at
  the start of the message. No coloured left bar.
- **Empty state** (NCC): one short sentence, one action, and optionally one
  Caveat aside.
- **Badge** (the SVG at `/badge/:name.svg`): keep the shields.io shape so it
  sits well in READMEs. Change the colours to `#2e7a52` compatible,
  `#b8432b` issues and `#6e685f` not checked, with the left half in `--ink`.

## 7. Two sites, one look

Both sites use the same tokens, header, footer and components. They differ in
the mark and in the voice.

| | Compatibility | Precompiled |
|---|---|---|
| Mark | Nerves logo + "compatibility" | Two-piece bolt (`docs/design/precompiled-mark.svg`) + "PRECOMPILED" |
| Primary action | Search a package | Get started |
| Audience | Nerves users | Any Elixir project (not Nerves only) |
| Header links | Packages, Failures, Stats, Precompiled | Docs, Packages, Discord ↗, GitHub ↗ |
| Footer credit | "A Nerves community project" | "From the Nerves compatibility project" |

The precompiled page stays general Elixir in its copy. The shared look says
"same family"; the mark and words say "for every Elixir project".

## 8. Page by page (public)

The canvas has a wireframe for each page marked ✓.

| Page | Today | New | |
|---|---|---|---|
| `/` | Stat cards, three tiles, two recent lists | Short hero (title, search, four counters), then latest results with target grids (full width), then pass rate per board ("By target"), then the top failure causes ("Why builds fail", with each cause's text, a share bar, failures and packages), then three small link cards | ✓ |
| `/packages` | Search + two-column cards, infinite scroll | Search + filter chips (verdict, kind, target) + one ledger table with a target grid per row; "Load more". Under the aside: "Missing a package? Request a scan →" (`.n-arrow`, the site's scan link now that the header has none); when nothing matches, an empty state with a Caveat note, "Request a scan" and, with filters on, "Clear filters" | ✓ |
| `/packages/:name` | Stat cards, verdict box, result table with raw sizes, badge snippets | Same parts and order as today: title, links, owners, one stat card (version, last run, checks, memory), a tinted verdict box with "what it means", then the result table (Target / check, Status, Result, View log) as an ink-card ledger with filter chips. Then failure cause + log excerpt, then badge `.cmd` rows | ✓ |
| `/packages/:name/log/:system` | Numbered `<pre>` with a filter | `--night` log panel, failing line highlighted, filter field, "jump to error" | later |
| `/failure_clusters`, `/failing` | Two pages | One "Failures" page with two chips: by cause, by package | later |
| `/stats` | Stat cards + table | Target board + ledger table | later |
| `/request-scan` | Card form with radio cards | Ink-card form, numbered steps in eyebrow style, radio cards as chips | later |
| `/login`, `/settings*` | daisyUI cards | Narrow ink card, standard inputs | later |
| `/api/docs` | Operation cards | Two-column docs layout, method tags in layer colours | later |
| `/precompiled` | Dark self-contained page | Same content on paper; the terminal stays dark as an ink card | ✓ |

New behaviour on these wireframes (filters on `/packages`, failure class on
target tiles, a merged Failures page) needs backend work. Each one is a
separate change after the restyle.

The wireframes use real data from the public API and logs of 2026-12-03. The
`explorer` page shows one failure that no cluster names today: on
`qemu_aarch64` the root filesystem is 57.5 MB and the system allows 52.4 MB
(`fwup: file size assertion failed`). It lands in "Unclassified" now. A
"Firmware too big" class would let the target tile say so.

## 8a. Precompiled docs on the portal

The precompiled guides move from HexDocs onto the portal, in this look, at
`/precompiled/docs` (Overview = README) and `/precompiled/docs/:guide`
(`setup`, `nerves`, `device`, `configuration`, `matching`, `trust`,
`troubleshooting`, `limitations`, `changelog`). The API reference (module
docs) stays on HexDocs, linked as "API reference ↗".

- **Source.** The released `precompiled` Hex package already ships
  `README.md`, `CHANGELOG.md` and `guides/` (`package files:` in its
  `mix.exs`). The portal fetches the newest release's tarball from
  repo.hex.pm and checks it with `hex_core` (already a portal dependency),
  so the docs always match a published version and need no extra publish
  step. Groups and order come from the package's `groups_for_extras`, copied
  into the portal (Getting started, Reference, Explanation,
  Troubleshooting).
- **Rendering.** Earmark for Markdown and Makeup (+ `makeup_elixir`,
  `makeup_erlang`) for code blocks: the libraries ExDoc uses, pure Elixir, no
  native build. Render once per version and cache the HTML; a new release
  replaces it.
- **Safety.** The text comes from a Hex package, so anyone who can publish
  it controls it. It is rendered on the portal origin, where admin sessions
  live. Raw HTML in the Markdown is escaped, links are limited to `http`,
  `https`, relative and `#` targets, and the existing CSP stays. Read
  `SECURITY.md` before building it.
- **Links.** `guide.md` and `guide.md#anchor` become
  `/precompiled/docs/guide#anchor`; backticked module and function
  references (`Precompiled.Host.install/2`) link to HexDocs at the same
  version.
- **Layout** (canvas board "Precompiled docs"). Left: guide filter, version,
  grouped guide list, "API reference on HexDocs ↗". Middle: the guide, max
  760px, code blocks on `--ink` with a language label and a Copy button,
  previous/next cards, "from the precompiled X.Y.Z Hex package" and "Edit
  on GitHub ↗". Right: "On this page" from the `h2`s. Under 1200px the right
  column goes; under 900px the guide list becomes one "Guides" menu at the
  top.
- **Header.** "Docs" in the precompiled header becomes an internal link; "Get
  started" opens Setup.
- **Later.** Search across the guides (nine pages: a small prebuilt index is
  enough); docs of older versions only when someone asks.

## 9. Admin

The admin pages use the public look: the same tokens, header, footer and
components, light only. The theme toggle goes; nothing on the portal is dark
any more. Content and behaviour stay as they are: every tab shows the same
data, runs the same actions and keeps its ids, events, streams, PubSub
topics and the per-click admin re-check. The wireframes are the canvas row
"Admin pages in the same look".

- **Shell.** The public site header (signed in, "Admin" current), then a
  two-column body: a left rail of 220px and the content. The rail
  (`nav#admin-tabs`, `aria-label="Admin"`) lists the tabs in four labelled
  groups, the current one an ink chip (`--ink` ground, `--paper` text, a 3px
  `--blue` offset shadow), a count beside a tab where the page has one:
  - Builds: Overview, Queue, Builders, Memory
  - Packages: Failures, Not precompiled, Reports
  - Argus: Settings, Triage
  - Site: Users, Maintenance, Oban ↗ (Oban Web stays its own app, in its
    own look)
  Below 960px the rail becomes one `<details>` section menu ("Admin ·
  <current tab>") above the content.
- **Density.** Body 15px; tables 14px; section gaps 32px; page title 34px
  900 with a blue mono eyebrow (the tab's group) and one lede line. No
  Caveat.
- **Panel** (`.n-panel`): `--card` ground, a 1.5px `--rule-2` border,
  radius 14px; a head row (an h2 of 20px 800, a mono label or an action on
  the right) over a body of 18px × 20px. A panel that must stand out (a
  one-time secret) takes the ink border and offset shadow.
- **Ledger table** (`.n-lt`): mono 11px uppercase headers on `--sheet` over a
  2px ink rule, 10px × 14px cells split by `--line`, numbers right-aligned
  and tabular, a faint row hover, sideways scroll inside its panel. Cinder
  tables render the same through `PortalWeb.CinderTheme`.
- **Bulk bar.** Over a table with selected rows: a `--sky-tint` strip with
  the count and the actions ("Approve (2)", "Reject (2)"); under a table, a
  `--sheet` strip "With selected" with the actions disabled until rows are
  chosen.
- **Controls.** Inputs and selects 38px with a 1.5px ink border, radius
  10px; segmented radio groups (`.n-seg`, mono 13px, the choice an ink
  pill); switches (`button[role=switch]`, green when on); buttons in the
  public styles plus an extra-small size (30px) and a danger variant
  (`--fail` ground) for revoke, cancel and delete.
- **KPI cells.** A row of cells split by `--line` inside a panel: a 26px 900
  number over a 13px label; a cell may link to its tab.
- **Pills.** The public status pills, plus `info` (`--sky-tint`) for
  running/admin and `warn` (dashed amber) for unverified or attention.
- **Phone.** The header folds as on public pages; the rail menu sits above
  the content; panels stack; wide tables scroll inside their panel.

Argus findings stay admin-only.

## 10. Implementation notes

- **CSS.** Tailwind v4 stays for layout utilities. No `@theme` block is
  needed: the tokens are CSS custom properties on a `.n-site`
  wrapper that only the public layout renders, so admin pages (daisyUI,
  dark mode, Cinder) stay untouched until phase 3. Components are plain CSS
  classes in `assets/css/site.css` with the nerves-project.org names behind
  an `n-` prefix (`.n-btn`, `.n-chip`, `.n-tag`, `.n-eyebrow`,
  `.n-ink-card`), because daisyUI's `.btn`, `.card`, `.badge` and `.table`
  are still loaded. Implementation plan:
  `docs/superpowers/plans/2026-12-03-nerves-look-public-pages.md`.
  Since the admin redesign (section 9) every page renders inside `.n-site`
  and daisyUI, its themes, the theme toggle and the dark variant are gone.
- **Fonts.** Vendor the woff2 subsets (Latin, Latin Extended) into
  `priv/static/fonts`, add `@font-face` with `font-display: swap`, and preload
  Nunito Sans Latin in `root.html.heex`.
- **Layout.** One `Layouts.app` for every public page, including the
  controller pages that render `site_nav` themselves today, and a new footer.
  `/precompiled` moves onto the same root layout with its own header variant.
- **Header.** `PortalWeb.SiteHeader` (`site.css`, "Site header"): the
  bar (`.n-header__bar`, the `n-header` query container) holds the logo,
  `nav#site-nav` ("Packages" `.n-header__pkgs`, which never folds, then
  Failures and Stats `.n-bar__step1` and Precompiled `.n-bar__step5`), the
  account group (`.n-header__account.n-bar__step4`: GitHub
  `.n-bar__step3`, then the account links), the burger
  (`#site-menu-toggle`: `JS.toggle_class("is-open")` on `#site-header` and
  `aria-expanded`) and the card (`nav#site-menu`). The card holds a second
  copy of each link that can fold (`.n-menu__step1`, `.n-menu__step5`, and
  under the rule of `.n-menu__account` GitHub `.n-menu__step3` and the
  account links in `.n-menu__step4`), hidden until its step, so one copy
  shows at a time.
  The burger comes before the card in the page, so the card follows its
  button. `account_class/1` adds `.n-header--member` or `.n-header--admin`,
  which pick the longer rows' widths.
- **Precompiled header.** `precompiled_header/1` in
  `PortalWeb.PrecompiledHomeHTML`, its CSS in `precompiled_head.html.heex`
  (the `pc-header` query container). Both headers collapse the same way,
  but this one cannot run `JS` commands under its CSP, so the burger is
  `<details id="pc-menu">`: the `<summary>` is the button (marker hidden, a
  visually hidden "Menu"), the body the card. A closed `<details>` hides its
  body, so the menu has its own copy of the links, with
  `data-umami-event-position="menu"`, plus "Get started", which shows on
  phones only. Docs is current with `aria-current="true"` (a section, not
  the page: the guide list marks the page). The menu closes when its
  summary is pressed again; above step 2 it is hidden whatever its state.
- **Precompiled logo** (chosen 2026-12-03). Mark: `docs/design/precompiled-mark.svg`,
  two filled paths, dark `#023641` under light `#17a5c4`; the dark piece's
  left and right edges are parallel; sharp corners use an 18-unit arc and the
  wide top-left corner a 36-unit arc so all corners look equally round. On
  `--night`, the dark piece turns `#d9eaf0`. Wordmark: "PRECOMPILED" in
  Saira Semi Condensed 800, tracked 0.42em, `#24272a`, beside the mark at
  30px high. Convert the wordmark to outlines before it ships, so the logo
  does not wait for a font (Saira is OFL). Favicon: the mark alone.
- **Logo.** Use the official Nerves logo as nerves-project.org serves it
  (`/img/nerves.svg`, shown at 140×30), with "compatibility" in Caveat 700
  25px next to it, and the trademark line from their footer.
- **Order of work.** (1) tokens, fonts, header and footer; (2) the three main
  pages; (3) the other public pages; (4) `/precompiled`; (5) admin.
  Each step ships alone, behind no flag, because the pages keep their data
  and routes.
- **Checks.** Screenshot each page at 1440 and 390 wide before and after; run
  the contrast table in 3.3 through a checker when a value changes.

## 11. Open questions

1. ~~Light only (as nerves-project.org), or keep a dark theme?~~ Light
   only, admin included (2026-12-04).
2. ~~May we use the official Nerves logo?~~ Yes on compatibility (review
   feedback, 2026-12-03). Precompiled keeps its own mark.
3. Header nav: is "Failures" (one page for clusters and top failing) the
   right merge?
4. Do we add the filters on `/packages` (verdict, kind, target) in the same
   project, or after the restyle?
5. Should the badge change colour, or stay the shields.io green that READMEs
   already show?
