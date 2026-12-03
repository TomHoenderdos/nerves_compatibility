defmodule Compatibility.NifSelectionTest do
  use ExUnit.Case, async: true

  alias Compatibility.NifSelection

  @sha String.duplicate("a", 64)
  @rp "libmjml_nif-v6.0.0-nif-2.16-x86_64-unknown-linux-gnu.so.tar.gz"
  @em "lazy_html-nif-2.16-x86_64-linux-gnu-0.1.16.tar.gz"
  @rp_url "https://github.com/x/mjml/releases/download/v6.0.0/" <> @rp
  @em_url "https://github.com/x/lazy_html/releases/download/v0.1.16/" <> @em

  defp origin(path, archive \\ @rp, sha \\ @sha),
    do: %{
      "path" => path,
      "checksum_file" => "checksum-Elixir.Mjml.Native.exs",
      "archive" => archive,
      "archive_sha256" => sha
    }

  describe "parse/1" do
    test "rustler_precompiled's archive names" do
      assert NifSelection.parse(@rp) ==
               {:ok,
                %{
                  "downloader" => "rustler_precompiled",
                  "base" => "mjml_nif",
                  "version" => "6.0.0",
                  "nif" => "2.16",
                  "target" => "x86_64-unknown-linux-gnu",
                  "variant" => nil
                }}

      assert {:ok, %{"target" => "aarch64-unknown-linux-gnu", "variant" => "legacy_cpu"}} =
               NifSelection.parse(
                 "libexplorer-v0.13.0-nif-2.15-aarch64-unknown-linux-gnu--legacy_cpu.so.tar.gz"
               )

      assert {:ok, %{"base" => "ex_tokenizers", "version" => "0.5.2-rc.1"}} =
               NifSelection.parse(
                 "libex_tokenizers-v0.5.2-rc.1-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz"
               )
    end

    test "elixir_make's archive names" do
      assert NifSelection.parse(@em) ==
               {:ok,
                %{
                  "downloader" => "elixir_make",
                  "base" => "lazy_html",
                  "version" => "0.1.16",
                  "nif" => "2.16",
                  "target" => "x86_64-linux-gnu",
                  "variant" => nil
                }}

      assert {:ok, %{"target" => "aarch64-linux-gnu", "version" => "0.43.0"}} =
               NifSelection.parse("exqlite-nif-2.16-aarch64-linux-gnu-0.43.0.tar.gz")
    end

    test "anything else is no archive name" do
      for bad <- [
            "",
            "libfoo.so",
            "libfoo-v1.0.0-nif-2.16-x86_64-unknown-linux-gnu.tar.gz",
            "foo-v1.0.0-nif-2.16-x86_64-unknown-linux-gnu.so.tar.gz",
            "libfoo-v1.0.0-nif-216-x86_64-unknown-linux-gnu.so.tar.gz",
            "libfoo-v1.0.0-nif-2.16-x86_64.so.tar.gz",
            "lazy_html-nif-2.16-x86_64-linux-gnu.tar.gz",
            "Lazy-nif-2.16-x86_64-linux-gnu-0.1.0.tar.gz",
            "../" <> @rp,
            @rp <> "\n",
            nil,
            ~c"x"
          ] do
        assert NifSelection.parse(bad) == :error, inspect(bad)
      end
    end
  end

  describe "of/2" do
    test "the one archive the origins name, with its download URL" do
      origins = [origin("priv/native/libmjml_nif.so")]

      assert NifSelection.of(origins, ["https://example.org/other.tar.gz", @rp_url]) ==
               {:ok,
                %{
                  "downloader" => "rustler_precompiled",
                  "archive" => @rp,
                  "archive_sha256" => @sha,
                  "nif" => "2.16",
                  "target" => "x86_64-unknown-linux-gnu",
                  "variant" => nil,
                  "url" => @rp_url
                }}

      # The same URL fetched twice is one URL.
      assert {:ok, %{"url" => @rp_url}} = NifSelection.of(origins, [@rp_url, @rp_url])
    end

    test "two files of one archive are one selection" do
      origins = [origin("priv/native/a.so"), origin("priv/native/b.so")]
      assert {:ok, %{"archive" => @rp}} = NifSelection.of(origins, [@rp_url])
    end

    test "no origins, two archives, an unparsable archive or no single URL refuse" do
      other = String.replace(@rp, "6.0.0", "6.0.1")

      assert {:error, "no downloaded archive to select"} = NifSelection.of([], [@rp_url])

      assert {:error, "native files from more than one archive: " <> _} =
               NifSelection.of(
                 [origin("priv/a.so"), origin("priv/b.so", other)],
                 [@rp_url]
               )

      assert {:error, "native files from more than one archive: " <> _} =
               NifSelection.of(
                 [origin("priv/a.so"), origin("priv/b.so", @rp, String.duplicate("b", 64))],
                 [@rp_url]
               )

      assert {:error, "archive name no downloader makes: " <> _} =
               NifSelection.of([origin("priv/a.so", "nif.tar.gz")], [@rp_url])

      assert {:error, "no download URL of the selected archive"} =
               NifSelection.of([origin("priv/a.so")], [])

      assert {:error, "no download URL of the selected archive"} =
               NifSelection.of([origin("priv/a.so")], ["http://github.com/x/" <> @rp])

      assert {:error, "more than one download URL of the selected archive"} =
               NifSelection.of(
                 [origin("priv/a.so")],
                 [@rp_url, "https://mirror.example.org/" <> @rp]
               )
    end
  end

  describe "url?/2" do
    test "a plain https URL whose last segment is the archive" do
      assert NifSelection.url?(@rp_url, @rp)
      assert NifSelection.url?(@em_url, @em)
      assert NifSelection.url?("https://example.org:443/a/" <> @em, @em)

      assert NifSelection.url?(
               "https://example.org/a/lazy_html-nif-2.16-x86_64-linux-gnu-0.1.16%2Etar.gz",
               @em
             )

      for bad <- [
            "http://github.com/a/" <> @rp,
            "http://github.com:443/a/" <> @rp,
            "ftp://github.com:443/a/" <> @rp,
            "https://user:pw@github.com/a/" <> @rp,
            "https://token@github.com/a/" <> @rp,
            "https://github.com/a/" <> @rp <> "?token=x",
            "https://github.com/a/" <> @rp <> "#x",
            "https://github.com:8443/a/" <> @rp,
            "https:///a/" <> @rp,
            "https://github.com/a/other.tar.gz",
            "https://github.com/" <> @rp <> "/x",
            "https://github.com/a/ " <> @rp,
            "https://10.0.0.1/a/" <> @rp,
            "https://[::1]/a/" <> @rp,
            "https://github.com/a/" <> String.duplicate("b", 2100) <> "/" <> @rp,
            nil
          ] do
        refute NifSelection.url?(bad, @rp), inspect(bad)
      end
    end
  end

  describe "check/2" do
    @selection %{
      "downloader" => "rustler_precompiled",
      "archive" => @rp,
      "archive_sha256" => @sha,
      "nif" => "2.16",
      "target" => "x86_64-unknown-linux-gnu",
      "variant" => nil,
      "url" => @rp_url
    }

    @unset "g3cFZXJyb3I"
    @inputs (for name <- ~w(TARGET_ABI TARGET_ARCH TARGET_OS TARGET_VENDOR) do
               %{"kind" => "env", "name" => name, "value" => @unset, "set_by" => "host"}
             end) ++
              [
                %{"kind" => "system_info", "key" => "nif_version", "value" => "2.18"},
                %{
                  "kind" => "system_info",
                  "key" => "system_architecture",
                  "value" => "x86_64-pc-linux-gnu"
                }
              ]

    defp build(overrides \\ %{}) do
      Map.merge(
        %{
          "selection" => @selection,
          "origins" => [origin("priv/native/libmjml_nif.so")],
          "compile_inputs" => @inputs,
          "nif_version" => "2.18",
          "system_architecture" => "x86_64-pc-linux-gnu"
        },
        overrides
      )
    end

    test "a selection that names the origins' archive and the VM it ran on" do
      assert NifSelection.check(build()) == :ok
      assert NifSelection.exact?(build())
    end

    # F9: the variables the downloader picks the target by must have been
    # read and recorded unset: rustler_precompiled's four, elixir_make's
    # precompiler's three. A missing item is no exact record.
    test "the downloader's TARGET_* reads, present and unset" do
      set =
        Base.url_encode64(:erlang.term_to_binary({:ok, "x86_64"}, [:deterministic]),
          padding: false
        )

      drop = fn name -> Enum.reject(@inputs, &(&1["name"] == name)) end

      for name <- ~w(TARGET_ARCH TARGET_VENDOR TARGET_OS TARGET_ABI) do
        assert NifSelection.check(build(%{"compile_inputs" => drop.(name)})) ==
                 {:error, "records no unset #{name} read"}

        set_one = Enum.map(@inputs, &if(&1["name"] == name, do: %{&1 | "value" => set}, else: &1))

        assert NifSelection.check(build(%{"compile_inputs" => set_one})) ==
                 {:error, "records no unset #{name} read"}

        built =
          Enum.map(
            @inputs,
            &if(&1["name"] == name,
              do: Map.merge(&1, %{"set_by" => "build", "inputs" => "recorded"}),
              else: &1
            )
          )

        assert NifSelection.check(build(%{"compile_inputs" => built})) ==
                 {:error, "records no unset #{name} read"}
      end

      # elixir_make's precompiler reads no TARGET_VENDOR.
      em = "lazy_html-nif-2.16-x86_64-linux-gnu-0.1.16.tar.gz"

      em_build =
        build(%{
          "selection" => %{
            @selection
            | "downloader" => "elixir_make",
              "archive" => em,
              "target" => "x86_64-linux-gnu",
              "url" => "https://github.com/x/lazy_html/releases/download/v0.1.16/" <> em
          },
          "origins" => [origin("priv/lazy_html_nif.so", em)],
          "compile_inputs" => drop.("TARGET_VENDOR")
        })

      assert NifSelection.check(em_build) == :ok

      assert NifSelection.check(%{
               em_build
               | "compile_inputs" => drop.("TARGET_VENDOR") -- [hd(@inputs)]
             }) ==
               {:error, "records no unset TARGET_ABI read"}
    end

    test "every part is checked" do
      without = fn key -> Enum.reject(@inputs, &(&1["key"] == key)) end
      twice = @inputs ++ [List.last(@inputs)]

      for {overrides, reason} <- [
            {%{"selection" => nil}, "records no selection"},
            {%{"selection" => Map.put(@selection, "extra", 1)}, "records a malformed selection"},
            {%{"selection" => Map.delete(@selection, "url")}, "records a malformed selection"},
            {%{"selection" => %{@selection | "url" => "http://x/" <> @rp}},
             "records a malformed selection"},
            {%{"selection" => %{@selection | "nif" => "2.15"}},
             "records a selection its archive name does not make"},
            {%{"selection" => %{@selection | "target" => "x86_64-linux-gnu"}},
             "records a selection its archive name does not make"},
            {%{"selection" => %{@selection | "variant" => "legacy_cpu"}},
             "records a selection its archive name does not make"},
            {%{"selection" => %{@selection | "downloader" => "elixir_make"}},
             "records a selection its archive name does not make"},
            {%{"selection" => %{@selection | "archive_sha256" => String.duplicate("b", 64)}},
             "selects an archive its origins do not name"},
            {%{"origins" => []}, "selects an archive its origins do not name"},
            {%{
               "origins" => [
                 origin("priv/a.so"),
                 origin("priv/b.so", "libx-v1.0.0-nif-2.16-x86_64-unknown-linux-gnu.so.tar.gz")
               ]
             }, "selects an archive its origins do not name"},
            {%{"compile_inputs" => without.("system_architecture")},
             "records no system_architecture read"},
            {%{"compile_inputs" => without.("nif_version")}, "records no nif_version read"},
            {%{"compile_inputs" => nil}, "records no system_architecture read"},
            {%{"compile_inputs" => twice}, "records system_architecture twice"},
            {%{"nif_version" => "2.17"}, "records a nif_version read that is not its VM's"},
            {%{"system_architecture" => "x86_64-unknown-linux-gnu"},
             "records a system_architecture read that is not its VM's"},
            {%{"system_architecture" => nil},
             "records a system_architecture read that is not its VM's"}
          ] do
        assert NifSelection.check(build(overrides)) == {:error, reason}, inspect(overrides)
        refute NifSelection.exact?(build(overrides))
      end
    end
  end
end
