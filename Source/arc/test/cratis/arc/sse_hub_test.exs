# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.SseHubTest do
  # Not async: the Arc application supervisor is registered by name.
  use Cratis.Arc.Test.Case,
    application: ArcFixtures.App,
    configure: true,
    event_types: [ArcFixtures.Authors.AuthorRegistered],
    observable: true

  defmodule Host do
    use Plug.Builder
    plug(Cratis.Arc.Plug, application: ArcFixtures.App)
    plug(:not_found)
    def not_found(conn, _), do: conn |> send_resp(404, "") |> halt()
  end

  defmodule GetContextFilter do
    @behaviour Cratis.Arc.Filter

    @impl true
    def on_query(ctx, _descriptor, _query) do
      if ctx.principal.id == "alice" and ctx.principal.authenticated? and ctx.tenant == "acme" and
           Cratis.Arc.Rehearsals.name(ctx) == "Demo",
         do: :ok,
         else: {:unauthorized, "Wrong request context"}
    end
  end

  @query "ArcFixtures.Authors.Listing.Authors.LiveAuthors"
  @sse_path "/.cratis/queries/sse"

  setup do
    ArcFixtures.Store.put([
      %ArcFixtures.Authors.Author{id: "a", name: "Ada"},
      %ArcFixtures.Authors.Author{id: "b", name: "Bob"}
    ])

    configure(
      authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
      trust_forwarded_identity_headers: true
    )

    {:ok, server} = Bandit.start_link(plug: Host, port: 0, ip: :loopback)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{port: port}
  end

  defp configure(opts) do
    current = Application.get_env(:cratis_arc, ArcFixtures.App, [])
    Application.put_env(:cratis_arc, ArcFixtures.App, Keyword.merge(current, opts))
    Cratis.Arc.Application.refresh(ArcFixtures.App)
  end

  # A raw socket: the stream is chunked and Server-Sent Events, and a plain client shows exactly
  # what is on the wire. The unparsed bytes of a socket are kept in the process dictionary.
  defp open(port, headers \\ [], path \\ @sse_path) do
    {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
    headers = [{"accept", "text/event-stream"} | headers]

    headers =
      if List.keymember?(headers, "host", 0), do: headers, else: [{"host", "localhost"} | headers]

    lines = ["GET #{path} HTTP/1.1" | for({k, v} <- headers, do: "#{k}: #{v}")]

    :ok = :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n")
    Process.put({:buffer, socket}, "")
    on_exit(fn -> :gen_tcp.close(socket) end)
    {socket, next_event(socket)}
  end

  defp to_headers(headers), do: for({k, v} <- headers, do: {to_charlist(k), to_charlist(v)})

  defp next_event(socket, timeout \\ 3_000) do
    case take_event(Process.get({:buffer, socket})) do
      {:ok, event, rest} ->
        Process.put({:buffer, socket}, rest)
        Jason.decode!(event)

      :more ->
        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, data} ->
            Process.put({:buffer, socket}, Process.get({:buffer, socket}) <> data)
            next_event(socket, timeout)

          {:error, :timeout} ->
            nil
        end
    end
  end

  defp take_event(buffer) do
    case Regex.run(~r/data: (\{.*?\})\n\n/s, buffer, return: :index) do
      [{start, length}, {json_start, json_length}] ->
        json = binary_part(buffer, json_start, json_length)
        rest_start = start + length
        {:ok, json, binary_part(buffer, rest_start, byte_size(buffer) - rest_start)}

      nil ->
        :more
    end
  end

  defp refute_event(socket), do: assert(next_event(socket, 300) == nil)

  defp post(port, action, body, headers \\ []) do
    {:ok, {{_, status, _}, _, _}} =
      :httpc.request(
        :post,
        {~c"http://localhost:#{port}/.cratis/queries/sse/#{action}", to_headers(headers),
         ~c"application/json", Jason.encode!(body)},
        [],
        []
      )

    status
  end

  defp initial_request(query \\ @query),
    do: %{queryId: "first", revision: 3, request: %{queryName: query}}

  defp encode(body), do: body |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp initial_path(value) do
    encoded = if is_binary(value), do: value, else: encode(value)
    @sse_path <> "?" <> URI.encode_query(%{"subscribe" => encoded})
  end

  defp refuses(port, path, headers, expected_status) do
    owner = self()
    handler = {__MODULE__, owner}

    :ok = :telemetry.attach(handler, [:arc, :query, :start], &__MODULE__.query_started/4, owner)
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, {{_, ^expected_status, _}, resp_headers, _}} =
             :httpc.request(
               :get,
               {~c"http://localhost:#{port}#{path}", to_headers(headers)},
               [],
               []
             )

    refute List.keyfind(resp_headers, ~c"content-type", 0) ==
             {~c"content-type", ~c"text/event-stream; charset=utf-8"}

    refute_received :query_started
  end

  def query_started(_event, _measurements, _metadata, pid), do: send(pid, :query_started)

  defp principal(id) do
    json = Jason.encode!(%{identityProvider: "aad", userId: id, userDetails: id, userRoles: []})

    [
      {"x-ms-client-principal", Base.encode64(json)},
      {"x-ms-client-principal-id", id},
      {"x-ms-client-principal-name", id}
    ]
  end

  test "opens with Connected, then streams the subscription's results", %{port: port} do
    {_ref, connected} = open(port)

    assert %{
             "type" => "Connected",
             "payload" => id,
             "keepAliveIntervalMs" => _,
             "supportsSubscriptionRevisions" => true
           } = connected

    refute Map.has_key?(connected, "supportsSingleRequestSubscribe")

    assert 200 =
             post(port, "subscribe", %{
               connectionId: id,
               queryId: "q1",
               revision: 1,
               request: %{queryName: @query}
             })
  end

  test "an initial subscription is refused by default", %{port: port} do
    refuses(port, initial_path(encode(initial_request())), [], 400)
  end

  describe "single-request subscriptions" do
    setup do
      configure(single_request_subscribe: true)
      :ok
    end

    for {name, value} <- [
          {"an empty value", ""},
          {"invalid base64url", "%%"},
          {"invalid JSON", Base.url_encode64("{", padding: false)},
          {"null", nil},
          {"a missing query id", %{request: %{queryName: @query}}},
          {"a missing query name", %{queryId: "first", request: %{}}},
          {"an invalid revision",
           %{queryId: "first", revision: 0, request: %{queryName: @query}}},
          {"invalid arguments", %{queryId: "first", request: %{queryName: @query, arguments: []}}}
        ] do
      test "rejects #{name} before starting a subscription", %{port: port} do
        refuses(port, initial_path(unquote(Macro.escape(value))), [], 400)
      end
    end

    test "rejects more than 4 KiB before starting a subscription", %{port: port} do
      refuses(port, initial_path(String.duplicate("a", 4097)), [], 414)
    end

    for {name, headers} <- [
          {"an unlisted origin", [{"origin", "https://untrusted.example"}]},
          {"a different scheme", [{"origin", "https://localhost"}]},
          {"a different port", [{"origin", "http://localhost:1"}]},
          {"an opaque origin", [{"origin", "null"}]},
          {"an origin with a path", [{"origin", "http://localhost/x"}]},
          {"multiple origins", [{"origin", "http://localhost,https://untrusted.example"}]},
          {"a cross-site request without Origin", [{"sec-fetch-site", "CrOsS-SiTe"}]},
          {"repeated fetch metadata without Origin",
           [{"sec-fetch-site", "cross-site"}, {"sec-fetch-site", "cross-site"}]},
          {"combined fetch metadata without Origin",
           [{"sec-fetch-site", "cross-site, same-origin"}]},
          {"same-site fetch metadata combined with cross-site",
           [{"sec-fetch-site", "same-origin,cross-site"}]},
          {"unknown fetch metadata without Origin", [{"sec-fetch-site", "elsewhere"}]},
          {"an origin matching only forwarded headers",
           [
             {"origin", "https://untrusted.example"},
             {"x-forwarded-host", "untrusted.example"},
             {"x-forwarded-proto", "https"}
           ]}
        ] do
      test "rejects #{name} before interpreting the subscription", %{port: port} do
        headers = [{"x-cratis-expected-rehearsal", "mismatched"} | unquote(Macro.escape(headers))]
        refuses(port, initial_path("%%"), headers, 403)
      end
    end

    for {name, headers, origins} <- [
          {"same origin (case and default port)", [{"origin", "HTTP://LOCALHOST:80/"}], nil},
          {"same IPv6 origin (non-default port)",
           [{"host", "[::1]:3000"}, {"origin", "http://[0:0::1]:3000"}], []},
          {"a configured origin despite cross-site fetch metadata",
           [{"origin", "https://other.example"}, {"sec-fetch-site", "cross-site"}],
           [" HTTPS://OTHER.EXAMPLE:443/ "]},
          {"a matching bare-string origin", [{"origin", "https://other.example"}],
           "https://other.example"},
          {"a wildcard-configured origin", [{"origin", "https://other.example"}], [" * "]},
          {"no origin with same-site fetch metadata", [{"sec-fetch-site", "same-site"}], nil},
          {"no origin with same-origin fetch metadata", [{"sec-fetch-site", " Same-Origin "}],
           nil},
          {"no origin with user-initiated fetch metadata", [{"sec-fetch-site", "none"}], nil}
        ] do
      test "streams the first result after Connected without a control request for #{name}", %{
        port: port
      } do
        configure(allowed_websocket_origins: unquote(origins))
        path = initial_path(encode(initial_request()))

        assert {socket, %{"type" => "Connected", "supportsSingleRequestSubscribe" => true}} =
                 open(port, unquote(Macro.escape(headers)), path)

        assert %{
                 "type" => "QueryResult",
                 "queryId" => "first",
                 "revision" => 3,
                 "payload" => %{"data" => [%{"name" => "Ada"}, %{"name" => "Bob"}]}
               } = next_event(socket)
      end
    end

    test "rejects an unlisted origin with a bare-string allowlist", %{port: port} do
      configure(allowed_websocket_origins: "https://other.example")

      refuses(
        port,
        initial_path(encode(initial_request())),
        [{"origin", "https://untrusted.example"}],
        403
      )
    end

    test "wildcard configuration still rejects cross-site fetches without Origin", %{port: port} do
      configure(allowed_websocket_origins: ["*"])

      refuses(
        port,
        initial_path(encode(initial_request())),
        [{"sec-fetch-site", "cross-site"}],
        403
      )
    end

    test "an initial subscription uses the GET's admitted caller, tenant and rehearsal", %{
      port: port
    } do
      configure(development_host: true, rehearsals: [[name: "Demo"]], filters: [GetContextFilter])

      headers =
        principal("alice") ++
          [
            {"x-cratis-tenant-id", "acme"},
            {"x-cratis-rehearsal", "Demo"},
            {"x-cratis-expected-rehearsal", "Demo"}
          ]

      path = initial_path(encode(initial_request()))
      assert {socket, %{"type" => "Connected", "payload" => id}} = open(port, headers, path)
      assert %{"type" => "QueryResult", "revision" => 3} = next_event(socket)

      # The GET's revision is remembered on the same session that handles subsequent POSTs.
      stale = initial_request("UnknownQuery") |> Map.merge(%{connectionId: id, revision: 2})
      assert 200 = post(port, "subscribe", stale, headers)
      refute_event(socket)
    end

    test "an unauthorized query sends Unauthorized after Connected, without data", %{port: port} do
      path =
        initial_path(encode(initial_request("ArcFixtures.Authors.Listing.Authors.SecretAuthors")))

      assert {socket, %{"type" => "Connected", "supportsSingleRequestSubscribe" => true}} =
               open(port, principal("alice"), path)

      assert %{"type" => "Unauthorized", "queryId" => "first", "revision" => 3} =
               unauthorized = next_event(socket)

      refute Map.has_key?(unauthorized, "payload")
      refute_event(socket)
    end

    test "closing the stream stops the initial subscription", %{port: port} do
      json = Jason.encode!(initial_request())
      encoded = Base.url_encode64(String.pad_trailing(json, 3072))
      assert byte_size(encoded) == 4096
      {socket, %{"type" => "Connected"}} = open(port, [], initial_path(encoded))
      assert %{"type" => "QueryResult"} = next_event(socket)

      watchers = Cratis.Arc.Notifier.registry(ArcFixtures.App)
      assert [{pid, _}] = Registry.lookup(watchers, "authors")
      monitor = Process.monitor(pid)

      :ok = :inet.setopts(socket, linger: {true, 0})
      :ok = :gen_tcp.close(socket)
      Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")

      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 3_000
    end

    test "a plain GET still advertises the capability and accepts legacy control POSTs", %{
      port: port
    } do
      assert {socket,
              %{"type" => "Connected", "payload" => id, "supportsSingleRequestSubscribe" => true}} =
               open(port, [{"origin", "https://untrusted.example"}])

      assert 200 = post(port, "subscribe", Map.put(initial_request(), :connectionId, id))
      assert %{"type" => "QueryResult", "queryId" => "first"} = next_event(socket)
      assert 200 = post(port, "unsubscribe", %{connectionId: id, queryId: "first", revision: 4})
    end
  end

  test "an unknown connection is a 404 and a malformed body a 400", %{port: port} do
    request = %{queryName: @query}

    assert 404 =
             post(port, "subscribe", %{connectionId: "nope", queryId: "q", request: request})

    assert 404 = post(port, "unsubscribe", %{connectionId: "nope", queryId: "q"})
    assert 400 = post(port, "subscribe", %{queryId: "q", request: request})
    assert 400 = post(port, "subscribe", %{connectionId: "x", queryId: "q"})
    assert 400 = post(port, "unsubscribe", %{connectionId: "x"})
  end

  test "only the caller that opened the stream can control it", %{port: port} do
    {ref, %{"payload" => id}} = open(port, principal("alice"))
    request = %{queryName: @query}
    body = %{connectionId: id, queryId: "q1", revision: 1, request: request}

    assert 404 = post(port, "subscribe", body, principal("mallory"))
    assert 404 = post(port, "subscribe", body)
    assert 200 = post(port, "subscribe", body, principal("alice"))

    assert %{"type" => "QueryResult", "queryId" => "q1", "revision" => 1} =
             result = next_event(ref)

    assert length(result["payload"]["data"]) == 2
  end

  test "results are pushed after a notification, and an unsubscribe stops them", %{port: port} do
    {ref, %{"payload" => id}} = open(port)
    request = %{queryName: @query, transferMode: "full"}

    assert 200 = post(port, "subscribe", %{connectionId: id, queryId: "q1", request: request})
    assert %{"type" => "QueryResult"} = next_event(ref)

    ArcFixtures.Store.put(
      ArcFixtures.Store.all() ++ [%ArcFixtures.Authors.Author{id: "c", name: "Cy"}]
    )

    Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")

    assert %{"queryId" => "q1", "payload" => %{"data" => data}} = next_event(ref)
    assert length(data) == 3

    assert 200 = post(port, "unsubscribe", %{connectionId: id, queryId: "q1"})
    Process.sleep(50)
    Cratis.Arc.Notifier.notify(ArcFixtures.App, "authors")
    refute_event(ref)
  end

  test "an unknown query is reported on the stream for that queryId", %{port: port} do
    {ref, %{"payload" => id}} = open(port)

    assert 200 =
             post(port, "subscribe", %{
               connectionId: id,
               queryId: "bad",
               request: %{queryName: "Nope"}
             })

    assert %{"type" => "Error", "queryId" => "bad"} = next_event(ref)
  end

  test "a stale revision is ignored and an unsubscribe tombstone beats a delayed subscribe",
       %{port: port} do
    {ref, %{"payload" => id}} = open(port)
    request = %{queryName: @query, transferMode: "full"}

    assert 200 = post(port, "unsubscribe", %{connectionId: id, queryId: "q", revision: 5})

    assert 200 =
             post(port, "subscribe", %{
               connectionId: id,
               queryId: "q",
               revision: 4,
               request: request
             })

    refute_event(ref)

    assert 400 =
             post(port, "subscribe", %{
               connectionId: id,
               queryId: "q",
               revision: 0,
               request: request
             })
  end

  test "a subscription's tenant comes from its own control request", %{port: port} do
    {ref, %{"payload" => id}} = open(port)

    assert 200 =
             post(
               port,
               "subscribe",
               %{connectionId: id, queryId: "q", request: %{queryName: @query}},
               [{"x-cratis-tenant-id", "acme"}]
             )

    assert %{"type" => "QueryResult"} = next_event(ref)
  end
end
