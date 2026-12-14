defmodule NccWorker.Portability.CompileInputs do
  @moduledoc """
  The build's `compile_inputs`: every environment variable and other
  compile-time input the package's closure read, recorded instead of refused.
  Shape: `Compatibility.CompileInputs`. Called by `NccWorker.Portability`.

  ## env items

    * A read is `set_by: "build"` when an earlier closure write set the value it
      returned: in the Mix VM, the latest write of that name; in a child VM,
      whose clock does not compare, any Mix-VM write of that value. Writes in
      the project's own `mix.exs` or outside every window do not count.
      `inputs` is `"recorded"` when every env read before the write (in its
      file, or in its VM when it has no file) is recorded and no `native_build`
      activity preceded it in that window, else `"unknown"`.
    * Any other read is `set_by: "host"`, or `"nerves"` for a firmware build
      when the value holds a `roots:` path (`NERVES_TOOLCHAIN`,
      `NERVES_SYSTEM`), cut there so a client compares at its own paths.
    * A `mix.exs` read R4 marked `slice_allowed` is no input, unless that file
      also writes the environment.
    * The value is `"unrecordable"` (matches nothing) when not captured, under a
      private-looking name (`NCC_*`, TOKEN, SECRET, PASSW, API_KEY, PRIVATE,
      CREDENTIAL, `_PASS`, `_PWD`, `_KEY`, `_AUTH`, `_PROXY`, `AUTH`), or a URL
      with userinfo. The builder holds no secret; this keeps public manifests
      that way. An unset variable is recorded whatever its name: it reveals
      nothing, and a client without it matches.
    * Reading the whole environment, more than 128 variables, or an invalid
      name (`Compatibility.CompileInputs.name?/1`) is `env_all`.

  ## other items

    * `endian`, `os_type`, `system_info` (keys a native tool picked its archive
      by) and `mix_target` carry the traced compile's own value; without a
      known one they are `config_unrecorded`, never nothing. `os_type` drops
      `name` only when every read provably reaches the family alone.
    * `probe`: one item per question the builder answered "absent", or that is
      declared-absent, with `definers` for a module. A firmware target gets
      them only when its trace records `probe_inputs:`.

  ## caps

  Per-kind caps fit the shared 320-item cap: 128 `env`, 96 `config_order`, 64
  `probe`, 32 of every other kind. Over its cap, or not carriable by the shared
  shape, a kind records `env_all` or `config_unrecorded` instead, so the list
  never outgrows the cap and the build is never dropped for it.
  """

  alias Compatibility.{CompileInputs, RecordedValue}

  @max_env_items 128
  @max_other_items 32
  @env_all %{"kind" => "env_all"}
  @unrecorded %{"kind" => "config_unrecorded"}
  @private ~r/\ANCC_|TOKEN|SECRET|PASSW|API_KEY|PRIVATE|CREDENTIAL|_PASS\z|_PWD\z|_KEY(\z|_)|(\A|_)AUTH\z|_PROXY\z/i
  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @userinfo_url ~r{[a-z][a-z0-9+.-]*://[^/?#@\s]*@}i

  @spec build([{term(), term()}], [map()], term(), term(), keyword()) :: [map()]
  def build(decided, config_inputs, endian \\ nil, os_type \\ nil, opts \\ []) do
    reads = for {_owner, {:observe, "env_reads", item}} <- decided, do: item

    writes =
      for {owner, {:observe, "env_writes", item}} <- decided,
          is_binary(owner),
          do: Map.put(item, "owner", owner)

    native = for {owner, {:observe, "native_build", item}} <- decided, do: {owner, item}
    roots = roots(Keyword.get(opts, :roots, []))

    {all, named} = Enum.split_with(reads, &(&1["all"] == true))
    writer_files = MapSet.new(writes, &file_key/1)

    {named_ok, named_bad} =
      named
      |> Enum.filter(&(&1["slice_allowed"] != true or MapSet.member?(writer_files, file_key(&1))))
      |> Enum.split_with(&CompileInputs.name?(&1["name"]))

    env =
      named_ok
      |> Enum.map(&item(&1, writes, named, native, roots))
      |> Enum.uniq()
      |> Enum.sort_by(&{&1["name"], &1["set_by"], &1["value"], &1["inputs"]})

    {env, all?} =
      if length(env) > @max_env_items,
        do: {[], true},
        else: {env, all != [] or named_bad != []}

    env ++
      cap_config(
        if(all?, do: [@env_all], else: []) ++
          endian_inputs(decided, endian) ++
          os_type_inputs(decided, os_type) ++
          system_info_inputs(decided, Keyword.get(opts, :system_info, %{})) ++
          target_inputs(decided, Keyword.get(opts, :target)) ++ config_inputs
      ) ++
      target_probe_inputs(
        decided,
        Keyword.get(opts, :target),
        Keyword.get(opts, :probe_inputs) == true
      )
  end

  # A device misses every probe, so a firmware target gets probe items only when
  # its trace records them (`probe_inputs:`); the host client decides those.
  defp target_probe_inputs(decided, target, _probe?) when target in [nil, "host"],
    do: probe_inputs(decided)

  defp target_probe_inputs(decided, _target, true),
    do:
      decided
      |> Enum.filter(&match?({_owner, {:observe, "probe_inputs", _}}, &1))
      |> probe_inputs()

  defp target_probe_inputs(_decided, _target, _probe?), do: []

  # The portal adds the module index's definers at ingest.
  defp probe_inputs(decided) do
    probes =
      for {_owner, {:observe, kind, item}} <- decided,
          kind in ["probe_inputs", "declared_absent"],
          do: probe_item(kind, item)

    probes =
      probes
      |> Enum.group_by(&{&1["of"], &1["name"]})
      |> Enum.map(fn {_question, [first | _] = same} -> merge_definers(first, same) end)
      |> Enum.sort_by(&{&1["of"], &1["name"]})

    cond do
      probes == [] -> []
      length(probes) > CompileInputs.max_probe_items() -> [@unrecorded]
      match?({:ok, _}, CompileInputs.validate(probes)) -> probes
      true -> [@unrecorded]
    end
  end

  # A package declared only for other envs or targets rides as `declared`, as
  # an optional one does.
  defp probe_item("probe_inputs", %{"of" => "module"} = item) do
    probe = module_probe(item["name"], List.wrap(item["definers"]))

    case List.wrap(item["declared_of"]) do
      [] -> probe
      packages -> Map.put(probe, "declared", packages)
    end
  end

  defp probe_item("probe_inputs", item),
    do: %{"kind" => "probe", "of" => item["of"], "name" => item["name"], "answer" => "absent"}

  defp probe_item("declared_absent", item) do
    probe =
      module_probe(
        item["module"],
        List.wrap(item["declared"]) ++ List.wrap(item["declared_apps"])
      )

    # Packages that pass the review gate; their presence decides the item.
    case List.wrap(item["optional_of"]) do
      [] -> probe
      packages -> Map.put(probe, "declared", packages)
    end
  end

  defp module_probe(name, definers),
    do: %{
      "kind" => "probe",
      "of" => "module",
      "name" => name,
      "answer" => "absent",
      "definers" => definers
    }

  # A module's gated packages are a fact about the module, not about who
  # asked: the merged item keeps every one any of the questions carried.
  defp merge_definers(%{"of" => "module"} = first, same) do
    definers = same |> Enum.flat_map(& &1["definers"]) |> Enum.uniq() |> Enum.sort()
    declared = same |> Enum.flat_map(&List.wrap(&1["declared"])) |> Enum.uniq() |> Enum.sort()
    merged = first |> Map.delete("declared") |> Map.put("definers", definers)
    if declared == [], do: merged, else: Map.put(merged, "declared", declared)
  end

  defp merge_definers(first, _same), do: first

  defp target_inputs(decided, target) do
    cond do
      not Enum.any?(decided, &match?({_owner, {:observe, "target_reads", _}}, &1)) -> []
      CompileInputs.name?(target) -> [%{"kind" => "mix_target", "value" => target}]
      true -> [@unrecorded]
    end
  end

  defp roots(roots) when is_list(roots) do
    for {name, path} <- roots,
        name in CompileInputs.nerves_roots(),
        is_binary(path) and path != "",
        do: {name, path}
  end

  defp roots(_roots), do: []

  defp endian_inputs(decided, endian) do
    cond do
      not Enum.any?(decided, &match?({_owner, {:observe, "endian_reads", _}}, &1)) -> []
      endian in ["little", "big"] -> [%{"kind" => "endian", "value" => endian}]
      true -> [@unrecorded]
    end
  end

  defp system_info_inputs(decided, system_info) do
    read = for {_owner, {:observe, "native_build", %{"selection" => key}}} <- decided, do: key

    for key <- CompileInputs.system_info_keys(), key in read do
      value = system_info[key]

      if CompileInputs.system_info_value?(value),
        do: %{"kind" => "system_info", "key" => key, "value" => value},
        else: @unrecorded
    end
  end

  # A read whose scope is missing or unknown reaches the whole tuple.
  defp os_type_inputs(decided, os_type) do
    case for({_owner, {:observe, "os_type_reads", read}} <- decided, do: read["scope"]) do
      [] -> []
      scopes -> [os_type_item(os_type, scopes)]
    end
  end

  defp os_type_item([family, name], scopes) do
    if family in CompileInputs.os_families() and CompileInputs.os_name?(name),
      do: os_type_item(family, name, scopes),
      else: @unrecorded
  end

  defp os_type_item(_os_type, _scopes), do: @unrecorded

  defp os_type_item(family, name, scopes) do
    if "family" in scopes and Enum.all?(scopes, &(&1 in ["family", "covered"])),
      do: %{"kind" => "os_type", "family" => family},
      else: %{"kind" => "os_type", "family" => family, "name" => name}
  end

  defp cap_config(inputs) do
    inputs = inputs |> Enum.map(&carriable/1) |> Enum.uniq()
    {orders, others} = Enum.split_with(inputs, &(&1["kind"] == "config_order"))

    {orders, others} =
      if length(orders) > CompileInputs.max_config_order_items(),
        do: {[], Enum.uniq(others ++ [@unrecorded])},
        else: {orders, others}

    others =
      if length(others) > @max_other_items,
        do: Enum.uniq(Enum.filter(others, &(&1 == @env_all)) ++ [@unrecorded]),
        else: others

    others ++ orders
  end

  # One input the shared shape rejects would make the portal reject the whole list.
  defp carriable(%{"kind" => kind} = input)
       when kind in ["config_order", "platform_define", "config_all"] do
    case CompileInputs.validate([input]) do
      {:ok, _} -> input
      :error -> @unrecorded
    end
  end

  defp carriable(input), do: input

  defp item(read, writes, reads, native, roots) do
    base = %{"kind" => "env", "name" => read["name"], "value" => value_of(read)}

    case writer(read, writes) do
      nil ->
        host(base, roots)

      write ->
        Map.merge(base, %{"set_by" => "build", "inputs" => inputs_of(write, reads, native)})
    end
  end

  defp host(base, []), do: Map.put(base, "set_by", "host")

  defp host(%{"value" => value} = base, roots) do
    with {:ok, {:ok, string}} when is_binary(string) <- decode(value),
         segments = CompileInputs.split(string, roots),
         true <- Enum.any?(segments, &is_map/1),
         item = %{base | "value" => segments} |> Map.put("set_by", "nerves"),
         {:ok, [_]} <- CompileInputs.validate([item]) do
      item
    else
      _ -> Map.put(base, "set_by", "host")
    end
  end

  # An unset variable reveals nothing, whatever its name.
  defp value_of(%{"name" => name, "returned" => @unset}) when is_binary(name), do: @unset

  defp value_of(%{"name" => name, "returned" => returned})
       when is_binary(name) and is_binary(returned) do
    if Regex.match?(@private, name) or not RecordedValue.acceptable?(returned) or
         userinfo?(returned),
       do: CompileInputs.unrecordable(),
       else: returned
  end

  defp value_of(_read), do: CompileInputs.unrecordable()

  # Matched on the raw ETF bytes: no untrusted term is decoded.
  defp userinfo?(returned) do
    case Base.url_decode64(returned, padding: false) do
      {:ok, bytes} -> Regex.match?(@userinfo_url, bytes)
      :error -> true
    end
  end

  defp writer(%{"vm" => "main"} = read, writes) do
    writes
    |> Enum.filter(&(&1["vm"] == "main" and &1["name"] == read["name"] and before?(&1, read)))
    |> Enum.max_by(& &1["ts"], fn -> nil end)
    |> same_value(read["returned"])
  end

  defp writer(read, writes) do
    writes
    |> Enum.filter(
      &(&1["vm"] == "main" and &1["name"] == read["name"] and same_value(&1, read["returned"]))
    )
    |> Enum.max_by(& &1["ts"], fn -> nil end)
  end

  # Reads `{:ok, binary}` from the ETF bytes alone: no untrusted term is decoded.
  defp decode(value) do
    with {:ok, bin} <- Base.url_decode64(value, padding: false),
         <<131, 104, 2, rest::binary>> <- bin,
         {:ok, <<109, size::32, string::binary-size(size)>>} <- ok_atom(rest) do
      {:ok, {:ok, string}}
    else
      _ -> :error
    end
  end

  defp ok_atom(<<119, 2, "ok", rest::binary>>), do: {:ok, rest}
  defp ok_atom(<<115, 2, "ok", rest::binary>>), do: {:ok, rest}
  defp ok_atom(<<118, 2::16, "ok", rest::binary>>), do: {:ok, rest}
  defp ok_atom(<<100, 2::16, "ok", rest::binary>>), do: {:ok, rest}
  defp ok_atom(_bin), do: :error

  # Two missing or unrecordable captures say nothing about each other.
  defp same_value(%{"value" => returned} = write, returned) when is_binary(returned) do
    if RecordedValue.acceptable?(returned), do: write
  end

  defp same_value(_write, _returned), do: nil

  defp inputs_of(write, reads, native) do
    earlier =
      if is_binary(write["file"]),
        do: Enum.filter(reads, &(file_key(&1) == file_key(write) and before?(&1, write))),
        else: Enum.filter(reads, &(&1["vm"] == write["vm"] and before?(&1, write)))

    if Enum.all?(earlier, &recorded?/1) and not native_before?(write, native),
      do: "recorded",
      else: "unknown"
  end

  # Native build activity records no input, so a later write's inputs are unknown.
  defp native_before?(write, native) do
    Enum.any?(native, fn {owner, item} ->
      owner == write["owner"] and item["vm"] == write["vm"] and before?(item, write)
    end)
  end

  defp recorded?(read),
    do: CompileInputs.name?(read["name"]) and value_of(read) != CompileInputs.unrecordable()

  defp before?(%{"ts" => a}, %{"ts" => b}) when is_integer(a) and is_integer(b), do: a < b
  defp before?(_a, _b), do: false

  defp file_key(item), do: {item["vm"], item["file"]}
end
