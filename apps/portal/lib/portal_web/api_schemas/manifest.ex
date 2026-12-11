defmodule PortalWeb.ApiSchemas.Manifest do
  @moduledoc "Precompiled manifest."
  require OpenApiSpex
  alias OpenApiSpex.Schema
  alias PortalWeb.ApiSchemas.ManifestBuild

  # Format 2's lists of one kind of build: `builds` and, only when they hold
  # a build, `builds_with_inputs` and `builds_closure`.
  @lists %{
    builds: %Schema{type: :array, items: ManifestBuild},
    builds_with_inputs: %Schema{type: :array, items: ManifestBuild},
    builds_closure: %Schema{type: :array, items: ManifestBuild}
  }

  @object %Schema{
    type: :object,
    description: "Format 2 only: the same lists for one kind of build.",
    properties: @lists,
    required: [:builds],
    additionalProperties: false
  }

  OpenApiSpex.schema(
    %{
      title: "Manifest",
      description:
        "Format 3: one list of builds per version, every kind together; each entry's " <>
          "kind comes from its own fields (`ManifestBuild`). Format 2, which the portal " <>
          "serves until client 1.0 is published, has the same entries without " <>
          "`closure_only`, in a list per kind (PRECOMPILED_API.md, \"Manifest\"). A " <>
          "client refuses a document whose `format` it does not read, or none, rather " <>
          "than guess.",
      type: :object,
      properties: %{
        format: %Schema{type: :integer, enum: [2, 3]},
        versions: %Schema{
          type: :object,
          description: "Keyed by package version.",
          additionalProperties: %Schema{
            type: :object,
            properties:
              Map.merge(@lists, %{
                builds: %Schema{
                  type: :array,
                  items: ManifestBuild,
                  description:
                    "Format 3: every build of the version, possibly none. A client " <>
                      "judges them by kind in turn (regular, host-native, foreign, " <>
                      "relocated), a later kind only when every earlier one missed. " <>
                      "Format 2: the regular builds with no input to check."
                },
                builds_host_native: %Schema{
                  type: :array,
                  items: ManifestBuild,
                  description: "Format 2 only: the host-native builds."
                },
                foreign_priv: @object,
                relocated: @object,
                deterministic: %Schema{
                  type: :object,
                  description:
                    "Format 2 only: the deterministic siblings, in the same lists and " <>
                      "`foreign_priv` object.",
                  properties: Map.put(@lists, :foreign_priv, @object),
                  required: [:builds],
                  additionalProperties: false
                }
              }),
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
