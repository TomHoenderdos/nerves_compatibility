defmodule Portal.Settings do
  @moduledoc """
  Runtime settings an admin edits from `/admin`. See `Portal.Settings.Setting`.
  """

  use Ash.Domain

  require Ash.Query

  alias Portal.Settings.Setting

  @key "global"

  @defaults %{
    key: @key,
    argus_enabled: true,
    argus_analyses: [:default, :exposure],
    argus_scope: :firmware,
    argus_min_severity: :warning,
    argus_timeout_seconds: 300,
    remote_mode: :auto,
    remote_backlog_threshold: 10,
    remote_auto_on: false,
    world_variants_enabled: false,
    firmware_world_enabled: false,
    host_native_enabled: false,
    deterministic_builds_enabled: false,
    foreign_priv_enabled: false,
    relocated_enabled: false,
    relocate_builds_enabled: false,
    rebuild_per_sweep: 0
  }

  resources do
    resource(Setting)
  end

  @doc "The stored settings, or the defaults when none have been saved."
  @spec get() :: Setting.t()
  def get do
    Setting
    |> Ash.Query.filter(key == ^@key)
    |> Ash.read_one!(domain: __MODULE__)
    |> case do
      nil -> struct(Setting, @defaults)
      setting -> setting
    end
  end

  @doc """
  Saves `params` over the current settings. Unspecified fields keep their
  current value, so a partial update never resets the rest to defaults.
  """
  @spec save(map()) :: {:ok, Setting.t()} | {:error, term()}
  def save(params) do
    current = get() |> Map.take(Map.keys(@defaults))

    Setting
    |> Ash.Changeset.for_create(:upsert, Map.merge(current, Map.put(params, :key, @key)))
    |> Ash.create(domain: __MODULE__)
  end

  @doc """
  Writes only `remote_auto_on`, leaving every other column as stored, so it
  is safe to call from the enqueue path alongside an admin `save/1`. With no
  row yet it first stores the defaults.
  """
  @spec set_remote_auto_on(boolean()) :: {:ok, Setting.t()} | {:error, term()}
  def set_remote_auto_on(value) when is_boolean(value) do
    with {:ok, setting} <- stored() do
      setting
      |> Ash.Changeset.for_update(:set_remote_auto_on, %{remote_auto_on: value})
      |> Ash.update(domain: __MODULE__)
    end
  end

  defp stored do
    case Setting |> Ash.Query.filter(key == ^@key) |> Ash.read_one(domain: __MODULE__) do
      {:ok, nil} -> save(%{})
      other -> other
    end
  end

  @doc """
  The `firmware_world` key of a firmware build's `NCC_INPUT`
  (`NccWorker.WorldTargets`): the `nerves` world's name and members, or nil
  while `firmware_world_enabled` is off.
  """
  @spec worker_firmware_world(Setting.t()) :: map() | nil
  def worker_firmware_world(%Setting{firmware_world_enabled: true}) do
    {:ok, members} = Compatibility.Worlds.firmware_members("nerves")
    %{"name" => "nerves", "members" => members}
  end

  def worker_firmware_world(%Setting{}), do: nil

  @doc "The `argus` key of the worker's `NCC_INPUT`, or nil when argus is off."
  @spec worker_argus(Setting.t()) :: map() | nil
  def worker_argus(%Setting{argus_enabled: false}), do: nil

  def worker_argus(%Setting{} = setting) do
    %{
      "analyses" => Enum.map(setting.argus_analyses, &Atom.to_string/1),
      "scope" => Atom.to_string(setting.argus_scope),
      "timeout_seconds" => setting.argus_timeout_seconds
    }
  end
end
