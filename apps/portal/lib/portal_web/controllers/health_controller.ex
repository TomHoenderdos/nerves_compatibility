defmodule PortalWeb.HealthController do
  @moduledoc """
  `GET /health`: which build and colour answers, and whether it holds the
  builder port. `ops/blue-green.sh` switches only when `sha` is the commit it
  built. No database call, so a slow database cannot fail a switch.

  `sha` is read at runtime from the release's `BUILD_SHA` file and cached in
  `:persistent_term`. Not compiled in: the host reuses `_build`, and a
  compile-time value makes `mix release --overwrite` refuse to start.
  """
  use PortalWeb, :controller

  @persistent_term_key {__MODULE__, :build_sha}

  def show(conn, _params) do
    json(conn, %{
      sha: cached_build_sha(),
      color: color(node()),
      builder_endpoint: builder_endpoint(PortalWeb.BuilderEndpoint.Starter.status())
    })
  end

  @doc "The blue/green colour of a node named `portal_<color>@host`, else nil."
  @spec color(node()) :: String.t() | nil
  def color(node) do
    case Regex.run(~r/\Aportal_(blue|green)@/, Atom.to_string(node)) do
      [_, color] -> color
      _ -> nil
    end
  end

  @doc false
  @spec build_sha(Path.t()) :: String.t() | nil
  # root_dir is the release's own root, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  def build_sha(root_dir) do
    case File.read(Path.join(root_dir, "BUILD_SHA")) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> nil
          sha -> sha
        end

      {:error, _} ->
        nil
    end
  end

  defp cached_build_sha do
    case :persistent_term.get(@persistent_term_key, :unset) do
      :unset ->
        sha = build_sha(to_string(:code.root_dir()))
        :persistent_term.put(@persistent_term_key, sha)
        sha

      sha ->
        sha
    end
  end

  defp builder_endpoint(:bound), do: "bound"
  defp builder_endpoint(:off), do: "off"
  defp builder_endpoint({:waiting, _since}), do: "waiting"
end
