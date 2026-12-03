defmodule NccWorker.Portability.ReviewedDownloaders do
  @moduledoc """
  B1: the NIF downloader releases a host-native build sets apart
  (`NccWorker.Portability`, `host_native: true`), each pinned by its outer
  checksum (the sha256 of the Hex tarball, as the lock pins it). A host-native
  build whose closure locks any other release of `rustler_precompiled`,
  `elixir_make` or `cc_precompiler` is refused: the claim that every input
  the downloader picks the archive by is recorded holds only for code that
  was read.

  Each review lists the environment variables the release's own code reads
  on the download path:

    * `env_inputs`: the ones that choose the archive or make the user's own
      compile build from source (the `TARGET_*` overrides, a force flag). A
      read of one stays the `compile_inputs` env item a package's own read
      is: recorded unset on a builder, so a client that sets it misses.
    * `env_sources`: the ones that choose only where the checksum-pinned
      archive comes from (cache dirs, proxies, CA files, the IP family). A
      read of one is set apart (`native_build`): every source, cached or
      downloaded, goes through the checksum check.

  A read of any other variable from the tool's frame is recorded as an input
  too, so an unexpected read can only make a client miss. One exception, the
  same in every reviewed release: OTP's `filename:basedir/3`, which
  rustler_precompiled's `cache_dir/2` and elixir_make's `Artefact.cache_dir/0`
  call for the user cache dir, reads `HOME` and `XDG_CACHE_HOME` from its own
  frames; `NccWorker.Portability` sets those reads apart by that frame, while
  the tool's own read of the same variable stays an input.

  The reviews (sources read from the Hex tarballs):

    * rustler_precompiled 0.8.2, 0.9.0, 0.10.1: `system_info` of
      `system_architecture`, `nif_version` and `wordsize`, `:os.type/0`, and
      `TARGET_ARCH`, `TARGET_VENDOR`, `TARGET_OS`, `TARGET_ABI`
      (`maybe_override_with_env_vars/2`) pick the archive;
      `RUSTLER_PRECOMPILED_FORCE_BUILD_ALL` and `config :rustler_precompiled,
      force_build_all` / `force_build: [app]` are read in the quote the macro
      returns, so in the package's module body (its own env item and `.app`
      compile_env); `RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH`, `MIX_XDG`,
      `HTTP_PROXY`/`http_proxy`, `HTTPS_PROXY`/`https_proxy` and
      `HEX_CACERTS_PATH` choose the source, and from 0.9.0 also
      `RUSTLER_PRECOMPILED_IPFAMILY` and `NO_PROXY`/`no_proxy`.
    * elixir_make 0.10.1: `system_info(:nif_version)` picks the NIF version;
      `config :elixir_make, :force_build` is a config read (a `compile_env`
      item); `MIX_XDG`, `ELIXIR_MAKE_CACHE_DIR`, `HEX_CACERTS_PATH`,
      `ELIXIR_MAKE_CACERT` and the proxy variables choose the source; `MAKE`
      and the compiler variables are read only on the build path, which runs
      `make` and is refused.
    * cc_precompiler 0.1.10 and 0.1.11 (the same `lib/`): `TARGET_ARCH`,
      `TARGET_OS`, `TARGET_ABI`, then `system_info(:system_architecture)`
      and `:os.type/0`, pick the target; `PROCESSOR_ARCHITECTURE` is read on
      Windows only, `CC_PRECOMPILER_PRECOMPILE_ONLY_LOCAL` and the compiler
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
