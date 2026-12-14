defmodule NccWorker.LockPolicy do
  @moduledoc """
  Validates that all dependencies are from Hex (no git/path deps).

  This enforces the mandatory Hex-only policy for reproducible builds.
  """

  @doc """
  Validates the mix.lock file to ensure all dependencies are from Hex.

  Returns :ok if all dependencies are Hex dependencies.
  Returns {:error, :policy_violation} if any git/path deps are found.
  """
  @spec validate(String.t()) :: :ok | {:error, :policy_violation}
  # Reads the generated project mix.lock inside the disposable worker, not on the portal host.
  # sobelow_skip ["Traversal.FileModule"]
  def validate(project_dir) do
    lock_file = Path.join(project_dir, "mix.lock")

    case File.read(lock_file) do
      {:ok, content} ->
        case eval_lock(content) do
          {lock, _} when is_map(lock) ->
            check_dependencies(lock)

          _ ->
            {:error, :policy_violation}
        end

      {:error, _} ->
        :ok
    end
  end

  # Mix's quoted lock keys each print a "quotes are not required" warning, noise in the
  # stored build log, so `with_diagnostics/1` collects them.
  # Evaluates the lock inside the disposable container, after deps.get already ran
  # package code. Never call this on the portal host: the container is the boundary.
  # sobelow_skip ["RCE.CodeModule"]
  defp eval_lock(content) do
    {result, _diagnostics} = Code.with_diagnostics(fn -> Code.eval_string(content) end)
    result
  end

  @spec check_dependencies(map()) :: :ok | {:error, :policy_violation}
  defp check_dependencies(lock) do
    violations =
      lock
      |> Enum.filter(fn {_name, dep} -> !hex_dep?(dep) end)
      |> Enum.map(fn {name, _} -> name end)

    if Enum.empty?(violations) do
      :ok
    else
      IO.puts(:stderr, "Policy violation: Non-Hex dependencies detected: #{inspect(violations)}")
      {:error, :policy_violation}
    end
  end

  @spec hex_dep?(tuple()) :: boolean()
  defp hex_dep?({:hex, _, _, _, _, _, _, _}), do: true
  defp hex_dep?(_), do: false
end
