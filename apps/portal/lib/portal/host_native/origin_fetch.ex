defmodule Portal.HostNative.OriginFetch do
  @moduledoc """
  Fetches an exact-origin build's upstream archive again from the `url` its
  selection recorded (B1, `Portal.HostNative.OriginCheck`) and returns the
  SHA-256 of its bytes, `:missing` for a 404 or 410, or `{:error, reason}`.

  The URL is a third party's, recorded from a build container's trace, so
  the fetch is held to what a release asset download needs and nothing an
  internal service would answer: `https` on port 443 to a DNS name (no IP
  literal, no userinfo) at every hop; the name resolved once per hop, and
  every address it resolves to a public one (no loopback, private, CGNAT,
  link-local, multicast, reserved or documentation range, IPv4 or IPv6,
  mapped addresses included, so no cloud metadata address either); the
  connection made to one of exactly those addresses, the name kept for TLS
  SNI, the certificate check and the Host header, so a second answer the
  name gives later (DNS rebinding) is never connected to; at most five
  redirects, each checked the same way (a redirect may carry a query, as a
  signed asset URL does); the body hashed as it streams and abandoned past
  `Compatibility.NifOrigin.max_archive_bytes/0`; a 10 s connect and a 60 s
  receive timeout. Nothing it fetched is stored.

  Each request also has a 2 minute total response deadline (Finch's
  `request_timeout`; `Portal.HostNative.OriginCheck` cuts a whole fetch at
  its own deadline too).

  Options (tests): `resolve:` (host => `{:ok, [address]}` | `{:error, _}`),
  `public?:` (address => boolean, default `public?/1`), `request:` ((url,
  address) => `{:sha256, hex}`, `{:body, bytes}`, `{:redirect, status,
  location}`, `{:status, code}` or `{:error, reason}`, `address` the checked
  one to connect to), and for the real request `port:` (the port connected
  to, default 443) and `cacerts:` (DER certificates trusted instead of the
  system's).
  """

  import Bitwise

  alias Compatibility.NifOrigin

  @max_redirects 5
  @connect_timeout 10_000
  @receive_timeout 60_000
  @request_timeout 120_000

  @spec fetch(String.t(), keyword()) :: {:ok, String.t()} | :missing | {:error, term()}
  def fetch(url, opts \\ []) do
    io = %{
      resolve: Keyword.get(opts, :resolve, &resolve/1),
      public?: Keyword.get(opts, :public?, &public?/1),
      request: Keyword.get_lazy(opts, :request, fn -> &request(&1, &2, opts) end)
    }

    hop(url, 0, io)
  end

  defp hop(_url, n, _io) when n > @max_redirects, do: {:error, :too_many_redirects}

  defp hop(url, n, io) do
    with {:ok, uri} <- checked_uri(url),
         {:ok, address} <- public_address(uri.host, io) do
      case io.request.(url, address) do
        {:sha256, hex} -> {:ok, hex}
        {:body, bytes} -> {:ok, :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}
        {:redirect, _status, location} -> hop(next(uri, location), n + 1, io)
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

  # One resolution of the host: every answer public, and the one connected
  # to, an IPv4 one when there is one.
  defp public_address(host, io) do
    case io.resolve.(host) do
      {:ok, [_ | _] = addresses} ->
        if Enum.all?(addresses, io.public?),
          do: {:ok, Enum.find(addresses, hd(addresses), &(tuple_size(&1) == 4))},
          else: {:error, :private_address}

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

  # The ranges no release asset is served from (RFC 6890 and its updates):
  # this network, private, CGNAT, loopback, link-local, IETF and
  # documentation blocks, the deprecated 6to4 relay anycast, benchmarking,
  # multicast, reserved and broadcast.
  @private_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 3}
  ]

  # ::/16 (unspecified, loopback, IPv4-compatible), 64::/16 (NAT64, local
  # NAT64 included), 100::/64 (discard, as 100::/16), IETF 2001::/23
  # (TEREDO, benchmarking, ORCHID included), documentation 2001:db8::/32 and
  # 3fff::/20, 6to4 2002::/16, SRv6 SIDs 5f00::/16, unique local fc00::/7,
  # link-local fe80::/10, the deprecated site-local fec0::/10, multicast. An
  # IPv4-mapped address is judged as the IPv4 one it maps.
  @private_v6 [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0x64, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0x100, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 23},
    {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32},
    {{0x2002, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0x3FFF, 0, 0, 0, 0, 0, 0, 0}, 20},
    {{0x5F00, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFEC0, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @doc "Whether an address is a public unicast one (IPv4 or IPv6)."
  @spec public?(:inet.ip_address()) :: boolean()
  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: public?({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})

  def public?({_, _, _, _} = address), do: not in_any?(address, @private_v4, 8, 32)
  def public?({_, _, _, _, _, _, _, _} = address), do: not in_any?(address, @private_v6, 16, 128)
  def public?(_address), do: false

  defp in_any?(address, ranges, width, bits) do
    value = to_integer(address, width)

    Enum.any?(ranges, fn {network, prefix} ->
      value >>> (bits - prefix) == to_integer(network, width) >>> (bits - prefix)
    end)
  end

  defp to_integer(address, width),
    do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< width ||| &1))

  # The real request, to `address` itself with the URL's host name for SNI,
  # the certificate check and the Host header: no redirect followed by Req,
  # no retry, no body decoding; the body hashed as it streams, abandoned past
  # the archive cap.
  defp request(url, address, opts) do
    max = NifOrigin.max_archive_bytes()
    uri = URI.parse(url)

    target = %{
      uri
      | host: address |> :inet.ntoa() |> to_string(),
        port: Keyword.get(opts, :port, 443)
    }

    transport =
      case Keyword.fetch(opts, :cacerts) do
        {:ok, cacerts} -> [transport_opts: [cacerts: cacerts]]
        :error -> []
      end

    result =
      Req.get(URI.to_string(target),
        headers: [{"host", uri.host}],
        redirect: false,
        retry: false,
        decode_body: false,
        compressed: false,
        inet6: tuple_size(address) == 8,
        receive_timeout: @receive_timeout,
        request_timeout: @request_timeout,
        connect_options: [timeout: @connect_timeout, hostname: uri.host] ++ transport,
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
