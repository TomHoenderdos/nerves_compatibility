defmodule PortalWeb.ApiSchemas.ManifestBuild do
  @moduledoc "One build in a manifest version's `builds` list."
  require OpenApiSpex
  alias OpenApiSpex.Schema
  alias PortalWeb.ApiSchemas.{BuildInfo, FileEntry, ForeignFileEntry, Relocation}

  OpenApiSpex.schema(
    %{
      title: "ManifestBuild",
      description:
        "One build. Its kind comes from its own fields: `target: \"host_native\"` is " <>
          "host-native; a non-empty `foreign_priv` or a `build.foreign_priv_target` is " <>
          "foreign; a `relocation` is relocated; none of these is regular; two or more " <>
          "kinds make the entry malformed, and a client never takes it. An entry with " <>
          "`build.erl_compiler_options` is a deterministic sibling.",
      type: :object,
      properties: %{
        target: %Schema{
          type: :string,
          description:
            "A Nerves system package, `pure_elixir` for files that fit every target, or " <>
              "`host_native` for a build of one glibc Linux `triple`."
        },
        ebin: %Schema{type: :array, items: FileEntry},
        priv: %Schema{type: :array, items: FileEntry},
        closure_only: %Schema{
          type: :boolean,
          enum: [true],
          description:
            "Present and `true` on a world, pinned or firmware `without` build: a client " <>
              "takes it only when its project's whole env closure equals the build's " <>
              "`deps`, and a device never takes it. Absent on every other build."
        },
        foreign_priv: %Schema{
          type: :array,
          items: ForeignFileEntry,
          minItems: 1,
          description:
            "The files the build's compile wrote into another app's build `priv`, with " <>
              "`build.foreign_priv_rule`. Absent on any other build."
        },
        relocation: Relocation,
        build: BuildInfo
      },
      required: [:target, :ebin, :priv, :build],
      additionalProperties: false
    },
    struct?: false
  )
end
