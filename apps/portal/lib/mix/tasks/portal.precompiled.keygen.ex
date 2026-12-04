defmodule Mix.Tasks.Portal.Precompiled.Keygen do
  @shortdoc "Generate a precompiled batch signing key"
  @moduledoc """
  Writes `batch.key` (mode 0600) into `--out DIR` and prints its keyid and
  public key, for the next root's batch role
  (`ops/precompiled-root.exs draft --batch-key`). Point
  `PRECOMPILED_SIGNING_KEY` at it once a served root names it. It signs
  batches only; root keys are made and kept offline. Refuses to overwrite.
  In a release, call `Portal.Precompiled.Keys.generate_file!/1` over rpc.

      mix portal.precompiled.keygen --out DIR
  """
  use Mix.Task
  alias Portal.Precompiled.Keys

  @impl true
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [out: :string])
    dir = opts[:out] || Mix.raise("--out DIR is required")
    path = Path.join(dir, "batch.key")
    if match?({:ok, _}, File.lstat(path)), do: Mix.raise("#{path} exists; refusing to overwrite")
    File.mkdir_p!(dir)
    %{keyid: keyid, public: public} = Keys.generate_file!(path)
    Mix.shell().info("keyid:  #{keyid}")
    Mix.shell().info("public: #{public}")
    Mix.shell().info("wrote #{path}")
  end
end
