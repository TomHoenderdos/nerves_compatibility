defmodule PortalWeb.ApiSchemas.Manifest do
  @moduledoc "Precompiled manifest."
  require OpenApiSpex
  alias OpenApiSpex.Schema
  alias PortalWeb.ApiSchemas.ManifestBuild

  OpenApiSpex.schema(
    %{
      title: "Manifest",
      description:
        "One list of builds per version, every kind together; each entry's kind comes " <>
          "from its own fields (`ManifestBuild`). `format` is always `3`; a client " <>
          "refuses a document with any other `format`, or none, rather than guess. " <>
          "Until client 1.0 is published the portal serves format 2 instead " <>
          "(PRECOMPILED_API.md, \"Manifest\").",
      type: :object,
      properties: %{
        format: %Schema{type: :integer, enum: [3]},
        versions: %Schema{
          type: :object,
          description: "Keyed by package version.",
          additionalProperties: %Schema{
            type: :object,
            properties: %{
              builds: %Schema{
                type: :array,
                items: ManifestBuild,
                description:
                  "Every build of the version, possibly none. A client judges them by " <>
                    "kind in turn (regular, host-native, foreign, relocated), a later " <>
                    "kind only when every earlier one missed."
              }
            },
            required: [:builds],
            additionalProperties: false
          }
        },
        updated_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "When the newest build listed finished."
        }
      },
      required: [:format, :versions, :updated_at],
      additionalProperties: false
    },
    struct?: false
  )
end
