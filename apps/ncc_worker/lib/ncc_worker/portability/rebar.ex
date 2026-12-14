defmodule NccWorker.Portability.Rebar do
  @moduledoc """
  Spec R1 "Other OS processes" and R0 for rebar3-built packages and closure
  dependencies. rebar3 compiles in its own VM, which the trace reaches only
  through `ERL_AFLAGS`; hooks and plugins run programs no trace sees.

  Mix (`Mix.Tasks.Deps.Compile.do_rebar3/2`, Elixir 1.19 and 1.20) runs
  `rebar3 bare compile` with `REBAR_PROFILE=prod`,
  `REBAR_SKIP_PROJECT_PLUGINS=true` and `REBAR_CONFIG` set to the
  `mix.rebar.config` it wrote (`rebar.config.script` evaluated, parent
  `overrides` applied, `project_plugins` dropped). Only that run counts, so
  the active sections are the top level and the `default` and `prod`
  profiles. A hook or plugin key counts in an active section, and at any
  depth inside `overrides` (fail closed).

  Rules, each fail closed (an unknown shape counts):

    * Hooks count only on `compile`, `erlc_compile`, `app_compile` and
      `escriptize` (`rebar_prv_escriptize` runs its own hooks), so a
      `clean` hook does not refuse. A namespaced command and a
      `provider_hooks` entry on these commands count. A hook refuses even
      for a natively built app: rebar3 runs it untraced.
    * One reviewed hook passes (`reviewed_hooks/0`, `allowed_hooks/3`):
      quic's `sh c_src/build_nif.sh`, only as an entry of the app's own
      active sections, when the tarball and on-disk copies have a reviewed
      sha256 and the build env leaves `QUIC_BUILD_NIF` unset.
    * `plugins` refuse unless every entry is a reviewed Hex plugin
      (`@reviewed_plugins`), bare or with a version requirement. Their
      `init/1` changes rebar3 state no trace sees, so
      `NccWorker.Portability.RebarPlugins` pins the releases by version and
      Hex outer checksum (`named_plugins/2`).
    * `platform_define` is decided when the OTP major alone decides its
      regex (`major_regex?/1`). Any other regex string is a compile input,
      `%{"kind" => "platform_define", "regex", "matched"}` against
      `arch/0`, for the client to recompute. A non-string regex refuses.
    * A dependency's `rebar.config.script` is evaluated by Mix in the
      traced VM, so its reads are judged there; rebar3 reads only the
      resulting `mix.rebar.config`, held to these rules. Without that file
      a script refuses. A scripted parent's overrides are read from its own
      `mix.rebar.config` (`parent_overrides/1`); without it, unjudged.
    * What rebar3 evaluates itself refuses: an `.app.src.script` (except
      `allowed_app_src_scripts/2`) and an `.app.src` whose `vsn` is not a
      plain string or is a directive (`git`, `semver`, ...). Its result
      lands in the published `.app`. Searched in `src` and every
      `src_dirs` dir; an unreadable `src_dirs` makes every dir count.

  The judge (`check_sources/3`) reads config from the checksum-verified Hex
  tarball (`tarball_sources/1`), never from `deps/<d>/`, which an untraced
  hook can rewrite. Parent `overrides` come from the parent's tarball. The
  `mix.rebar.config` rebar3 read is a second check; a missing one is
  unjudged. `check/2` applies the rules to files on disk (tests only).
  Config is read with `NccWorker.Portability.HexFiles.parse/1` (bounded, no
  atoms); an unreadable config refuses.

  Coverage (`coverage/2`): the child VM trace must have its sentinel, no
  problems, and an ok `compile:file/2` return with the beam's sha256 for
  every beam in `ebin`, which the beam must still have. rebar3 ends with
  `erlang:halt/1`, which can drop the last return line, so one beam without
  a return is a `{:gap, module}`, not taint; two or more taint.
  `{:unjudged, _}`: a compile error, a missing `ebin`, or an empty `ebin`
  with no child trace.
  """

  alias NccWorker.Portability.HexFiles

  @hook_keys ~w(pre_hooks post_hooks provider_hooks plugins)
  # Release pins live in `RebarPlugins.pins/0`. None compiles ports, and
  # `BuildCache.dep_target_agnostic_rule2?/4`'s clearance of `port_specs`
  # and `port_env` depends on that: review it before adding a port compiler.
  @reviewed_plugins ~w(rebar3_hex rebar3_ex_doc rebar3_lint rebar3_proper coveralls covertool)
  # `escriptize`: `rebar_prv_escriptize` runs its own hooks, and a compile
  # provider hook can run it.
  @compile_commands ~w(compile erlc_compile app_compile escriptize)
  @active_profiles ~w(default prod)
  @max_config_bytes 1024 * 1024
  @max_contents_bytes 64 * 1024 * 1024
  @config_files [~c"rebar.config", ~c"rebar.config.script"]
  # `vsn` strings rebar3 runs a command for (`rebar_utils:vcs_vsn_cmd/3`):
  # "git" writes the user's own `git describe`, so the `.app` differs.
  @vsn_directives ~w(git semver hg pkg git_subdir)

  @typedoc """
  A rebar3 app's own config files: `rebar.config`'s text (or `nil`) and
  whether it has a script. As a parent, a scripted app also carries
  `mix_config:`, the path of the `mix.rebar.config` Mix wrote from the
  script's result (or `{:unjudged, why}`).
  """
  @type sources :: %{
          required(:config) => binary() | nil | :unreadable,
          required(:script?) => boolean(),
          optional(:app_src_scripts) => [String.t()],
          optional(:app_srcs) => [{String.t(), binary() | :unreadable}],
          optional(:mix_config) => String.t() | {:unjudged, String.t()},
          optional(:reviewed) => [{String.t(), String.t()}],
          optional(:reviewed_scripts) => [String.t()]
        }

  # quic 2.1.4, 2.6.1 and 2.7.0 share this script: it exits 0 unless
  # `QUIC_BUILD_NIF=1`, else it builds only into quic's own tree.
  @reviewed_hooks %{
    "quic" => %{
      hooks: [
        {"(linux|darwin|solaris)", "sh c_src/build_nif.sh"},
        {"(freebsd|netbsd|openbsd)", "sh c_src/build_nif.sh"}
      ],
      file: "c_src/build_nif.sh",
      sha256: ["e92786641bbfba08e0640db6eca95247b468bd923729d0e5b199e9a278b2ab0b"],
      env: "QUIC_BUILD_NIF"
    }
  }

  # Reviewed `.app.src.script`s, by the Hex outer checksum of the release.
  # jesse 1.8.2's reads only the OTP major, which the client checks.
  # gproc's changes the config only for a "zomp" vsn, which neither
  # release has, so its `.app` is the same on every host.
  @gproc_app_src_script %{
    "src/gproc.app.src.script" =>
      "35edb4115b4a43cff9ca220cb0402af1181e8633389aed86ec78259e84b4816c"
  }

  @reviewed_app_src_scripts %{
    "46c9c46f673f07d9df4158d1acf62b0d0188db35e8996833075e28b4fe639bad" => %{
      release: {"jesse", "1.8.2"},
      scripts: %{
        "src/jesse.app.src.script" =>
          "eb6aaa74916f560f5f5998277f22c187c38ce657c79f4c837e384e9d5784e04d"
      }
    },
    "70c6f8c91fa5974296cd87974949d8eab953230414f31c4a623ff75131e0827a" => %{
      release: {"gproc", "1.2.0"},
      scripts: @gproc_app_src_script
    },
    "143a8ce6eb59610a351178482b629d2b052c69df84c9c50b9c13ae38354c8c14" => %{
      release: {"gproc", "1.3.0"},
      scripts: @gproc_app_src_script
    }
  }

  @doc """
  The static rebar3 rules for the source dir `dest` as it is on disk and,
  when given, the `mix.rebar.config` Mix wrote for rebar3.
  """
  @spec check(String.t(), String.t() | nil) ::
          :ok | {:inputs, [map()]} | {:refuse, String.t()} | {:unjudged, String.t()}
  # A dependency's own build files, read as data; nothing is evaluated.
  # sobelow_skip ["Traversal.FileModule"]
  def check(dest, mix_config \\ nil) when is_binary(dest) do
    config =
      case read_file(Path.join(dest, "rebar.config")) do
        {:ok, text} -> text
        :absent -> nil
        :error -> :unreadable
      end

    {scripts, srcs} = dest |> app_src_paths() |> Enum.split_with(&app_src_script?/1)

    sources = %{
      config: config,
      script?: File.exists?(Path.join(dest, "rebar.config.script")),
      app_src_scripts: Enum.map(scripts, &Path.relative_to(&1, dest)),
      app_srcs: Enum.map(srcs, &{Path.relative_to(&1, dest), app_src_text(&1)})
    }

    check_sources(sources, [], mix_config)
  end

  # Paths under the dependency's own source dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp app_src_paths(dest) do
    Path.wildcard(Path.join(dest, "**/*.app.src")) ++
      Path.wildcard(Path.join(dest, "**/*.app.src.script"))
  end

  defp app_src_text(path) do
    case read_file(path) do
      {:ok, text} -> text
      _ -> :unreadable
    end
  end

  @doc """
  The static rebar3 rules for one app's `sources` (from its verified
  tarball), with the `sources` of its rebar3 parents, whose top-level
  `overrides` Mix applies to it, and the `mix.rebar.config` rebar3 read.
  """
  @spec check_sources(sources(), [sources()], String.t() | nil) ::
          :ok | {:inputs, [map()]} | {:refuse, String.t()} | {:unjudged, String.t()}
  def check_sources(%{script?: true}, _parents, nil),
    do: {:refuse, "rebar3 build evaluates rebar.config.script"}

  def check_sources(%{config: own} = sources, parents, mix_config) do
    reviewed = Map.get(sources, :reviewed, [])

    with {:ok, own_terms} <- parse_own(own),
         {:ok, inherited} <- parent_overrides(parents),
         :ok <- app_src(sources, src_dirs(own_terms ++ inherited ++ mix_terms(mix_config))),
         {:ok, own_inputs} <- inputs(config({:ok, own_terms ++ inherited}, reviewed)),
         {:ok, mix_inputs} <- inputs(mix_config(mix_config, reviewed)) do
      case Enum.uniq(own_inputs ++ mix_inputs) do
        [] -> :ok
        items -> {:inputs, items}
      end
    end
  end

  @doc """
  The dirs, relative to the app's own dir, that rebar3 builds the app under
  (`<dir>/<profile>/plugins` holds the plugins it installs): `_build`, and
  the `base_dir` the compile's `REBAR_BASE_DIR` (`env_base`, rebar3 lets it
  win) or else the `mix.rebar.config` rebar3 read (`mix_config`, a path; it
  holds the dependency's rebar.config as Mix loaded it, its parents'
  overrides applied) sets in an active section (coverage drop 2026-11-22,
  F9: jhn_stdlib's `{base_dir, ".build"}`). `_build` is always one of them,
  so a plugin planted there is still judged. A `base_dir` that is not one
  relative path inside the app's dir (absolute, empty, with a `..` that
  leaves it, not a string), two that differ, or a config that cannot be
  read cannot be judged. No config, or none that sets it, is `_build`.
  """
  @spec base_dirs(String.t() | term(), String.t() | nil) ::
          {:ok, [String.t()]} | {:unjudged, String.t()}
  def base_dirs(mix_config, env_base) do
    with {:ok, configured} <- configured_base(mix_config),
         {:ok, base} <- chosen_base(env_base, configured) do
      {:ok, Enum.uniq(["_build", base])}
    end
  end

  defp chosen_base(env_base, _configured) when is_binary(env_base) and env_base != "",
    do: relative_base(env_base)

  defp chosen_base(_env_base, nil), do: {:ok, "_build"}
  defp chosen_base(_env_base, configured), do: {:ok, configured}

  defp configured_base(path) when is_binary(path) do
    with {:ok, text} <- read_file(path),
         {:ok, terms} <- HexFiles.parse(text) do
      values =
        for section <- active_sections(terms),
            {{:atom, "base_dir"}, value} <- List.wrap(section),
            uniq: true,
            do: value

      case values do
        [] -> {:ok, nil}
        [value] -> relative_base(value)
        _ -> unjudged_base(values)
      end
    else
      :absent -> {:ok, nil}
      _ -> {:unjudged, "rebar3 base_dir cannot be judged: mix.rebar.config cannot be read"}
    end
  end

  defp configured_base(_path), do: {:ok, nil}

  defp relative_base(value) when is_list(value) do
    if Enum.all?(value, &(is_integer(&1) and &1 in 1..0x10FFFF)),
      do: relative_base(List.to_string(value)),
      else: unjudged_base(value)
  rescue
    _ -> unjudged_base(value)
  end

  defp relative_base(value) when is_binary(value) do
    parts = value |> Path.split() |> Enum.reject(&(&1 == "."))

    if Path.type(value) == :relative and parts != [] and ".." not in parts,
      do: {:ok, Path.join(parts)},
      else: unjudged_base(value)
  end

  defp relative_base(value), do: unjudged_base(value)

  defp unjudged_base(value),
    do: {:unjudged, "rebar3 base_dir cannot be judged: #{inspect(value, limit: 5)}"}

  @doc """
  The reviewed plugins (`@reviewed_plugins`) that `sources`' config and the
  `mix.rebar.config` rebar3 read (a path, or anything else for none) name in
  their active sections: what rebar3 installs for the app, which
  `NccWorker.Portability.RebarPlugins` then finds installed. A config that
  cannot be read names none (`check_sources/3` refuses it).
  """
  @spec named_plugins(sources(), String.t() | term()) :: [String.t()]
  def named_plugins(%{config: own}, mix_config) do
    from_mix =
      with path when is_binary(path) <- mix_config,
           {:ok, text} <- read_file(path),
           {:ok, terms} <- HexFiles.parse(text) do
        terms
      else
        _ -> []
      end

    own_terms =
      case parse_own(own) do
        {:ok, terms} -> terms
        _ -> []
      end

    for terms <- [own_terms, from_mix],
        section <- active_sections(terms),
        {{:atom, "plugins"}, plugins} <- List.wrap(section),
        is_list(plugins),
        plugin <- plugins,
        name = plugin_name(plugin),
        name in @reviewed_plugins,
        uniq: true,
        do: name
  end

  defp app_src(sources, dirs) do
    read? = fn path -> dirs == :any or Path.dirname(path) in dirs end

    scripts = Map.get(sources, :app_src_scripts, []) -- Map.get(sources, :reviewed_scripts, [])

    if Enum.any?(scripts, read?) do
      {:refuse, "rebar3 build evaluates an .app.src.script"}
    else
      sources
      |> Map.get(:app_srcs, [])
      |> Enum.filter(fn {path, _text} -> read?.(path) end)
      |> Enum.map(fn {_path, text} -> app_src_vsn(text) end)
      |> Enum.find(:ok, &(&1 != :ok))
    end
  end

  defp src_dirs(terms) do
    terms
    |> src_dirs_values()
    |> Enum.reduce_while(MapSet.new(["src"]), fn value, acc ->
      case src_dir_list(value) do
        {:ok, dirs} -> {:cont, MapSet.union(acc, MapSet.new(dirs))}
        :error -> {:halt, :any}
      end
    end)
  end

  defp src_dirs_values({{:atom, "src_dirs"}, value}), do: [value]
  defp src_dirs_values(term) when is_tuple(term), do: term |> Tuple.to_list() |> src_dirs_values()

  defp src_dirs_values(term) when is_list(term) do
    if List.ascii_printable?(term), do: [], else: Enum.flat_map(term, &src_dirs_values/1)
  end

  defp src_dirs_values(_term), do: []

  defp src_dir_list(value) when is_list(value) do
    dirs = Enum.map(value, &src_dir/1)
    if :error in dirs, do: :error, else: {:ok, dirs}
  end

  defp src_dir_list(_value), do: :error

  defp src_dir({dir, opts}) when is_list(opts), do: src_dir(dir)
  defp src_dir(dir) when is_binary(dir), do: normal_dir(dir)

  defp src_dir(dir) when is_list(dir) and dir != [] do
    if List.ascii_printable?(dir), do: normal_dir(List.to_string(dir)), else: :error
  end

  defp src_dir(_dir), do: :error

  defp normal_dir(dir) do
    parts = dir |> Path.split() |> Enum.reject(&(&1 == "."))

    cond do
      parts == [] -> "."
      Path.type(dir) != :relative or ".." in parts -> :error
      true -> Path.join(parts)
    end
  end

  # An unreadable file gives none here; the config rules refuse it.
  defp mix_terms(path) when is_binary(path) do
    with {:ok, text} <- read_file(path),
         {:ok, terms} <- HexFiles.parse(text) do
      terms
    else
      _ -> []
    end
  end

  defp mix_terms(_path), do: []

  defp app_src_vsn(text) when is_binary(text) do
    case HexFiles.parse(text) do
      {:ok, [{{:atom, "application"}, {:atom, _app}, props}]} when is_list(props) ->
        props |> Enum.flat_map(&vsn_of/1) |> plain_vsn()

      _ ->
        {:refuse, "rebar3 build .app.src unreadable"}
    end
  end

  defp app_src_vsn(_unreadable), do: {:refuse, "rebar3 build .app.src unreadable"}

  defp vsn_of({{:atom, "vsn"}, vsn}), do: [vsn]
  defp vsn_of(_prop), do: []

  defp plain_vsn([vsn]) when is_list(vsn) and vsn != [] do
    if List.ascii_printable?(vsn) and List.to_string(vsn) not in @vsn_directives,
      do: :ok,
      else: computed_vsn()
  end

  defp plain_vsn(_vsns), do: computed_vsn()

  defp computed_vsn, do: {:refuse, "rebar3 build computes its .app.src vsn"}

  defp app_src_script?(path), do: String.ends_with?(path, ".app.src.script")

  defp app_src?(path),
    do: String.ends_with?(path, ".app.src") or app_src_script?(path)

  defp plugin_name({:atom, name}), do: name
  defp plugin_name({{:atom, name}, _requirement}), do: name
  defp plugin_name(_plugin), do: nil

  defp inputs(:ok), do: {:ok, []}
  defp inputs({:inputs, items}), do: {:ok, items}
  defp inputs(other), do: other

  @doc """
  The plugins a rebar3 config may name (`@reviewed_plugins`); every other
  `plugins` entry refuses. None compiles ports (design S24 1.5).
  """
  @spec reviewed_plugins() :: [String.t()]
  def reviewed_plugins, do: @reviewed_plugins

  @doc """
  The reviewed hook files: `%{app => {script path, variable}}`, the script
  `allowed_hooks/3` wants the on-disk sha256 of, taken before the compile
  and only when the build env leaves the variable unset.
  """
  @spec reviewed_hooks() :: %{String.t() => {String.t(), String.t()}}
  def reviewed_hooks, do: Map.new(@reviewed_hooks, fn {app, r} -> {app, {r.file, r.env}} end)

  @doc """
  The reviewed `{Arch, Script}` compile hooks `app` may run (`sources`'
  `reviewed:`): its entry's hooks when both the copy of its script in the
  verified Hex tarball `tarball` and `disk_sha256`, the copy on disk before
  the compile, have a reviewed sha256; `[]` otherwise.
  """
  @spec allowed_hooks(String.t(), binary() | nil, String.t() | nil) :: [{String.t(), String.t()}]
  def allowed_hooks(app, tarball, disk_sha256) do
    with %{} = entry <- Map.get(@reviewed_hooks, app),
         true <- disk_sha256 in entry.sha256,
         {:ok, bytes} <- tarball_file(tarball, entry.file),
         true <- sha256(bytes) in entry.sha256 do
      entry.hooks
    else
      _ -> []
    end
  end

  @doc """
  The `.app.src.script`s of a rebar3 app that are let through
  (`@reviewed_app_src_scripts`, coverage drop 2026-11-22, F8): those of the
  release whose Hex outer checksum `tarball` (its verified bytes) has, when
  the app's tree on disk before the compile (`tree`, `NccWorker.Portability.Trees`)
  was that tarball's and holds the reviewed copy. `[]` otherwise.
  """
  @spec allowed_app_src_scripts(binary() | nil, term()) :: [String.t()]
  def allowed_app_src_scripts(tarball, {:ok, members}) when is_binary(tarball) do
    case Map.get(@reviewed_app_src_scripts, sha256(tarball)) do
      %{scripts: scripts} -> for {path, sha} <- scripts, Map.get(members, path) == sha, do: path
      nil -> []
    end
  end

  def allowed_app_src_scripts(_tarball, _tree), do: []

  # `tar` is `contents_tar/1`'s, inflated under 64 MiB.
  # sobelow_skip ["DOS.Tar"]
  defp tarball_file(bytes, path) when is_binary(bytes) do
    with {:ok, tar} <- contents_tar(bytes),
         {:ok, [{_name, body}]} <-
           :erl_tar.extract({:binary, tar}, [:memory, {:files, [String.to_charlist(path)]}]) do
      {:ok, body}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp tarball_file(_bytes, _path), do: :error

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp parse_own(nil), do: {:ok, []}
  defp parse_own(text) when is_binary(text), do: parse_or_refuse(text)
  defp parse_own(_unreadable), do: {:refuse, "rebar3 build config unreadable"}

  defp parse_or_refuse(text) do
    case HexFiles.parse(text) do
      {:ok, terms} -> {:ok, terms}
      :error -> {:refuse, "rebar3 build config unreadable"}
    end
  end

  # A scripted parent's evaluated overrides are checked on top of its
  # tarball's (fail closed).
  defp parent_overrides(parents) do
    Enum.reduce_while(parents, {:ok, []}, fn parent, {:ok, acc} ->
      with {:ok, terms} <- parse_own(parent.config),
           {:ok, evaluated} <- evaluated_terms(parent) do
        {:cont, {:ok, acc ++ top_overrides(terms) ++ top_overrides(evaluated)}}
      else
        other -> {:halt, other}
      end
    end)
  end

  defp top_overrides(terms), do: for({{:atom, "overrides"}, _} = o <- terms, do: o)

  defp evaluated_terms(%{script?: false}), do: {:ok, []}

  defp evaluated_terms(%{script?: true, mix_config: path}) when is_binary(path) do
    with {:ok, text} <- read_file(path),
         {:ok, terms} <- HexFiles.parse(text) do
      {:ok, terms}
    else
      :absent -> {:unjudged, "a rebar3 parent's mix.rebar.config is missing"}
      _ -> {:unjudged, "a rebar3 parent's mix.rebar.config is unreadable"}
    end
  end

  defp evaluated_terms(%{script?: true, mix_config: {:unjudged, _} = unjudged}), do: unjudged

  defp evaluated_terms(%{script?: true}),
    do: {:unjudged, "a rebar3 parent evaluates rebar.config.script"}

  @doc """
  `rebar.config` and `rebar.config.script` from a Hex tarball's
  `contents.tar.gz`, inflated under a bound; `{:unjudged, _}` without a
  verified tarball or when it cannot be read.
  """
  @spec tarball_sources(binary() | nil) :: {:ok, sources()} | {:unjudged, String.t()}
  def tarball_sources(nil), do: {:unjudged, "rebar3 app has no verified Hex tarball"}

  # `tar` is `contents_tar/1`'s, inflated under 64 MiB.
  # sobelow_skip ["DOS.Tar"]
  def tarball_sources(bytes) when is_binary(bytes) do
    with {:ok, tar} <- contents_tar(bytes),
         {:ok, names} <- :erl_tar.table({:binary, tar}),
         app_srcs = Enum.filter(names, &app_src?(List.to_string(&1))),
         {:ok, files} <-
           :erl_tar.extract({:binary, tar}, [:memory, {:files, @config_files ++ app_srcs}]) do
      sources(Map.new(files, fn {name, body} -> {List.to_string(name), body} end))
    else
      _ -> {:unjudged, "rebar3 app's verified Hex tarball is unreadable"}
    end
  rescue
    _ -> {:unjudged, "rebar3 app's verified Hex tarball is unreadable"}
  end

  @doc """
  The inflated `contents.tar.gz` of a Hex tarball's bytes, under the 64 MiB
  cap; `:error` when it is missing, corrupt or over the cap. The one reader
  of a tarball's contents the judge uses (`tarball_sources/1`,
  `NccWorker.Portability.Trees`).
  """
  @spec contents_tar(binary()) :: {:ok, binary()} | :error
  def contents_tar(bytes) when is_binary(bytes) do
    with {:ok, gz} <- outer_contents(bytes), do: inflate(gz)
  end

  # The outer Hex tar is not compressed: a member is no larger than `bytes`.
  # sobelow_skip ["DOS.Tar"]
  defp outer_contents(bytes) do
    case :erl_tar.extract({:binary, bytes}, [:memory, {:files, [~c"contents.tar.gz"]}]) do
      {:ok, [{_name, gz}]} -> {:ok, gz}
      _ -> :error
    end
  end

  defp inflate(gz) do
    case Compatibility.StaticPriv.inflate(gz, @max_contents_bytes) do
      {:ok, tar} -> {:ok, tar}
      _ -> :error
    end
  end

  defp sources(%{"rebar.config" => config} = files) when byte_size(config) > @max_config_bytes,
    do: sources(%{files | "rebar.config" => :unreadable})

  defp sources(files) do
    {scripts, srcs} =
      files |> Map.keys() |> Enum.filter(&app_src?/1) |> Enum.split_with(&app_src_script?/1)

    {:ok,
     %{
       config: Map.get(files, "rebar.config"),
       script?: Map.has_key?(files, "rebar.config.script"),
       app_src_scripts: Enum.sort(scripts),
       app_srcs: for(src <- Enum.sort(srcs), do: {src, bounded(files[src])})
     }}
  end

  defp bounded(text) when byte_size(text) <= @max_config_bytes, do: text
  defp bounded(_text), do: :unreadable

  defp mix_config(nil, _reviewed), do: :ok

  defp mix_config({:unjudged, _} = unjudged, _reviewed), do: unjudged

  # sobelow_skip ["Traversal.FileModule"]
  defp mix_config(path, reviewed) when is_binary(path) do
    case read_file(path) do
      {:ok, text} -> config(HexFiles.parse(text), reviewed)
      :absent -> {:unjudged, "rebar3 mix.rebar.config missing"}
      :error -> {:refuse, "rebar3 build config unreadable"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_config_bytes ->
        case File.read(path) do
          {:ok, text} -> {:ok, text}
          _ -> :error
        end

      {:error, :enoent} ->
        :absent

      _ ->
        :error
    end
  end

  defp config({:ok, terms}, reviewed) do
    sections = active_sections(terms)

    overrides =
      for section <- sections,
          {{:atom, "overrides"}, value} <- List.wrap(section),
          do: value

    case Enum.find(@hook_keys, &(runs?(sections, &1, reviewed) or nested?(overrides, &1))) do
      nil -> platform_define(sections)
      key -> {:refuse, "rebar3 build runs #{key}"}
    end
  end

  defp config(:error, _reviewed), do: {:refuse, "rebar3 build config unreadable"}

  defp active_sections(terms) do
    profiles =
      for {{:atom, "profiles"}, list} when is_list(list) <- terms,
          {{:atom, name}, body} when name in @active_profiles and is_list(body) <- list,
          do: body

    [terms | profiles]
  end

  # A reviewed hook passes only here, never inside `overrides`.
  defp runs?(sections, key, reviewed) do
    Enum.any?(sections, fn section ->
      Enum.any?(List.wrap(section), fn
        {{:atom, ^key}, value} -> counts?(key, value, reviewed)
        _ -> false
      end)
    end)
  end

  defp nested?(terms, key) do
    any_term?(terms, fn
      {{:atom, ^key}, value} -> counts?(key, value, [])
      _ -> false
    end)
  end

  defp counts?(_key, [], _reviewed), do: false

  defp counts?(hooks, value, reviewed) when hooks in ["pre_hooks", "post_hooks"],
    do: not proper_list?(value) or Enum.any?(value, &compile_hook?(&1, reviewed))

  defp counts?("plugins", value, _reviewed),
    do: not proper_list?(value) or not Enum.all?(value, &hex_plugin?/1)

  defp counts?("provider_hooks", value, _reviewed),
    do: not proper_list?(value) or Enum.any?(value, &compile_provider_hooks?/1)

  defp counts?(_key, _value, _reviewed), do: true

  defp compile_hook?({{:atom, command}, _script}, _reviewed), do: command in @compile_commands

  defp compile_hook?({arch, {:atom, command}, script}, reviewed),
    do: command in @compile_commands and not reviewed_hook?(arch, command, script, reviewed)

  defp compile_hook?(_entry, _reviewed), do: true

  defp reviewed_hook?(arch, "compile", script, reviewed) do
    with {:ok, arch} <- regex_text(arch),
         {:ok, script} <- regex_text(script) do
      {arch, script} in reviewed
    else
      _ -> false
    end
  end

  defp reviewed_hook?(_arch, _command, _script, _reviewed), do: false

  defp compile_provider_hooks?({{:atom, type}, hooks}) when type in ["pre", "post"] do
    not proper_list?(hooks) or
      Enum.any?(hooks, fn
        {{:atom, command}, _provider} ->
          command in @compile_commands

        _entry ->
          true
      end)
  end

  defp compile_provider_hooks?(_entry), do: true

  defp hex_plugin?({:atom, name}), do: name in @reviewed_plugins

  defp hex_plugin?({{:atom, name}, requirement}) when name in @reviewed_plugins do
    with {:ok, text} <- regex_text(requirement),
         {:ok, _parsed} <- Version.parse_requirement(text) do
      true
    else
      _ -> false
    end
  end

  defp hex_plugin?(_plugin), do: false

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_term), do: false

  # A regex `:re` cannot compile, or that is not ASCII, records
  # `config_unrecorded` instead of a `platform_define` input.
  defp platform_define(sections) do
    searched =
      Enum.map(sections, fn
        section when is_list(section) -> Enum.reject(section, &inactive?/1)
        other -> other
      end)

    defines =
      collect(
        searched,
        &(is_tuple(&1) and tuple_size(&1) > 0 and elem(&1, 0) == {:atom, "platform_define"})
      )

    defines
    |> Enum.reduce_while([], fn define, acc ->
      case define_input(define) do
        :decided -> {:cont, acc}
        {:input, item} -> {:cont, [item | acc]}
        :refuse -> {:halt, :refuse}
      end
    end)
    |> case do
      :refuse -> {:refuse, "rebar3 build uses platform_define"}
      [] -> :ok
      items -> {:inputs, items |> Enum.reverse() |> Enum.uniq()}
    end
  end

  defp define_input(define) do
    case define_regex(define) do
      {:ok, text} -> if major_regex?(text), do: :decided, else: {:input, arch_input(text)}
      :error -> :refuse
    end
  end

  defp define_regex({{:atom, "platform_define"}, regex, _key}), do: regex_text(regex)
  defp define_regex({{:atom, "platform_define"}, regex, _key, _value}), do: regex_text(regex)
  defp define_regex(_define), do: :error

  @unrecorded %{"kind" => "config_unrecorded"}

  # rebar3's own test (`rebar_utils:is_arch/1`); ASCII only, so rebar3's
  # charlist and this binary are the same pattern. Capped by
  # `Compatibility.CompileInputs.regex?/1`; rebar3 runs it here anyway.
  # sobelow_skip ["DOS.Regex"]
  defp arch_input(text) do
    with true <- ascii?(text),
         true <- Compatibility.CompileInputs.regex?(text),
         {:ok, compiled} <- :re.compile(text) do
      matched = :re.run(arch(), compiled, [{:capture, :none}]) == :match
      %{"kind" => "platform_define", "regex" => text, "matched" => matched}
    else
      _ -> @unrecorded
    end
  rescue
    _ -> @unrecorded
  end

  defp ascii?(text), do: for(<<c <- text>>, reduce: true, do: (acc -> acc and c < 128))

  @doc """
  The builder's arch string as rebar3 computes it (`rebar_utils:get_arch/0`):
  `<OTP version>-<system_architecture>-<wordsize in bits>`, the OTP version
  read from `<root>/releases/<major>/OTP_VERSION` as `otp_version_of/2`
  reads it.
  """
  @spec arch() :: String.t()
  def arch do
    words = Integer.to_string(8 * :erlang.system_info({:wordsize, :external}))
    system = List.to_string(:erlang.system_info(:system_architecture))
    otp_version() <> "-" <> system <> "-" <> words
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp otp_version do
    release = List.to_string(:erlang.system_info(:otp_release))
    file = Path.join([List.to_string(:code.root_dir()), "releases", release, "OTP_VERSION"])
    otp_version_of(File.read(file), release)
  end

  @doc """
  The OTP version from `OTP_VERSION`'s `read` result, as
  `rebar_utils:otp_release1/1` (rebar3 3.22 to 3.28) takes it: everything
  before the first `**` when there is one, else the contents with every
  trailing newline trimmed; `release`, the major, when the file cannot be
  read.
  """
  @spec otp_version_of({:ok, binary()} | {:error, term()}, String.t()) :: String.t()
  def otp_version_of({:ok, vsn}, _release) when is_binary(vsn) do
    case :binary.match(vsn, "**") do
      {pos, _} -> binary_part(vsn, 0, pos)
      :nomatch -> String.trim_trailing(vsn, "\n")
    end
  end

  def otp_version_of(_read, release), do: release

  defp inactive?({{:atom, key}, _value}), do: key in ["profiles", "project_plugins"]
  defp inactive?(_term), do: false

  defp collect(term, fun) do
    own = if fun.(term), do: [term], else: []
    own ++ Enum.flat_map(inner(term), &collect(&1, fun))
  end

  # The arch string starts with the full OTP version, and the client checks
  # only the major. Digits, `R`, digit classes and `( | )` groups of them,
  # optionally quantified, consume only what comes before the first `.` or
  # `-`. A regex with a branch that always matches, or whose branches all
  # never match, decides the same on every host and patch of the major.
  # Only compiled here; `probe/3` matches it against a few bytes.
  # sobelow_skip ["DOS.Regex"]
  defp major_regex?(text) do
    with {:ok, _compiled} <- Regex.compile(text),
         {:ok, branches} <- top_branches(text) do
      major = :erlang.system_info(:otp_release) |> List.to_string()
      kinds = Enum.map(branches, &branch(&1, major))
      :always in kinds or Enum.all?(kinds, &(&1 == :never))
    else
      _ -> false
    end
  end

  # A branch only partly in the grammar (`^20` of `^20\.3`) can decide only
  # `:never`: anything it matches starts with a match of that part.
  defp branch("^" <> body = text, major) do
    case major_seq(body) do
      {:ok, ""} ->
        probe(text, major, &both/2)

      {:ok, <<next, _::binary>> = rest} when next not in [??, ?*, ?+, ?{] and rest != body ->
        prefix = binary_part(text, 0, byte_size(text) - byte_size(rest))
        probe(prefix, major, &prefix_only/2)

      _ ->
        :unknown
    end
  end

  defp branch(_text, _major), do: :unknown

  # Matched only against the OTP major and one byte, in the disposable container.
  # sobelow_skip ["DOS.Regex"]
  defp probe(text, major, verdict) do
    case Regex.compile(text) do
      {:ok, compiled} ->
        verdict.(Regex.match?(compiled, major <> "."), Regex.match?(compiled, major <> "-"))

      _ ->
        :unknown
    end
  end

  defp both(true, true), do: :always
  defp both(false, false), do: :never
  defp both(_dot, _dash), do: :unknown

  defp prefix_only(false, false), do: :never
  defp prefix_only(_dot, _dash), do: :unknown

  # Anything that could hide a `|` from this scan or change how the pattern
  # reads (`(?`, `(*`, `\Q`, `\E`, `\c`, `[:`, unbalanced parens) is `:error`.
  defp top_branches(text), do: split(text, 0, "", [])

  defp split("", 0, current, acc), do: {:ok, Enum.reverse([current | acc])}
  defp split("", _depth, _current, _acc), do: :error

  defp split(<<?\\, c, rest::binary>>, depth, current, acc) when c not in ~c"QEc",
    do: split(rest, depth, current <> <<?\\, c>>, acc)

  defp split(<<?\\, _::binary>>, _depth, _current, _acc), do: :error
  defp split("(?" <> _, _depth, _current, _acc), do: :error
  defp split("(*" <> _, _depth, _current, _acc), do: :error
  defp split("(" <> rest, depth, current, acc), do: split(rest, depth + 1, current <> "(", acc)
  defp split(")" <> _, 0, _current, _acc), do: :error
  defp split(")" <> rest, depth, current, acc), do: split(rest, depth - 1, current <> ")", acc)
  defp split("|" <> rest, 0, current, acc), do: split(rest, 0, "", [current | acc])

  defp split("[" <> rest, depth, current, acc) do
    with {:ok, class, rest} <- class_body(rest) do
      split(rest, depth, current <> "[" <> class, acc)
    end
  end

  defp split(<<c, rest::binary>>, depth, current, acc),
    do: split(rest, depth, current <> <<c>>, acc)

  # A leading `]` is literal, as in PCRE.
  defp class_body("^]" <> rest), do: class_more(rest, "^]")
  defp class_body("^" <> rest), do: class_more(rest, "^")
  defp class_body("]" <> rest), do: class_more(rest, "]")
  defp class_body(rest), do: class_more(rest, "")

  defp class_more("]" <> rest, acc), do: {:ok, acc <> "]", rest}
  defp class_more("[:" <> _, _acc), do: :error

  defp class_more(<<?\\, c, rest::binary>>, acc) when c not in ~c"QEc",
    do: class_more(rest, acc <> <<?\\, c>>)

  defp class_more(<<?\\, _::binary>>, _acc), do: :error
  defp class_more(<<c, rest::binary>>, acc), do: class_more(rest, acc <> <<c>>)
  defp class_more("", _acc), do: :error

  defp regex_text(text) when is_binary(text),
    do: if(String.valid?(text), do: {:ok, text}, else: :error)

  defp regex_text([_ | _] = chars) do
    if Enum.all?(chars, &is_integer/1), do: {:ok, List.to_string(chars)}, else: :error
  rescue
    _ -> :error
  end

  defp regex_text(_regex), do: :error

  defp major_seq(<<c, rest::binary>>) when c in ?0..?9 or c == ?R, do: quantified(rest)

  defp major_seq("[" <> rest) do
    with {:ok, rest} <- major_class(rest), do: quantified(rest)
  end

  defp major_seq("(" <> rest) do
    with {:ok, rest} <- major_group(rest), do: quantified(rest)
  end

  defp major_seq(rest), do: {:ok, rest}

  # Greedy only: a lazy or possessive suffix is left outside the grammar.
  defp quantified(<<c, rest::binary>>) when c in [??, ?*, ?+], do: major_seq(rest)

  defp quantified("{" <> rest = text) do
    case Regex.run(~r/\A[0-9]+(,[0-9]*)?\}/, rest) do
      [counted | _] ->
        major_seq(binary_part(rest, byte_size(counted), byte_size(rest) - byte_size(counted)))

      nil ->
        {:ok, text}
    end
  end

  defp quantified(rest), do: major_seq(rest)

  defp major_group(text) do
    case major_seq(text) do
      {:ok, "|" <> rest} -> major_group(rest)
      {:ok, ")" <> rest} -> {:ok, rest}
      _ -> :error
    end
  end

  defp major_class(<<d, ?-, e, rest::binary>>) when d in ?0..?9 and e in ?0..?9,
    do: major_class_more(rest)

  defp major_class(<<d, rest::binary>>) when d in ?0..?9, do: major_class_more(rest)
  defp major_class(_text), do: :error

  defp major_class_more("]" <> rest), do: {:ok, rest}
  defp major_class_more(text), do: major_class(text)

  # Unbounded recursion is safe: the parser bounds the nesting depth.
  defp any_term?(term, fun) do
    fun.(term) or Enum.any?(inner(term), &any_term?(&1, fun))
  end

  defp inner(term) when is_list(term), do: improper(term)
  defp inner(term) when is_tuple(term), do: Tuple.to_list(term)
  defp inner(term) when is_map(term), do: Enum.flat_map(term, fn {k, v} -> [k, v] end)
  defp inner(_term), do: []

  defp improper([head | tail]) when is_list(tail), do: [head | improper(tail)]
  defp improper([head | tail]), do: [head, tail]
  defp improper([]), do: []

  @doc """
  Whether the child VM trace `child` (`NccWorker.Tracer.Report`, `nil` when
  there is none) covers every beam in `ebin`: `:ok`, `{:gap, module}` for the
  one beam whose return a final `halt` may have dropped, `{:error, why}`
  (taint) or `{:unjudged, why}` (could not be judged).
  """
  @spec coverage(String.t() | nil, map() | nil) ::
          :ok | {:gap, String.t()} | {:error, String.t()} | {:unjudged, String.t()}
  def coverage(ebin, child) do
    case beams(ebin) do
      {:unjudged, _} = unjudged -> unjudged
      {:ok, beams} -> covered(beams, child, ebin)
    end
  end

  defp covered([], nil, _ebin), do: {:unjudged, "rebar3 built nothing and was not traced"}
  defp covered(_beams, nil, _ebin), do: {:error, "rebar3 compile was not traced"}

  defp covered(beams, child, ebin) do
    compiled =
      for %{"result" => "ok", "module" => m} = line <- child.compiles,
          into: %{},
          do: {m, line["beam_sha256"]}

    missing = Enum.reject(beams, &Map.has_key?(compiled, &1))

    cond do
      child.problems != [] ->
        {:error, "rebar3 trace incomplete"}

      child.sentinel? != true ->
        {:error, "rebar3 trace sentinel missing"}

      Enum.any?(child.compiles, &(&1["result"] != "ok")) ->
        {:unjudged, "rebar3 compile returned an error"}

      changed = changed_beam(beams -- missing, compiled, ebin) ->
        changed

      missing == [] ->
        :ok

      match?([_], missing) ->
        {:gap, hd(missing)}

      true ->
        {:error, "rebar3 compile of #{Enum.join(missing, ", ")} was not traced"}
    end
  end

  # A beam written over after its traced compile (by a hook or anything
  # else) taints.
  defp changed_beam(beams, compiled, ebin) do
    Enum.find_value(beams, &beam_changed(&1, compiled[&1], ebin))
  end

  defp beam_changed(module, sha, ebin) when is_binary(sha) do
    if beam_sha(ebin, module) == sha,
      do: nil,
      else: {:error, "rebar3 beam #{module} changed after its traced compile"}
  end

  defp beam_changed(module, _sha, _ebin),
    do: {:error, "rebar3 compile of #{module} recorded no beam hash"}

  @max_beam_bytes 64 * 1024 * 1024

  # `ebin` is the dependency's build ebin and `module` a beam file's name in it.
  # sobelow_skip ["Traversal.FileModule"]
  defp beam_sha(ebin, module) do
    path = Path.join(ebin, module <> ".beam")

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_beam_bytes <-
           File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
    else
      _ -> nil
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp beams(ebin) when is_binary(ebin) do
    if File.dir?(ebin) do
      {:ok,
       ebin
       |> Path.join("*.beam")
       |> Path.wildcard()
       |> Enum.map(&Path.basename(&1, ".beam"))
       |> Enum.sort()}
    else
      {:unjudged, "rebar3 ebin missing"}
    end
  end

  defp beams(_ebin), do: {:unjudged, "rebar3 ebin missing"}
end
