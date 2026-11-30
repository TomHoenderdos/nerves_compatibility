defmodule NccWorker.AppFile do
  @moduledoc """
  Parses Erlang .app files to extract runtime application dependencies.
  """

  @doc """
  Reads a .app file and extracts the list of runtime application dependencies.

  ## Parameters
    - app_file_path: Path to the .app file

  ## Returns
    - {:ok, applications} - List of application atoms that are runtime dependencies
    - {:error, reason} - Failed to read or parse the .app file
  """
  @spec read_applications(String.t()) :: {:ok, [atom()]} | {:error, term()}
  # Read-only inspection of a release .app file in the isolated build container.
  # sobelow_skip ["Traversal.FileModule"]
  def read_applications(app_file_path) do
    with {:ok, content} <- File.read(app_file_path),
         {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(content)),
         {:ok, term} <- :erl_parse.parse_term(tokens) do
      extract_applications(term)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The `applications` and `included_applications` a `.app` file lists, as
  strings, or `:error` when it cannot be read or does not hold exactly one
  application.
  """
  @spec read_listed_applications(String.t()) :: {:ok, [String.t()]} | :error
  # A `.app` this run's compile wrote, read in its disposable container:
  # its atoms can only fail the package's own run.
  # sobelow_skip ["DOS.Consult"]
  def read_listed_applications(app_path) do
    case :file.consult(String.to_charlist(app_path)) do
      {:ok, [{:application, _app, props}]} when is_list(props) ->
        listed = listed(props, :applications) ++ listed(props, :included_applications)
        {:ok, for(a <- listed, is_atom(a), do: Atom.to_string(a))}

      _ ->
        :error
    end
  end

  defp listed(props, key) do
    case List.keyfind(props, key, 0) do
      {^key, apps} when is_list(apps) -> apps
      _ -> []
    end
  end

  @doc """
  Finds the .app file in a release, falling back to a host-only compile.

  ## Parameters
    - project_dir: Root directory of the Mix project
    - package_name: Name of the package to find

  ## Returns
    - {:ok, path} - Path to the .app file
    - {:error, reason} - Failed to find the .app file
  """
  @spec find_app_file(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def find_app_file(project_dir, package_name) do
    # Look for the .app file in the release directory
    # Pattern: _build/*/rel/*/lib/#{package_name}-*/ebin/#{package_name}.app
    build_dir = Path.join(project_dir, "_build")

    case File.ls(build_dir) do
      {:ok, targets} ->
        case find_app_in_targets(build_dir, targets, package_name) do
          {:ok, path} -> {:ok, path}
          {:error, _} -> find_host_app(build_dir, package_name)
        end

      {:error, reason} ->
        {:error, {:build_dir_error, reason}}
    end
  end

  defp find_host_app(build_dir, package_name) do
    path = Path.join([build_dir, "host", "lib", package_name, "ebin", "#{package_name}.app"])
    if File.regular?(path), do: {:ok, path}, else: {:error, :not_found}
  end

  defp find_app_in_targets(build_dir, targets, package_name) do
    # Try each target directory
    Enum.reduce_while(targets, {:error, :not_found}, fn target, _acc ->
      rel_dir = Path.join([build_dir, target, "rel"])

      with {:ok, apps} <- File.ls(rel_dir),
           {:ok, path} <- find_app_in_releases(rel_dir, apps, package_name) do
        {:halt, {:ok, path}}
      else
        {:error, _} -> {:cont, {:error, :not_found}}
      end
    end)
  end

  defp find_app_in_releases(rel_dir, apps, package_name) do
    Enum.reduce_while(apps, {:error, :not_found}, fn app, _acc ->
      lib_dir = Path.join([rel_dir, app, "lib"])

      with {:ok, packages} <- File.ls(lib_dir),
           package_dir when is_binary(package_dir) <-
             Enum.find(packages, &String.starts_with?(&1, "#{package_name}-")),
           app_file = Path.join([lib_dir, package_dir, "ebin", "#{package_name}.app"]),
           true <- File.exists?(app_file) do
        {:halt, {:ok, app_file}}
      else
        _ -> {:cont, {:error, :not_found}}
      end
    end)
  end

  # Extract applications list from parsed Erlang term
  # Expected format: {:application, app_name, properties}
  # where properties is a keyword list containing {:applications, [app_list]}
  defp extract_applications({:application, _app_name, properties}) when is_list(properties) do
    case List.keyfind(properties, :applications, 0) do
      {:applications, apps} when is_list(apps) ->
        {:ok, apps}

      _ ->
        {:ok, []}
    end
  end

  defp extract_applications(_), do: {:error, :invalid_app_file_format}

  @doc """
  The `compile_env` triples of an `.app` file as JSON-safe maps. Values are
  arbitrary terms, so each is the deterministic external term format of
  `{:ok, value}` or `:error`, base64url. `[]` when the key is absent, `nil`
  when the file is missing or does not parse, and `nil` too (Task I) when
  any entry's encoded value is not plain, small ETF
  (`Compatibility.RecordedValue.acceptable?/1`): the compiled code set a
  term at compile time that a client could never safely decode, so the
  build gets no `compile_env` at all, the same as an unreadable `.app`.
  """
  @spec read_compile_env(Path.t()) ::
          [%{app: String.t(), path: [String.t()], value: String.t()}] | nil
  # A `.app` this run's compile wrote, read in its disposable container:
  # its atoms can only fail the package's own run.
  # sobelow_skip ["DOS.Consult"]
  def read_compile_env(app_path) do
    case :file.consult(String.to_charlist(app_path)) do
      {:ok, [{:application, _app, props}]} ->
        props
        |> Keyword.get(:compile_env, [])
        |> Enum.reduce_while([], &compile_env_item/2)
        |> case do
          :unrecordable -> nil
          items -> Enum.reverse(items)
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp compile_env_item({app, path, value}, acc) do
    encoded =
      value
      |> :erlang.term_to_binary([:deterministic])
      |> Base.url_encode64(padding: false)

    if Compatibility.RecordedValue.acceptable?(encoded) do
      item = %{
        app: Atom.to_string(app),
        path: Enum.map(List.wrap(path), &to_string/1),
        value: encoded
      }

      {:cont, [item | acc]}
    else
      {:halt, :unrecordable}
    end
  end

  @doc "The release copy of `package`'s `.app` under a firmware build path."
  @spec find_app_in_build(Path.t(), String.t()) :: Path.t() | nil
  def find_app_in_build(build_path, package) do
    [build_path, "rel", "*", "lib", "#{package}-*", "ebin", "#{package}.app"]
    |> Path.join()
    |> Path.wildcard()
    |> List.first()
  end
end
