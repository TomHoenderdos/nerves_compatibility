# Troubleshooting

`precompiled` never fails your build: when something is wrong, the
affected dependencies compile from source and one line says why. Find
that line below.

## Getting more detail

| Set | To |
| --- | --- |
| `PRECOMPILED_DEBUG=1` | also list the dependencies that were not candidates, and why |
| `PRECOMPILED=0` | rule the library out completely: it removes its installs and Mix compiles everything |

## Reporting a miss

When a dependency misses or fails and it should not, send the build's
report so it can be looked at:

```
mix precompiled.report
```

Run it with the same `MIX_ENV` and `MIX_TARGET` as the build: it reads
that build's `report.json`, which needs precompiled 0.4.0 or later (an
older build's `report.json` lacks the fields a report needs; the task
notices and sends nothing rather than guessing). It always prints what
it would send and asks before sending anything:

| Flag | Effect |
| --- | --- |
| *(none)* | Shows the report, then asks `[y/N]`; anything but `y` or `yes`, including a non-interactive terminal such as CI, sends nothing |
| `--yes` | Skips the question and sends (for CI) |
| `--contact @you` | Adds a handle for follow-up questions (printable text, at most 100 characters once redacted) |
| `--dump` | Prints the exact JSON to stdout and sends nothing; everything else goes to stderr, so stdout alone can be redirected to a file |
| `--dump out.json` | Writes the JSON to `out.json` instead, and sends nothing |

In a script or Livebook, after `Precompiled.Host.install/2`:
`Precompiled.Host.report()` shows the report; Livebook has no terminal
to answer `[y/N]`, so it stops there. `Precompiled.Host.report(yes: true)`
sends it.

On a Nerves device, after `Precompiled.install/2`: `Precompiled.report()`
shows the last install's report and asks; with no terminal to answer on
(an `rpc`, a script) it stops there, and `Precompiled.report(yes: true)`
sends it. See [Reporting a miss from a device](device.md#reporting-a-miss-from-a-device).

Reporting never fails a build or a script: any problem prints one line,
and `mix precompiled.report` always exits 0.

### What is sent, and what never is

| Sent | Never sent |
| --- | --- |
| Each candidate's name, version, HIT/MISS/FAIL and reason code and text | The project's name, its directory, the host name, the OS user name |
| The Elixir and OTP versions, the OS family and CPU architecture | Config values or environment variables |
| The target and, when it is one of the project's public Hex dependencies, the Nerves system and its version | A private, git or path package's name — only public Hex packages are ever named |
| The public Hex lock entries (name, version, checksum) of the reported dependencies and theirs in turn | — |
| `--contact`, if given | — |

A Nerves system that is *not* a public Hex package (an in-house or
unpublished one) is sent as `custom` with no version, and so is the
target of any line whose reason would otherwise name the real target
(for example "not built for this target"). The project's directory,
home directory, the configured source and mirror hosts, and the local
host name are replaced by `<redacted>` wherever a reason's free text
contains them, regardless of case; `--contact` loses those too, plus
the project's app name, its directory's own name and the OS user name.
Names, versions, targets and reason codes themselves are never
rewritten by this — a host that happens to share a name with a
dependency must not turn that dependency's line into noise.

### An example

This is the `--dump` of a host project with `jason`, `decimal`,
`phoenix`, `circuits_gpio` and a package from a private Hex organisation,
`acme_secret`. The private package is left out of both the lines and the
lock, and the checksums are shortened here only to keep the example
readable.

```json
{
  "built_at": "2026-11-10T14:02:11Z",
  "client": "0.4.0",
  "contact": "@my-github-handle",
  "elixir": "1.20.3",
  "format": 1,
  "lines": [
    {
      "name": "jason",
      "reason": "installed",
      "reason_args": [],
      "reason_code": "hit",
      "status": "hit",
      "version": "1.4.4"
    },
    {
      "name": "decimal",
      "reason": "installed",
      "reason_args": [],
      "reason_code": "hit",
      "status": "hit",
      "version": "2.3.0"
    },
    {
      "name": "telemetry",
      "reason": "not built for 1.3.0",
      "reason_args": [
        "1.3.0"
      ],
      "reason_code": "not_built_version",
      "status": "miss",
      "version": "1.3.0"
    },
    {
      "name": "phoenix",
      "reason": "built against telemetry 1.2.1, lock has 1.3.0",
      "reason_args": [
        "telemetry",
        "1.2.1",
        "1.3.0"
      ],
      "reason_code": "closure_mismatch",
      "status": "miss",
      "version": "1.8.1"
    },
    {
      "name": "circuits_gpio",
      "reason": "not built for host 1.20",
      "reason_args": [
        "host",
        "1.20"
      ],
      "reason_code": "not_built_target",
      "status": "miss",
      "version": "2.1.2"
    }
  ],
  "lock": [
    {
      "checksum": "bbbbbbbb…",
      "name": "jason",
      "version": "1.4.4"
    },
    {
      "checksum": "dddddddd…",
      "name": "decimal",
      "version": "2.3.0"
    },
    {
      "checksum": "22222222…",
      "name": "telemetry",
      "version": "1.3.0"
    },
    {
      "checksum": "ffffffff…",
      "name": "phoenix",
      "version": "1.8.1"
    },
    {
      "checksum": "44444444…",
      "name": "circuits_gpio",
      "version": "2.1.2"
    }
  ],
  "os": {
    "arch": "aarch64-apple-darwin",
    "family": "unix"
  },
  "otp": 29,
  "target": "host"
}
```

### Retracting a report

A new report answers with its id, printed once:

```
precompiled: report 3f9c2b7a-...
```

That id is the only way to retract it:

```
curl -X DELETE <source>/reports/<id>
```

Keep it somewhere. Sending the exact same report again answers
"already received" and prints no id — the source hands an id out only
once, so a second report of the same build cannot be used to retract
the first one. A "not built" miss of a package the portal already
tracks may be queued for a build from the report alone.

A build with no candidate dependencies does not write a new
`report.json`: the previous one stays in place, and that is what
`mix precompiled.report` sends. The command's summary shows how old it
is, so it is clear when it is not from the latest build.

## Setup

| Line | Meaning | What to do |
| --- | --- | --- |
| `ArgumentError: precompiled: :source is not an option` (or `:root`, `:content`) | `Precompiled.Host.install/2` was given a source, root or content origins. | Drop the option: the official API is the default. A self-hosted source goes in the project's config ([Trust](trust.md#where-the-source-and-root-come-from)). |
| `{:error, {:source_not_allowed, source}}` | A device call named a network source. | Drop it, or set it in the firmware's `config :precompiled, :device`. Per call, only `file://` bundles. |
| `{:error, {:content_not_allowed, origins}}` | A device call named content origins (mirrors). | Drop it, or set `content:` in the firmware's `config :precompiled, :device`. |
| `source must be https (http only on loopback), disabled: ...` | The configured source is plain `http` or not a URL; nothing installs. | Fix `config :precompiled, source:`. |

## Nothing installs: the batch

Without a usable batch, nothing installs and everything compiles.

| Line | Meaning | What to do |
| --- | --- | --- |
| `batch unavailable: <why>` | The source sent no batch (network error, 4xx/5xx, refused redirect) and no cached one could stand in. | Check the network or the source URL. |
| `batch signature invalid` | A batch arrived but isn't signed by a key your root trusts. | Report it: the source or a mirror serves something wrong. |
| `batch stale: ...`, `batch expired at ...` | The batch is too old. | Usually the source stopped publishing; try again later. |
| `batch sequence N is older than M` | The source served an older batch than this machine already saw. | A rollback or a stale mirror; it is refused on purpose. |
| `batch lifetime ...`, `batch malformed` | The batch is not valid. | Report it. |

See [Trust](trust.md#batch-checks) for every batch check.

## Working offline

| Line | Meaning | What to do |
| --- | --- | --- |
| `source unreachable (<why>); using the cached batch` | The network failed; a cached batch that still passes every check stood in. | Nothing. Files that are not in the cache miss straight away; the source is not asked again in that run. On a device, manifests kept in the store's document cache still plan, so a build in the store installs. |
| `batch unavailable: offline, no cached batch` | `PRECOMPILED_OFFLINE=1` is set and this machine has no batch yet. | Run once online to fill the cache. |
| `no fresh batch (<why>); N installed builds kept, not rechecked` | Earlier installs stay as they are. | Nothing; they are rechecked once a batch is available again. |

## Clock

| Line | Meaning | What to do |
| --- | --- | --- |
| `clock is before ...` | The machine's clock is wrong, typically a device before NTP. | Set the clock. Nothing installs until then. |
| `clock: ...` | A batch claims to be from the future. | Check the clock. |
| `the batch looks expired or not yet valid, and the clock is not NTP-synchronized yet; ...` | On a device: one of the checks above refused the batch before NTP answered. | Wait for NTP, then retry. |

## Cache

| Line | Meaning | What to do |
| --- | --- | --- |
| `cache dir ... is not writable; using ...` | The run used a fresh cache under `_build`. | Fix the permissions, or set `PRECOMPILED_HOME`. |
| `FAIL  cache refused (... remove it)` | A cache entry is a symlink or not a plain file; it is never followed. | Remove the path the line names. |
| `no space left while staging; emptied the document cache (<size>) and trying once more` | On a device: `/data` was full while staging an install; the documents earlier calls kept were removed to make room. | Nothing. If it repeats, set `max_document_bytes: 0` in the firmware's `config :precompiled, :device`, or a smaller `max_bytes` (see [The cache](device.md#the-cache)). |

## A dependency misses

A `MISS` line names the rule that the closest build broke, then that build
(`; closest build HASH: VARIANT, Elixir X/OTP Y, ...`, see
[When nothing matches](matching.md#when-nothing-matches)); see
[What matches](matching.md) for all the rules. Some worth knowing:

| Line | Meaning |
| --- | --- |
| `MISS  reads Mix.target() at compile time ...` | Rule 8: no build was made for your target name. It compiles from source. |
| `MISS  project sets :manager for this dependency` | Rule 9: your `deps` entry, or a package's `mix.exs`, changes how Mix builds it, with `:manager`, `:compile` or `:system_env`. It always compiles from source. |
| `MISS  built with rebar3, project builds with make` | Rule 9: the build was made by another manager than Mix uses for it here. It compiles from source. |
| `MISS  build method unknown (deps did not load: ...)` | Rule 9: `Precompiled.Host.install/2` could not load the dependencies through Mix (the warning above names why), so no build can be confirmed. Everything compiles from source. |
| `MISS  built against NAME VERSION from Hex, not the NAME Mix loads here` (`closure_source`) | Rule 6: the package, or a dependency in its tree, comes from a path or git in your project (`path:` or `git:` with `override: true`), even when `mix.lock` still holds its old Hex entry. The build was made against the Hex release. It compiles from source, against your fork. |
| `MISS  built with rebar3, project's manager for it is unknown` | Rule 9: Mix resolved no manager for the dependency here (often: its sources are not fetched yet), so the build's cannot be confirmed. It compiles from source. |
| `MISS  global rebar3 config PATH sets KEY` | Rule 9: a rebar3 dependency, and your global rebar3 config (`~/.config/rebar3/rebar.config`, or the one under `REBAR_GLOBAL_CONFIG_DIR`) sets a key that changes what rebar3 compiles, such as `erl_opts`. `... could not be read`, `... could not be checked` and `... has a .script beside it` are the same rule. It compiles from source; see [What matches](matching.md#the-fine-print). |
| `MISS  ERL_COMPILER_OPTIONS is set to options other than exactly deterministic, ...` | Rule 8: the variable changes every compile here, Elixir included, and only exactly `deterministic` has builds of its own. `ERL_AFLAGS has -env, ...` and `PATH runs at every Erlang start, ...` (a `.erlang` file) are the same rule. Unset it, or move the file, for the run that installs; see [What matches](matching.md#the-fine-print). |
| `MISS  ERL_COMPILER_OPTIONS changed after this VM's first Elixir compile, ...` | Rule 8: Elixir 1.18+ reads the variable once, on the VM's first compile, so one set in `project/0` or `config/config.exs` (or cleared there) reaches rebar3 and `compile.erlang` but not your Elixir deps. Set it in the shell, or in `mix.exs` outside any function. |
| `MISS  no ERL_COMPILER_OPTIONS=deterministic build of VERSION yet` | Rule 8 (`deterministic_not_built`): your project sets `ERL_COMPILER_OPTIONS=deterministic`, and the portal has builds of this version, but none compiled with that option yet. It compiles from source until one is published. If you set it for delta firmware updates (nerves_livebook), a precompiled build is already the same bytes in every firmware, so a run without it installs builds. |

### Dependencies that probe for a module at compile time

A build whose compile asked whether a module or an application is there,
and found nothing on the builder (see Rule 8 in
[What matches](matching.md)), misses on lines of its own. Each leaves it
compiling from source; the code in brackets is the `reason_code` a report
carries.

| Line | Meaning | What to do |
| --- | --- | --- |
| `MISS  built where Poison is absent; poison can supply it here` (`probe_definer`) | Your project has a dependency (or lock entry) that defines the module, or `code_path`: your code path holds it. Your own compile finds it, and builds other code than the build. | Nothing to fix; it compiles from source. |
| `MISS  built where OTP application wx is absent; it is installed here` (`probe_otp_app`) | The build was compiled without the OTP application in reach, and your install has it. | Nothing to fix; it compiles from source. |
| `MISS  built where Poison is absent; cannot tell whether this project supplies it` (`probe_unknown`) | A dependency outside the build's closure has no exact module list here: it is a path or git dependency that Mix evaluates or compiles (one with no `mix.exs`, `compile: false` and `app: false` has a list), the portal serves no build of it that matches your project, its build is from before the lists, or its build's own probe items do not hold here or form a cycle with this one; for an item the portal marks `declared`, a dependency's locked release is one the portal's module index has not read yet (a release from the last hour, one it could not read, a private organisation's, one replaced since the index read it), or the batch names no release index; or the dependencies did not load; or on a device. | Nothing to fix; it compiles from source. |

### Dependencies that write into kino's priv

A Kino.JS writer (see
[Foreign priv builds](matching.md#foreign-priv-builds-kino-js-writers))
misses on lines of its own. Each leaves it compiling from source, after
kino; the code in brackets is the `reason_code` a report carries.

| Line | Meaning | What to do |
| --- | --- | --- |
| `MISS  writes into kino's priv; kino compiles from source in this run` (`foreign_priv_target_compiles`) | kino itself compiles in this run (it missed, is in `:except`, was revoked, or Mix has not compiled it yet), which would wipe the writer's archives. | Nothing to fix; once kino is installed or compiled, the next run installs the writer. |
| `MISS  writes into kino's priv, which links to its sources` (`foreign_priv_target_linked`) | kino's build `priv` is a link into `deps/kino`: a kino that ships `priv/`, which nothing here writes through. | Nothing to fix; it compiles from source. |
| `MISS  writes into kino's priv; kino is not in this build` (`foreign_priv_target_missing`) | Mix counts kino as compiled, but `_build/<env>/lib/kino` is not there, or not a plain directory. | Run `mix deps.compile kino`, or let it compile. |
| `MISS  writes kino's priv/assets/Kino_VegaLite, which other also claims` (`foreign_priv_conflict`) | Another dependency, another writer of this run, kino itself, or your project has a module for the same asset directory. | Nothing to fix; both compile from source. |
| `MISS  writes into kino's priv under rule kino_js_v2, which this client does not know` (`foreign_priv_rule_unknown`) | The build was made under a newer rule than this client knows. | Upgrade `precompiled`. |
| `writes into kino's priv at compile time; not installed on a device` (`foreign_priv_device`) | On a device: the version's only builds place archives into kino's priv, which a device's store cannot take. | Ship the dependency in the firmware. |

### Dependencies whose beams hold their build's paths

A relocated build (see
[Relocated builds](matching.md#relocated-builds-paths-in-the-beams)) misses
on lines of its own. Each leaves it compiling from source; the code in
brackets is the `reason_code` a report carries.

| Line | Meaning | What to do |
| --- | --- | --- |
| `MISS  relocated build: needs OTP 28 or later` (`relocated_otp`) | OTP 27 compresses the literal table, which the rewrite does not read. | Nothing to fix; it compiles from source. |
| `MISS  relocated build: this project's paths are not its own real paths` (`relocated_paths`) | Your deps path or build path holds a symlink, is not absolute or normalised, does not exist yet, or the host is not unix. | Point `MIX_DEPS_PATH` / `MIX_BUILD_PATH` (or the project) at the real path, without a symlink. |
| `MISS  relocated build: this project's deps path is not printable ASCII` (`relocated_path_ascii`) | The path holds a byte outside printable ASCII (an accented letter, a tab). | Move the project to an ASCII path, or let it compile. |
| `MISS  relocated build: this project's deps path is not spelled as on disk` (`relocated_path_spelling`) | A component of the path is spelled otherwise than its dir lists it, for example `/users/me` for `/Users/me` on a volume that ignores case, or its parent dir cannot be listed. | Spell the path as `ls` shows it (`cd` into the project and use `pwd -P`). |
| `MISS  relocated build: this project's deps path is outside the paths it was proven at` (`relocated_path_envelope`) | The path is shorter, longer, shallower or deeper than the builder's three roots, or holds a character none has (`+`, `!`, `%` ...). | Nothing to fix; it compiles from source. |
| `MISS  relocated build: ...` (`relocation_refused`) | The record does not match the served beams, its roots are not the builder's, or the rewrite would not be this VM's own compile. | Nothing to fix; report it if it repeats. |
| `FAIL  relocation refused: ...` (`relocation_refused`) | At install: a served beam was not compiled from the package's dir under the record's deps path, or does not hold exactly the record's paths. Nothing was installed; the dependency compiles from source. | Nothing to fix; report it if it repeats. |

### Builds from another release of your system

These lines come from rule 1, when the only builds are for other
releases of your Nerves system (see
[What matches](matching.md#the-fine-print)). Each one leaves the
dependency compiling from source; the code in brackets is the
`reason_code` a report carries.

| Line | Meaning | What to do |
| --- | --- | --- |
| `MISS  built for nerves_system_rpi4 2.1.0 (toolchain 15.3), project has 2.3.0 (toolchain 15.4)` (`system_version_abi`) | The build has native code, and was made with another toolchain series (or another toolchain package) than your release uses. A `?` means that toolchain's series is not known. | Nothing to fix: a build for your release, or for one on the same series, will match once the portal has one. |
| `MISS  built on OTP 28.2.0, release has 28.1.0` (`toolchain_otp_minor`) | The native build was made on a newer OTP than your release ships, or another OTP major. A `?` means one of the two is not recorded. | Nothing to fix; a build made on your OTP, or an older one of the same major, will match. Moving to a newer system release often helps. |
| `MISS  libssl.so.3 missing on target` (`needed_lib_missing`) | The native code needs a shared library your release does not have. On a device, the device itself lacks it. | Use a system release that includes the library, or let it compile from source. On a device, check the firmware's system. |
| `MISS  libstdc++.so.6 lacks GLIBCXX_3.4.32` (`symbol_version_missing`) | Your release (or on a device, the device) has the library, but an older one that does not define a symbol version the native code needs. | As above: a newer system release, or a build made on yours. |
| `MISS  nerves_system_rpi4 2.4.0 not yet known to the portal` (`system_unknown`) | The batch's systems table has no entry for your release, or not yet its libraries or OTP, so no native build from another release can be checked against it. | Wait: the portal records new releases of a system after they appear, and native builds start to match then. Builds made on your exact release still match now. |
| `MISS  reads the Nerves system at compile time` (`system_bound_compile`) | A beam-only build from another release, of a dependency whose sources read the Nerves system (`Nerves.Env`) at compile time, so its beams may carry the system's version or settings. | Nothing to fix: only a build made on your exact release matches it. |
| `MISS  build predates elf` (`build_predates`) | A native build from another release that does not record which libraries it needs, so it cannot be checked against your release. | Nothing to fix; newer builds record it. |

On a device, `needed_lib_missing` and `symbol_version_missing` also come
from the check against the device's own libraries, for builds of your
exact release too: `{:error, {:libs, app, reason}}`.

### Host-native builds

With `host_native: true` (see
[What matches](matching.md#host-native-builds-opt-in)), a dependency no
other build serves can miss on a host-native build:

| Line | Meaning | What to do |
| --- | --- | --- |
| `MISS  built for x86_64-linux-gnu, this machine is aarch64-apple-darwin24.6.0` (`triple_differs`) | The build was made for another machine type or libc. macOS, musl and 32-bit hosts get no host-native builds. | Nothing to fix; it compiles from source. |
| `MISS  built for NIF 2.17, this VM has 2.16` (`nif_version_newer`) | The build was made on an OTP whose NIF version your VM cannot load. | Move to a newer OTP of the same major, or let it compile. |
| `MISS  libx-1.0.0.tar.gz not in the package's checksum file` (`origin_unverified`) | The `.so` came from an archive the package's own checksum file under `deps/` does not pin with that sha256, or that file is missing or not a plain map. | Run `mix deps.get`; otherwise let it compile. |
| `MISS  native library compiled by the build, not a checksum-pinned download` (`origin_unverified`) | The build's `.so` was compiled on the builder rather than downloaded from the package's upstream release; its compiler flags may have assumed the builder's CPU. | Nothing to fix; it compiles from source. |

`toolchain_otp_minor`, `needed_lib_missing` and `symbol_version_missing`
mean what they do above, for your machine's OTP and libraries.

## A bug

| Line | Meaning | What to do |
| --- | --- | --- |
| `internal error, compiling from source` | A bug in this library. Your build carries on. | Please [report it](https://github.com/TomHoenderdos/elixir_precompiled/issues) with the line. |
| `MISS  trust check crashed: <error>` | A bug in this library while checking the root or batch; nothing was refused. Every dependency compiles from source, installed builds too. | Please report it with the line. |
| `MISS  candidate crashed: <error>` | A bug in this library while checking that one dependency. It compiles from source; the rest are checked as usual. | Please report it with the line. |

Still stuck? See [Known limitations](limitations.md).
