defmodule PortalWeb.ApiSchemas.CompileInputItem do
  @moduledoc "One compile-time input recorded for a build (`Compatibility.CompileInputs`)."
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(
    %{
      title: "CompileInputItem",
      description:
        "An environment variable or config the build's compile read that a client checks " <>
          "itself. `env` items carry `name`, `value` and `set_by` (`inputs` too when " <>
          "`set_by` is `build`); `env_all` and `config_unrecorded` carry `kind` alone; " <>
          "`config_order` items carry `app`, `path`, `reader`, `default` and `seen`; " <>
          "`platform_define` items carry `regex` and `matched`; `endian` items carry `value`, " <>
          "the build's byte order (`little` or `big`); `os_type` items carry `family` and, " <>
          "unless only the family can reach the build, `name`: the build's `:os.type/0`; " <>
          "`config_all` items carry `app` and `entries`, the whole config the build compiled with; " <>
          "`system_info` items (host-native builds) carry `key` and `value`, what the build's VM " <>
          "returned for a NIF downloader's `:erlang.system_info(key)` read.",
      type: :object,
      properties: %{
        kind: %Schema{
          type: :string,
          enum: [
            "env",
            "env_all",
            "config_unrecorded",
            "config_order",
            "platform_define",
            "endian",
            "os_type",
            "config_all",
            "system_info"
          ]
        },
        key: %Schema{
          type: :string,
          enum: Compatibility.CompileInputs.system_info_keys(),
          description:
            "For `system_info`: the `:erlang.system_info/1` key; a client compares " <>
              "`to_string(:erlang.system_info(key))` of its own VM with `value`, byte for byte."
        },
        regex: %Schema{
          type: :string,
          description:
            "A rebar3 `platform_define` regex the OTP major does not decide: the string rebar3 " <>
              "hands `re:run/3` (escapes resolved)."
        },
        matched: %Schema{
          type: :boolean,
          description:
            "Whether `regex` matched the `rebar_utils:get_arch/0` string of the build " <>
              "(`<OTP version>-<system_architecture>-<wordsize>`)."
        },
        name: %Schema{
          type: :string,
          description:
            "For `env`: the variable. For `os_type`: the second element of the build's " <>
              "`:os.type/0` (`linux`, `darwin`, `nt`); a client compares its own."
        },
        family: %Schema{
          type: :string,
          enum: ["unix", "win32"],
          description:
            "For `os_type`: the first element of the build's `:os.type/0`, which a client " <>
              "compares with its own."
        },
        app: %Schema{type: :string},
        entries: %Schema{
          type: :array,
          maxItems: 128,
          description:
            "For `config_all`: every key the build's config set for `app`, sorted by key, " <>
              "each value recorded like an `env` item's.",
          items: %Schema{
            type: :object,
            properties: %{key: %Schema{type: :string}, value: %Schema{type: :string}},
            required: [:key, :value],
            additionalProperties: false
          }
        },
        path: %Schema{type: :array, items: %Schema{type: :string}, minItems: 1, maxItems: 1},
        reader: %Schema{
          type: :string,
          description: "The application whose compile made the read."
        },
        default: %Schema{
          type: :string,
          description:
            "`app`'s `.app` env default for the key at the locked version, recorded like `value` " <>
              "(`:error` when the `.app` declares none), or `unrecordable`."
        },
        seen: %Schema{
          type: :string,
          description:
            "What the reader's read returned, recorded like `value`, or `unrecordable`."
        },
        value: %Schema{
          type: :string,
          description:
            "For `env`: `base64url(:erlang.term_to_binary(:error | {:ok, binary}, " <>
              "[:deterministic]))`, or `unrecordable`, which matches nothing. For `endian`: " <>
              "`little` or `big`, the byte order the build's compile read, which a client " <>
              "compares with its own `System.endianness/0`. For `system_info`: the string the " <>
              "build's VM returned."
        },
        set_by: %Schema{type: :string, enum: ["host", "build"]},
        inputs: %Schema{type: :string, enum: ["recorded", "unknown"]}
      },
      required: [:kind],
      additionalProperties: false
    },
    struct?: false
  )
end
