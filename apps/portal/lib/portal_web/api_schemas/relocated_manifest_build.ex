defmodule PortalWeb.ApiSchemas.RelocatedManifestBuild do
  @moduledoc "One build under a manifest version's `relocated` object."
  require OpenApiSpex
  alias OpenApiSpex.Schema
  alias PortalWeb.ApiSchemas.{BuildInfo, FileEntry, Relocation}

  OpenApiSpex.schema(
    %{
      title: "RelocatedManifestBuild",
      description:
        "A `ManifestBuild` whose beams `relocation` names are rewritten at install; their " <>
          "`sha256` is the served bytes'.",
      type: :object,
      properties: %{
        target: %Schema{type: :string},
        ebin: %Schema{type: :array, items: FileEntry},
        priv: %Schema{type: :array, items: FileEntry},
        relocation: Relocation,
        build: BuildInfo
      },
      required: [:target, :ebin, :priv, :relocation, :build],
      additionalProperties: false
    },
    struct?: false
  )
end
