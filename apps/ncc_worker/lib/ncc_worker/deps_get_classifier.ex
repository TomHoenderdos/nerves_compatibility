defmodule NccWorker.DepsGetClassifier do
  @moduledoc """
  Classifies a failed `mix deps.get` for the package under test as
  `:transient` or `:deterministic`.

  Transient is network or registry trouble (DNS, dropped connections,
  timeouts, TLS, Hex HTTP 5xx/429). `NccWorker.Worker` returns an error for
  it (exit 10), so `Portal.Workers.Build` retries.

  Everything else is deterministic for this package and version (resolution
  conflicts, a raising `mix.exs`, a missing package). `Worker` records it as a
  `result.json` verdict (`status: "error"`, exit 0), so it is not retried
  forever. Unrecognised output is deterministic: only a known transient
  pattern earns a retry.
  """

  @type verdict :: :transient | :deterministic

  @transient_patterns [
    ~r/:nxdomain\b/i,
    ~r/:econnrefused\b/i,
    ~r/:econnreset\b/i,
    ~r/:ehostunreach\b/i,
    ~r/:enetunreach\b/i,
    ~r/:etimedout\b/i,
    ~r/\btimed[ _]?out\b/i,
    ~r/\btimeout\b/i,
    ~r/:closed\b/i,
    ~r/connection closed/i,
    ~r/connection refused/i,
    ~r/failed to fetch/i,
    ~r/request failed/i,
    ~r/could not fetch/i,
    ~r/tls_alert/i,
    ~r/\btls\b.{0,40}\berror\b/i,
    ~r/\bssl\b.{0,40}\berror\b/i,
    ~r/certificate verify failed/i,
    ~r/handshake[ _]failure/i
  ]

  # Same line as the Hex host: a bare status looks like a version or line number.
  @hex_host ~r/(?:hex\.pm|repo\.hex\.pm)/i
  @hex_status ~r/\b(?:429|5\d\d)\b/

  @doc "Classifies a `mix deps.get` failure's combined (stdout+stderr) output."
  @spec classify(String.t()) :: verdict()
  def classify(output) when is_binary(output) do
    if transient?(output), do: :transient, else: :deterministic
  end

  defp transient?(output) do
    Enum.any?(@transient_patterns, &Regex.match?(&1, output)) or hex_http_error?(output)
  end

  defp hex_http_error?(output) do
    output
    |> String.split(~r/\r?\n/)
    |> Enum.any?(&(Regex.match?(@hex_host, &1) and Regex.match?(@hex_status, &1)))
  end
end
