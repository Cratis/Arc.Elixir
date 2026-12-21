# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Plug.SseHub.SubscriptionOrigin do
  @moduledoc false

  import Plug.Conn, only: [get_req_header: 2, get_http_protocol: 1]

  def trusted?(conn, allowed_origins) do
    case header(conn, "origin") do
      nil -> trusted_fetch_site?(get_req_header(conn, "sec-fetch-site"))
      origin -> trusted_origin?(conn, origin, allowed_origins)
    end
  end

  # Sec-Fetch-Site is one token. A repeated, combined or unknown value cannot be read as same-site, so it is refused.
  defp trusted_fetch_site?([]), do: true

  defp trusted_fetch_site?([value]),
    do: String.downcase(String.trim(value), :ascii) in ["same-origin", "same-site", "none"]

  defp trusted_fetch_site?(_values), do: false

  defp trusted_origin?(conn, origin, allowed_origins) do
    allowed = for entry <- List.wrap(allowed_origins), is_binary(entry), do: String.trim(entry)

    "*" in allowed or
      case normalize(origin) do
        nil ->
          false

        normalized ->
          Enum.any?(allowed, &(normalize(&1) == normalized)) or
            request_origin(conn) == normalized
      end
  end

  defp request_origin(conn) do
    case header(conn, "host") do
      nil -> authority_origin(conn)
      host -> normalize("#{conn.scheme}://#{String.trim(host)}")
    end
  end

  # HTTP/2 and HTTP/3 adapters can expose :authority in conn.host/port, not in a Host header.
  defp authority_origin(conn) do
    if get_http_protocol(conn) in [:"HTTP/2", :"HTTP/3"] do
      %URI{scheme: Atom.to_string(conn.scheme), host: conn.host, port: conn.port}
      |> URI.to_string()
      |> normalize()
    end
  end

  defp normalize(value) do
    with true <- String.valid?(value) and not Regex.match?(~r/[\s,]/u, value),
         {:ok, %URI{userinfo: nil, query: nil, fragment: nil} = uri} <- URI.new(value),
         true <- uri.scheme in ["http", "https"] and uri.path in [nil, "/"],
         true <- is_integer(uri.port) and uri.port in 0..65_535,
         host when not is_nil(host) <- normalize_host(uri.host) do
      {uri.scheme, host, uri.port}
    else
      _ -> nil
    end
  end

  defp normalize_host(host) when is_binary(host) and host != "" do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> address
      _ -> if Regex.match?(~r/\A[a-z0-9_.-]+\z/i, host), do: String.downcase(host, :ascii)
    end
  end

  defp normalize_host(_host), do: nil

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [] -> nil
      values -> Enum.join(values, ",")
    end
  end
end
