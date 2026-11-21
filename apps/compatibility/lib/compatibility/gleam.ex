defmodule Compatibility.Gleam do
  @moduledoc """
  What a gleam build (`NccWorker.GleamBuild`) records, shared with the
  portal and the client: the reasons it refuses with, and the compile input
  that names the gleam compiler the build was made with.

  A gleam build is the toolchain build of a Gleam package compiled the way
  Mix compiles a Gleam dependency once it has a `:gleam` manager
  (elixir-lang/elixir#14262): `gleam compile-package` per dependency, the
  dependencies first. Its beams depend on the exact gleam release, so the
  release is a compile input, `%{"kind" => "gleam", "version" => v}`, which
  a client compares with the `gleam --version` its own Mix would run. A
  client that does not know the kind reads it as a malformed entry and
  takes nothing.
  """

  @mixed "gleam closure has a non-Gleam dependency: "
  @elixir "gleam package compiles Elixir: "
  @transform "gleam FFI uses a parse transform: "
  @differs "gleam build differs between build roots: "
  @unverified "gleam dependency tree not verified: "

  @refusal_prefixes [@mixed, @elixir, @transform, @differs, @unverified]

  @version ~r/\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/

  @doc "Every prefix a gleam build's refusal starts with."
  @spec refusal_prefixes() :: [String.t()]
  def refusal_prefixes, do: @refusal_prefixes

  @doc "Whether `reason` is a gleam build's refusal."
  @spec refusal?(term()) :: boolean()
  def refusal?(reason) when is_binary(reason),
    do: Enum.any?(@refusal_prefixes, &String.starts_with?(reason, &1))

  def refusal?(_reason), do: false

  @doc "The refusal of a closure that holds a dependency gleam does not build."
  @spec mixed(String.t()) :: String.t()
  def mixed(app), do: @mixed <> app

  @doc "The refusal of a closure package with Elixir FFI, which runs Elixir's compiler, macros and all."
  @spec elixir(String.t()) :: String.t()
  def elixir(app), do: @elixir <> app

  @doc "The refusal of an Erlang FFI file that names a parse or core transform."
  @spec transform(String.t(), String.t()) :: String.t()
  def transform(app, file), do: @transform <> "#{app} (#{file})"

  @doc "The refusal of a build whose second build, in another root, made other code."
  @spec differs(String.t()) :: String.t()
  def differs(path), do: @differs <> path

  @doc "The refusal of a closure dependency whose tree could not be checked against its tarball."
  @spec unverified(String.t(), String.t()) :: String.t()
  def unverified(app, why), do: @unverified <> "#{app} (#{why})"

  @doc "The compile input of a build made with gleam `version`."
  @spec compile_input(String.t()) :: map()
  def compile_input(version), do: %{"kind" => "gleam", "version" => version}

  @doc """
  The release `gleam --version` printed (`"gleam 1.19.2"`), or `:error`
  for anything else: a version is three numbers, with an optional
  pre-release after a dash.
  """
  @spec parse_version(String.t()) :: {:ok, String.t()} | :error
  def parse_version(output) when is_binary(output) do
    with "gleam " <> version <- String.trim(output),
         true <- Regex.match?(@version, version) do
      {:ok, version}
    else
      _ -> :error
    end
  end

  def parse_version(_output), do: :error
end
