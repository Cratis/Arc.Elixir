# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.LocalizationConformanceTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Cratis.Arc.Localization.Policy
  alias Cratis.Arc.Plug.Localization

  @root Path.expand("../../../../../testdata/localization/v1", __DIR__)
  @counts %{
    "tag" => 27,
    "accept-language" => 35,
    "stream" => 19,
    "cookie" => 8,
    "response-headers" => 6
  }
  @providers %{
    "AcceptLanguage" => :accept_language,
    "QueryString" => :query_string,
    "Cookie" => :cookie
  }

  test "all 95 shared v1 cases obey their contract" do
    vectors =
      @root
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.flat_map(fn path -> path |> File.read!() |> Jason.decode!() end)

    assert length(vectors) == 95
    assert Enum.frequencies_by(vectors, & &1["category"]) == @counts
    assert length(Enum.uniq_by(vectors, & &1["id"])) == 95

    Enum.each(vectors, &check/1)
  end

  defp check(vector) do
    policy =
      Policy.build!(
        languages: vector["languages"],
        default: vector["default"],
        aliases: Map.get(vector, "aliases", %{}),
        providers:
          Enum.map(Map.get(vector, "providers", ["AcceptLanguage"]), &Map.fetch!(@providers, &1))
      )

    if vector["category"] == "tag" do
      assert (Policy.match(policy, vector["tag"]) || policy.default) == vector["expect"],
             vector["id"]
    else
      conn = vector |> request() |> Localization.prepare(policy) |> send_resp(400, "")
      assert get_resp_header(conn, "content-language") == [vector["expect"]], vector["id"]

      for {name, value} <- Map.get(vector, "expectHeaders", %{}) do
        assert get_resp_header(conn, String.downcase(name)) == List.wrap(value),
               "#{vector["id"]}: #{name}"
      end
    end
  end

  defp request(vector) do
    {method, path, transport_headers} = transport(vector["transport"])
    query = query_pairs(vector)
    path = if query == [], do: path, else: path <> "?" <> URI.encode_query(query)

    # Start with only the response headers declared by the shared vector.
    conn = method |> conn(path) |> delete_resp_header("cache-control")

    conn =
      if hint = vector["legacyHint"],
        do: %{conn | query_params: %{"_cratisUiCulture" => hint}},
        else: conn

    conn =
      if cookie = vector["cookie"],
        do: %{conn | req_cookies: %{".AspNetCore.Culture" => cookie}},
        else: conn

    headers =
      transport_headers ++
        [{"accept-language", language_header(vector)}, {"cookie", vector["cookieHeader"]}]

    conn =
      Enum.reduce(headers, conn, fn
        {_, nil}, conn -> conn
        {name, value}, conn -> put_req_header(conn, name, value)
      end)

    Enum.reduce(Map.get(vector, "initialHeaders", %{}), conn, fn {name, value}, conn ->
      put_resp_header(conn, String.downcase(name), value)
    end)
  end

  defp query_pairs(vector) do
    hints = Enum.map(Map.get(vector, "hints", []), &{"_cratisUiCulture", &1})
    if query = vector["query"], do: [{"ui-culture", query} | hints], else: hints
  end

  defp language_header(%{"header" => header, "padHeaderToBytes" => bytes}),
    do: String.pad_trailing(header, bytes)

  defp language_header(vector), do: vector["header"]

  defp transport("sse"), do: {:get, "/query", [{"accept", "text/event-stream"}]}

  defp transport("ws"),
    do: {:get, "/query", [{"connection", "keep-alive, Upgrade"}, {"upgrade", "websocket"}]}

  defp transport("sse-hub"), do: {:get, "/.cratis/queries/sse", []}
  defp transport("sse-control"), do: {:post, "/.cratis/queries/sse/subscribe", []}

  defp transport("sse-control-get"),
    do: {:get, "/.cratis/queries/sse/unsubscribe", [{"accept", "text/event-stream"}]}

  defp transport("upgrade-header-only"), do: {:get, "/query", [{"upgrade", "websocket"}]}
  defp transport(value) when value in [nil, "http"], do: {:get, "/query", []}
end
