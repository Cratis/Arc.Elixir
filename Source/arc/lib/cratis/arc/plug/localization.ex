# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Plug.Localization do
  @moduledoc false

  import Plug.Conn

  alias Cratis.Arc.Localization.{AcceptLanguage, Policy}

  @sse_path "/.cratis/queries/sse"
  @sse_controls Enum.map(~w(subscribe unsubscribe), &(@sse_path <> "/" <> &1))
  @hint_argument "cratisuiculture"
  @hint "_" <> @hint_argument
  @query_limit 1_000_000
  @bad_escape ~r/%(?![a-fA-F0-9]{2})/
  @culture_cookie ~r/\Ac=([^=|\"]*)\|uic=([^=|\"]*)\z/

  def prepare(conn, nil), do: conn

  def prepare(conn, policy) do
    stream? = handshake?(conn)
    tag = select(conn, policy, stream?)

    conn
    |> assign(:arc_ui_language, tag)
    |> put_private(:arc_localization_providers, policy.providers)
    |> put_private(:arc_localization_handshake, stream?)
    |> register_before_send(&response_headers/1)
  end

  def upgrade(conn, handler, state) do
    conn = response_headers(conn)
    conn |> WebSockAdapter.upgrade(handler, state, []) |> halt()
  rescue
    error in WebSockAdapter.UpgradeError ->
      if conn.private[:arc_localization_providers],
        do: conn |> send_resp(400, "") |> halt(),
        else: reraise(error, __STACKTRACE__)
  end

  # WebSockAdapter upgrades the connection without invoking Plug's before-send callbacks.
  defp response_headers(%{private: %{arc_localization_providers: providers}} = conn) do
    conn = put_resp_header(conn, "content-language", conn.assigns.arc_ui_language)
    conn = if :accept_language in providers, do: vary(conn, "Accept-Language"), else: conn

    if :cookie in providers,
      do: conn |> vary("Cookie") |> put_resp_header("cache-control", "no-store, private"),
      else: conn
  end

  defp response_headers(conn), do: conn

  def stream_arguments(%{private: %{arc_localization_handshake: true}}, args) do
    Map.reject(args, fn {key, _} -> ascii_lower(key) in [@hint, @hint_argument] end)
  end

  def stream_arguments(_conn, args), do: args

  defp select(conn, policy, stream?) do
    params = if stream? or :query_string in policy.providers, do: query_values(conn), else: []
    hint = if stream?, do: Policy.match(policy, single(params, @hint))

    hint ||
      Enum.reduce_while(policy.providers, policy.default, fn provider, fallback ->
        case choice(provider, conn, policy, params, fallback) do
          {nil, next} -> {:cont, next}
          {tag, _} -> {:halt, tag}
        end
      end)
  end

  defp choice(:accept_language, conn, policy, _params, _fallback),
    do: AcceptLanguage.select(policy, get_req_header(conn, "accept-language"))

  defp choice(:query_string, _conn, policy, params, fallback),
    do: {Policy.match(policy, single(params, "ui-culture")), fallback}

  defp choice(:cookie, conn, policy, _params, fallback),
    do: {Policy.match(policy, culture_cookie(conn)), fallback}

  defp handshake?(%{method: "GET", request_path: path} = conn) do
    path = ascii_lower(path)

    path not in @sse_controls and
      (path == @sse_path or websocket?(conn) or accepts_event_stream?(conn))
  end

  defp handshake?(_conn), do: false

  defp websocket?(conn) do
    "upgrade" in tokens(get_req_header(conn, "connection")) and
      "websocket" in tokens(get_req_header(conn, "upgrade"))
  end

  defp accepts_event_stream?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.any?(fn value ->
      case Plug.Conn.Utils.media_type(value) do
        {:ok, "text", "event-stream", params} ->
          case params["q"] do
            nil -> true
            quality -> (AcceptLanguage.quality("q=" <> quality) || 0) > 0
          end

        _ ->
          false
      end
    end)
  end

  # Preserve repetitions before Plug's query map collapses them. A third-party
  # adapter with no raw query can still provide a single decoded parameter.
  defp query_values(%{query_string: "", query_params: %Plug.Conn.Unfetched{}}), do: []
  defp query_values(%{query_string: "", query_params: params}), do: params

  defp query_values(%{query_string: raw}) when byte_size(raw) <= @query_limit do
    if Regex.match?(@bad_escape, raw) or String.contains?(raw, ";"),
      do: [],
      else: URI.query_decoder(raw)
  end

  defp query_values(_conn), do: []

  defp single(pairs, expected) do
    pairs
    |> Enum.filter(fn {name, _} -> ascii_lower(name) == expected end)
    |> case do
      [{_, value}] when is_binary(value) -> value
      _ -> nil
    end
  end

  defp culture_cookie(conn) do
    case get_req_header(conn, "cookie") do
      [] -> parsed_cookie(conn.req_cookies)
      headers -> cookie(headers)
    end
  end

  defp parsed_cookie(%Plug.Conn.Unfetched{}), do: nil

  defp parsed_cookie(cookies),
    do: cookies |> single(".aspnetcore.culture") |> unquote_cookie() |> parse_cookie()

  defp cookie(headers) do
    headers
    |> Enum.flat_map(&String.split(&1, [";", ","]))
    |> Enum.flat_map(fn part ->
      case :binary.split(part, "=") do
        [name, value] ->
          if ascii_lower(String.trim(name)) == ".aspnetcore.culture",
            do: [String.trim(value)],
            else: []

        [_] ->
          []
      end
    end)
    |> case do
      [value] -> parse_cookie(unquote_cookie(value))
      _ -> nil
    end
  end

  defp unquote_cookie(<<"\"", value::binary>>) do
    case byte_size(value) do
      0 -> nil
      size -> if :binary.last(value) == ?\", do: binary_part(value, 0, size - 1)
    end
  end

  defp unquote_cookie(value), do: value
  defp parse_cookie(nil), do: nil

  defp parse_cookie(value) do
    unless Regex.match?(@bad_escape, value) do
      case Regex.run(@culture_cookie, URI.decode(value), capture: :all_but_first) do
        [culture, ""] -> culture
        [_culture, ui] -> ui
        _ -> nil
      end
    end
  end

  defp vary(conn, name) do
    existing = get_resp_header(conn, "vary")
    names = tokens(existing)

    if "*" in names or ascii_lower(name) in names do
      conn
    else
      put_resp_header(conn, "vary", Enum.join(existing ++ [name], ", "))
    end
  end

  defp tokens(headers) do
    headers
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(AcceptLanguage.trim_ows(&1) |> ascii_lower()))
  end

  defp ascii_lower(value), do: String.downcase(value, :ascii)
end
