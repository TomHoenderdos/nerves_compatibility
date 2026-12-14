defmodule NccWorker.Portability.ReviewedDownloaders do
  @moduledoc """
  The NIF downloader releases a host-native build sets apart
  (`NccWorker.Portability`, `host_native: true`), each pinned by its Hex
  outer checksum. A host-native build whose closure locks any other release
  of `rustler_precompiled`, `elixir_make` or `cc_precompiler` is refused:
  "every input that picks the archive is recorded" holds only for code that
  was read.

  Each review lists the env vars the release reads on the download path:

    * `env_inputs` choose the archive or force a source build (`TARGET_*`,
      force flags). A read stays a `compile_inputs` env item, recorded unset
      on a builder, so a client that sets it misses.
    * `env_sources` choose only where the checksum-pinned archive comes from
      (cache dirs, proxies, CA files, IP family). A read is set apart
      (`native_build`): every source goes through the checksum check.

  Any other variable read from the tool's frame is recorded as an input, so
  an unexpected read can only make a client miss. The one exception is
  OTP's `filename:basedir/3` reading `HOME` and `XDG_CACHE_HOME` for the
  user cache dir; `NccWorker.Portability` sets apart those reads by frame.

  Review notes (sources read from the Hex tarballs):

    * rustler_precompiled: `TARGET_*` and system info pick the archive;
      `RUSTLER_PRECOMPILED_FORCE_BUILD_ALL` and its config are read in the
      quote the macro returns, so in the package's own module body; from
      0.9.0 also `RUSTLER_PRECOMPILED_IPFAMILY` and `NO_PROXY` as sources.
    * elixir_make 0.10.1: `config :elixir_make, :force_build` is a
      `compile_env` item; `MAKE` and compiler variables are read only on the
      build path, which runs `make` and is refused.
    * cc_precompiler 0.1.10 and 0.1.11 (the same `lib/`):
      `PROCESSOR_ARCHITECTURE` is read on Windows only, the compiler
      variables on the precompile and build paths only.
  """

  @rustler_inputs ~w(TARGET_ARCH TARGET_VENDOR TARGET_OS TARGET_ABI RUSTLER_PRECOMPILED_FORCE_BUILD_ALL)
  @rustler_sources ~w(RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH MIX_XDG HTTP_PROXY http_proxy
                      HTTPS_PROXY https_proxy HEX_CACERTS_PATH)
  @rustler_sources_090 @rustler_sources ++ ~w(RUSTLER_PRECOMPILED_IPFAMILY NO_PROXY no_proxy)
  @cc_inputs ~w(TARGET_ARCH TARGET_OS TARGET_ABI PROCESSOR_ARCHITECTURE
                CC_PRECOMPILER_PRECOMPILE_ONLY_LOCAL CC CXX CPP MAKE)

  @reviewed %{
    "rustler_precompiled" => [
      %{
        version: "0.8.2",
        checksum: "63d1bd5f8e23096d1ff851839923162096364bac8656a4a3c00d1fff8e83ee0a",
        env_inputs: @rustler_inputs,
        env_sources: @rustler_sources
      },
      %{
        version: "0.9.0",
        checksum: "471d97315bd3bf7b64623418b3693eedd8e47de3d1cb79a0ac8f9da7d770d94c",
        env_inputs: @rustler_inputs,
        env_sources: @rustler_sources_090
      },
      %{
        version: "0.10.1",
        checksum: "0efa66bc2a4206aec64a2c422ca0b1d69bdc411c7b359ec928feb889357b4abb",
        env_inputs: @rustler_inputs,
        env_sources: @rustler_sources_090
      }
    ],
    "elixir_make" => [
      %{
        version: "0.10.1",
        checksum: "ce1eaa234bc87f0279718e793fd6f8ad35b4e8ee8d412329e3879eee8d40adba",
        env_inputs: ~w(MAKE),
        env_sources: ~w(MIX_XDG ELIXIR_MAKE_CACHE_DIR HEX_CACERTS_PATH ELIXIR_MAKE_CACERT
                        HTTP_PROXY http_proxy HTTPS_PROXY https_proxy)
      }
    ],
    "cc_precompiler" => [
      %{
        version: "0.1.10",
        checksum: "f6e046254e53cd6b41c6bacd70ae728011aa82b2742a80d6e2214855c6e06b22",
        env_inputs: @cc_inputs,
        env_sources: []
      },
      %{
        version: "0.1.11",
        checksum: "3427232caf0835f94680e5bcf082408a70b48ad68a5f5c0b02a3bea9f3a075b9",
        env_inputs: @cc_inputs,
        env_sources: []
      }
    ]
  }

  @doc "The downloader apps a host-native build sets apart only in a reviewed release."
  @spec apps() :: [String.t()]
  def apps, do: Map.keys(@reviewed) |> Enum.sort()

  @doc "The reviews, `%{app => [%{version, checksum, env_inputs, env_sources}]}`."
  @spec reviewed() :: %{String.t() => [map()]}
  def reviewed, do: @reviewed

  @doc """
  The review of `app`'s locked release (`%{name, version, checksum}`, the
  Hex package named as the app), or nil. `table` replaces the reviews
  (tests).
  """
  @spec release(String.t(), map() | nil, map() | nil) :: map() | nil
  def release(app, locked, table \\ nil)

  def release(app, %{name: app, version: version, checksum: sum}, table)
      when is_binary(version) and is_binary(sum) do
    table
    |> Kernel.||(@reviewed)
    |> Map.get(app, [])
    |> Enum.find(&match?(%{version: ^version, checksum: ^sum}, &1))
  end

  def release(_app, _locked, _table), do: nil
end
