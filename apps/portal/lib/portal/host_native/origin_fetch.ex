defmodule Portal.HostNative.OriginFetch do
  @moduledoc """
  Fetches an exact-origin build's upstream archive again from the `url` its
  selection recorded (B1, `Portal.HostNative.OriginCheck`) and returns the
  SHA-256 of its bytes, `:missing` for a 404 or 410, or `{:error, reason}`.

  The URL is a third party's, recorded from a build container's trace, so
  the fetch is held to what a release asset download needs and nothing an
  internal service would answer: `https` on port 443 to a DNS name (no IP
  literal, no userinfo) at every hop, every address the name resolves to a
  public one (no loopback, private, CGNAT, link-local, multicast, reserved
  or documentation range, IPv4 or IPv6, mapped addresses included), at most
  five redirects (each checked the same way; a redirect may carry a query,
  as a signed asset URL does), the body hashed as it streams and abandoned
  past `Compatibility.NifOrigin.max_archive_bytes/0`, a 10 s connect and a
  60 s receive timeout. Nothing it fetched is stored.

  Options (tests): `resolve:` (host => `{:ok, [address]}` | `{:error, _}`)
  and `request:` (url => `{:sha256, hex}`, `{:body, bytes}`,
  `{:redirect, status, location}`, `{:status, code}` or `{:error, reason}`).
  """

  import Bitwise

  alias Compatibility.NifOrigin

  @max_redirects 5
  @connect_timeout 10_000
  @receive_timeout 60_000

  @spec fetch(String.t(), keyword()) :: {:ok, String.t()} | :missing | {:error, term()}
  def fetch(url, opts \\ []) do
    resolve = Keyword.get(opts, :resolve, &resolve/1)
    request = Keyword.get(opts, :request, &request/1)
    hop(url, 0, resolve, request)
  end

  defp hop(_url, n, _resolve, _request) when n > @max_redirects,
    do: {:error, :too_many_redirects}

  defp hop(url, n, resolve, request) do
    with {:ok, uri} <- checked_uri(url),
         :ok <- public_host(uri.host, resolve) do
      case request.(url) do
        {:sha256, hex} -> {:ok, hex}
        {:body, bytes} -> {:ok, :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}
        {:redirect, _status, location} -> hop(next(uri, location), n + 1, resolve, request)
        {:status, code} when code in [404, 410] -> :missing
        {:status, code} -> {:error, {:status, code}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp next(uri, location) when is_binary(location), do: uri |> URI.merge(location) |> to_string()
  defp next(_uri, _location), do: ""

  defp checked_uri(url) when is_binary(url) and byte_size(url) <= 4096 do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: 443, userinfo: nil} = uri when is_binary(host) ->
        if dns_name?(host), do: {:ok, uri}, else: {:error, :not_a_host_name}

      %URI{scheme: "https"} ->
        {:error, :not_a_plain_https_url}

      _ ->
        {:error, :not_https}
    end
  end

  defp checked_uri(_url), do: {:error, :not_https}

  defp dns_name?(host) do
    labels = String.split(host, ".")

    # An IPv4 literal ends in a label of digits, an IPv6 one holds colons:
    # neither is a name here.
    byte_size(host) in 1..253 and
      Enum.all?(labels, &Regex.match?(~r/\A[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/, &1)) and
      Regex.match?(~r/[A-Za-z]/, List.last(labels))
  end

  defp public_host(host, resolve) do
    case resolve.(host) do
      {:ok, [_ | _] = addresses} ->
        if Enum.all?(addresses, &public?/1), do: :ok, else: {:error, :private_address}

      {:ok, []} ->
        {:error, :nxdomain}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve(host) do
    name = String.to_charlist(host)

    addresses =
      for family <- [:inet, :inet6],
          {:ok, list} <- [:inet.getaddrs(name, family)],
          address <- list,
          do: address

    if addresses == [], do: {:error, :nxdomain}, else: {:ok, Enum.uniq(addresses)}
  end

  @doc "Whether an address is a public unicast one (IPv4 or IPv6)."
  @spec public?(:inet.ip_address()) :: boolean()
  def public?({a, b, c, _d}) do
    not (a == 0 or a == 10 or a == 127 or a >= 224 or
           (a == 100 and (b &&& 0xC0) == 64) or
           (a == 169 and b == 254) or
           (a == 172 and (b &&& 0xF0) == 16) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 192 and b == 168) or
           (a == 198 and b in [18, 19]) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?(v4(hi, lo))

  def public?({w, _, _, _, _, _, _, _} = address) do
    not (address in [{0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 1}] or
           (w &&& 0xFE00) == 0xFC00 or
           (w &&& 0xFFC0) == 0xFE80 or
           (w &&& 0xFF00) == 0xFF00 or
           w == 0 or
           w == 0x0064 or
           w == 0x0100 or
           (w == 0x2001 and elem(address, 1) == 0x0DB8) or
           (w == 0x2001 and elem(address, 1) < 0x0200) or
           w == 0x2002)
  end

  def public?(_address), do: false

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  # The real request: no redirect followed by Req, no retry, no body decoding;
  # the body hashed as it streams, abandoned past the archive cap.
  defp request(url) do
    max = NifOrigin.max_archive_bytes()

    result =
      Req.get(url,
        redirect: false,
        retry: false,
        decode_body: false,
        compressed: false,
        receive_timeout: @receive_timeout,
        connect_options: [timeout: @connect_timeout],
        into: collector(max)
      )

    case result do
      {:ok, %Req.Response{status: 200} = resp} -> finish(resp)
      {:ok, %Req.Response{status: s} = resp} when s in [301, 302, 303, 307, 308] -> redirect(resp)
      {:ok, %Req.Response{status: s}} -> {:status, s}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp redirect(resp) do
    case Req.Response.get_header(resp, "location") do
      [location | _] -> {:redirect, resp.status, location}
      [] -> {:status, resp.status}
    end
  end

  defp finish(resp) do
    case Req.Response.get_private(resp, :origin) do
      %{too_large: true} -> {:error, :too_large}
      %{hash: hash} -> {:sha256, hash |> :crypto.hash_final() |> Base.encode16(case: :lower)}
      nil -> {:sha256, :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)}
    end
  end

  defp collector(max) do
    fn {:data, chunk}, {req, resp} ->
      acc =
        Req.Response.get_private(resp, :origin, %{
          bytes: 0,
          hash: :crypto.hash_init(:sha256),
          too_large: false
        })

      bytes = acc.bytes + byte_size(chunk)

      cond do
        resp.status != 200 ->
          {:cont, {req, resp}}

        bytes > max ->
          {:halt, {req, Req.Response.put_private(resp, :origin, %{acc | too_large: true})}}

        true ->
          acc = %{acc | bytes: bytes, hash: :crypto.hash_update(acc.hash, chunk)}
          {:cont, {req, Req.Response.put_private(resp, :origin, acc)}}
      end
    end
  end
end
