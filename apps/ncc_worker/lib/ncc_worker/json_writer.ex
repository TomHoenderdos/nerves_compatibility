defmodule NccWorker.JsonWriter do
  @moduledoc """
  Writes `result.json` atomically (temp file, then rename), so a partial result is
  never visible.
  """

  @doc """
  Writes the result to result.json in the output directory.

  Uses atomic write to ensure the file is only visible when complete.

  ## Parameters
    - output_dir: Directory to write result.json to
    - result: Result map from Worker.run/1

  ## Returns
    - :ok - File written successfully
    - {:error, reason} - Write failed
  """
  @spec write_result(String.t(), map()) :: :ok | {:error, term()}
  # output_dir is the container's output mount; the file names are fixed.
  # sobelow_skip ["Traversal.FileModule"]
  def write_result(output_dir, result) do
    result_file = Path.join(output_dir, "result.json")
    temp_file = "#{result_file}.tmp"

    json_content =
      result
      |> convert_result_for_json()
      |> JSON.encode_to_iodata!()

    case File.write(temp_file, json_content) do
      :ok ->
        case File.rename(temp_file, result_file) do
          :ok -> :ok
          {:error, reason} -> {:error, {:rename_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:write_failed, reason}}
    end
  end

  @spec convert_result_for_json(map()) :: map()
  defp convert_result_for_json(result) do
    json = %{
      run_id: result.run_id,
      package: Map.get(result, :package),
      image: result.image,
      toolchain: result.toolchain,
      systems:
        result.systems
        |> Enum.map(fn {system_name, system_result} ->
          {system_name, convert_system_result(system_result)}
        end)
        |> Map.new(),
      finished_at: result.finished_at,
      argus: Map.get(result, :argus),
      scope: Map.get(result, :scope, "full")
    }

    # Optional keys are absent rather than null when the run has none; the module that
    # sets each one says when (see `apps/ncc_worker/README.md`).
    json =
      [
        :deps_lock,
        :package_checksum,
        :declared,
        :optional_deps,
        :toolchain_build,
        :deterministic_build,
        :host_native_build,
        :requested_toolchain,
        :nerves_cache,
        :hex_cache,
        :warm,
        :system_abi,
        :egress_probe,
        :process_sweep,
        :requested_optional_deps,
        :firmware_world,
        :host_portability,
        :resources,
        :pins
      ]
      |> Enum.reduce(json, &put_present(&2, &1, Map.get(result, &1)))

    # Absent when there are none, as with the cache off.
    candidates =
      result.systems
      |> Enum.flat_map(fn {_name, sys} -> Map.get(sys, :cache_candidates, []) end)
      |> Enum.uniq_by(& &1["key"])

    case candidates do
      [] -> json
      list -> Map.put(json, :cache, %{candidates: list})
    end
  end

  defp put_present(json, _key, nil), do: json
  defp put_present(json, key, value), do: Map.put(json, key, value)

  # Optional per-system keys are absent rather than null when the module that sets each
  # one did not touch the system.
  @spec convert_system_result(map()) :: map()
  defp convert_system_result(system_result) do
    [
      :deps_lock,
      :optional_deps,
      :published_variants,
      :build_root,
      :deterministic_build,
      :compile_env_rule,
      :compile_inputs,
      :toolchain,
      :otp_full,
      :system_libs,
      :rebar3_plugins,
      :firmware_judge
    ]
    |> Enum.reduce(base_system_result(system_result), fn key, json ->
      put_present(json, key, Map.get(system_result, key))
    end)
  end

  defp base_system_result(system_result) do
    %{
      status: Compatibility.Types.status_to_string(system_result.status),
      duration_sec: system_result.duration_sec,
      phase_timings: Map.get(system_result, :phase_timings),
      firmware_size_bytes: system_result.firmware_size_bytes,
      log_tail: system_result.log_tail,
      system_version: Map.get(system_result, :system_version),
      compile_env: Map.get(system_result, :compile_env),
      beam_scan: Map.get(system_result, :beam_scan),
      dependency_scans: Map.get(system_result, :dependency_scans),
      error: system_result.error
    }
  end
end
