# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Plug.SseHub.InitialSubscription do
  @moduledoc false

  alias Cratis.Arc.Plug.HubSession
  alias Cratis.Arc.Plug.SseHub.SubscriptionOrigin

  @maximum_encoded_bytes 4 * 1024

  # The credentialed GET is not preflighted. Check its origin before building the caller's
  # request context or interpreting the subscription payload.
  def admit(conn, config) do
    enabled? = config[:single_request_subscribe] == true

    case for({"subscribe", value} <- URI.query_decoder(conn.query_string), do: value) do
      [] -> {:ok, enabled?, nil}
      _values when not enabled? -> {:error, 400}
      values -> admit_origin(conn, config[:allowed_websocket_origins], values)
    end
  end

  defp admit_origin(conn, allowed_origins, values) do
    if SubscriptionOrigin.trusted?(conn, allowed_origins || []),
      do: {:ok, true, Enum.join(values, ",")},
      else: {:error, 403}
  end

  def decode(nil), do: {:ok, nil}
  def decode(encoded) when byte_size(encoded) > @maximum_encoded_bytes, do: {:error, 414}

  def decode(encoded) do
    with {:ok, decoded} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"queryId" => id, "request" => %{"queryName" => name} = request} = body} <-
           Jason.decode(decoded),
         true <- is_binary(id) and id != "" and is_binary(name) and name != "",
         true <- HubSession.valid_revision?(body["revision"]) and valid_request?(request) do
      # Don't let a client supply WebSocket's `payload` as an alternative to `request`.
      {:ok, Map.take(body, ["queryId", "revision", "request"])}
    else
      _ -> {:error, 400}
    end
  end

  defp valid_request?(request) do
    valid_arguments?(request["arguments"]) and
      Enum.all?(~w(page pageSize), &valid_integer?(request[&1])) and
      Enum.all?(~w(sortBy sortDirection transferMode), &optional_string?(request[&1]))
  end

  defp valid_arguments?(nil), do: true

  defp valid_arguments?(args) when is_map(args),
    do: Enum.all?(args, &optional_string?(elem(&1, 1)))

  defp valid_arguments?(_args), do: false

  defp valid_integer?(nil), do: true
  defp valid_integer?(n), do: is_integer(n) and n in -2_147_483_648..2_147_483_647

  defp optional_string?(value), do: is_nil(value) or is_binary(value)
end
