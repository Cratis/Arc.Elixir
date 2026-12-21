# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.CallerIdentityTest do
  # Not async: the application configuration and the Arc supervisor are global.
  use Cratis.Arc.Test.Case,
    application: ArcCaller.App,
    configure: true,
    observable: true

  import Plug.Test
  import Plug.Conn

  alias Cratis.Arc.{Context, Descriptor, Principal, QueryResult}
  alias Cratis.Arc.Plug.{DirectSocket, HubSession}

  defmodule Host do
    use Plug.Builder
    plug(:as_user)
    plug(Cratis.Arc.Plug, application: ArcCaller.App)
    plug(:not_found)

    # Builds the caller from test headers, so a real socket can carry an identity.
    def as_user(conn, _) do
      case get_req_header(conn, "x-test-sub") do
        [sub] ->
          assign(conn, :arc_principal, Principal.new("not-sub", "Tess", claims: %{"sub" => sub}))

        [] ->
          conn
      end
    end

    def not_found(conn, _), do: conn |> send_resp(404, "") |> halt()
  end

  @spoofs ["CALLERID", "userId", "user_id", "USER_ID", "UserId"]

  setup do
    # A subscription a previous spec left running must not report into this one.
    # (a socket of that spec may still be starting one, so settle before judging)
    stop_subscriptions()
    Process.sleep(100)
    stop_subscriptions()
    Process.register(self(), :caller_identity_probe)
    on_exit(&stop_subscriptions/0)
    :ok
  end

  defp put_tenancy(app, tenancy) do
    previous = Application.get_env(:cratis_arc, app)
    Application.put_env(:cratis_arc, app, Keyword.merge(previous || [], tenancy: tenancy))
    Cratis.Arc.Application.refresh(app)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cratis_arc, app, previous),
        else: Application.delete_env(:cratis_arc, app)

      Cratis.Arc.Application.refresh(app)
    end)
  end

  defp stop_subscriptions do
    supervisor = ArcCaller.App.Subscriptions

    if Process.whereis(supervisor) do
      for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor),
          do: DynamicSupervisor.terminate_child(supervisor, pid)
    end

    receive do
      {:ran, _} -> stop_subscriptions()
    after
      0 -> :ok
    end
  end

  defp user(sub, claims \\ %{}),
    do: Principal.new("derived-id", "Tess", claims: Map.put(claims, "sub", sub))

  defp route(name) do
    [{d, q}] =
      for d <- Cratis.Arc.Application.artifacts(ArcCaller.App).read_models,
          q <- d.queries,
          q.name == name,
          do: {d, q}

    Descriptor.query_route(d, q, route_prefix: "api", segments_to_skip: 1)
  end

  defp call(conn),
    do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: ArcCaller.App))

  defp get_query(name, query, principal) do
    conn(:get, route(name) <> "?" <> query)
    |> then(&if principal, do: assign(&1, :arc_principal, principal), else: &1)
    |> call()
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp ran? do
    receive do
      {:ran, _} -> true
    after
      100 -> false
    end
  end

  describe "over HTTP" do
    test "an anonymous caller is refused with 403 and the query does not run" do
      conn = get_query(:mine, "category=books", nil)

      assert conn.status == 403
      assert %{"isAuthorized" => false} = body(conn)
      refute ran?()
    end

    test "an unidentified caller gets 403, not 400, when a required argument is missing" do
      conn = get_query(:mine, "", nil)

      assert conn.status == 403
      refute ran?()
    end

    test "an unidentified caller gets 403, not 400, for a malformed paging value" do
      conn = get_query(:mine, "category=books&page=-1", nil)

      assert conn.status == 403
      refute ran?()
    end

    test "an anonymous caller is refused before a malformed query string is decoded" do
      for query <- ["category=%FF", "%FF=1", "category=books&page=%"] do
        assert get_query(:mine, query, nil).status == 403
      end

      refute ran?()
    end

    test "an anonymous caller is refused before the tenant query parameter is decoded" do
      put_tenancy(ArcCaller.App, resolver: :query)

      assert get_query(:mine, "tenantId=%FF", nil).status == 403
      refute ran?()
    end

    test "an anonymous QUERY request is refused without its body being read" do
      conn =
        conn(:query, route(:mine), Jason.encode!(%{"arguments" => %{"category" => "c"}}))
        |> put_req_header("content-type", "application/json")
        |> call()

      assert conn.status == 403
      {_adapter, %{req_body: unread}} = conn.adapter
      assert unread != ""
      refute ran?()
    end

    test "an identified caller still gets 400 for a malformed paging value" do
      assert get_query(:mine, "category=books&page=-1", user("u1")).status == 400
    end

    test "an identified caller still gets 400 for a missing ordinary argument" do
      assert get_query(:mine, "", user("u1")).status == 400
    end

    test "an unidentified caller is refused over a QUERY body that is not valid" do
      conn =
        conn(:query, route(:mine), Jason.encode!(%{"arguments" => "nope"}))
        |> put_req_header("content-type", "application/json")
        |> call()

      assert conn.status == 403
    end

    test "a principal without a sub claim is refused, whatever its id is" do
      principal = Principal.new("has-an-id", "Tess", claims: %{"oid" => "x"})
      conn = get_query(:mine, "category=books", principal)

      assert conn.status == 403
      refute ran?()
    end

    test "a sub claim on a principal that is not authenticated is refused" do
      principal = %{user("u1") | authenticated?: false}

      assert get_query(:mine, "category=books", principal).status == 403
      refute ran?()
    end

    for blank <- ["", "   ", "\t\n"] do
      test "a blank sub claim #{inspect(blank)} counts as missing" do
        assert get_query(:mine, "category=books", user(unquote(blank))).status == 403
        refute ran?()
      end
    end

    test "the sub claim is injected exactly as it is, and the first value of a list is used" do
      assert [%{"id" => "  padded "}] =
               get_query(:mine, "category=c", user("  padded ")) |> body() |> Map.fetch!("data")

      assert [%{"id" => "first"}] =
               get_query(:mine, "category=c", user(["first", "second"]))
               |> body()
               |> Map.fetch!("data")
    end

    test "only the acting principal's own claims count, never the actor's" do
      acting = %{Principal.new("x", "Rep", claims: %{}) | actor: user("actor-sub")}

      assert get_query(:mine, "category=c", acting).status == 403

      represented = %{user("user-sub") | actor: user("actor-sub")}

      assert [%{"id" => "user-sub"}] =
               get_query(:mine, "category=c", represented) |> body() |> Map.fetch!("data")
    end

    for spoof <- @spoofs do
      test "a request value named #{spoof} is dropped and the authenticated id is used" do
        conn =
          get_query(
            :mine,
            "#{unquote(spoof)}=spoofed-id&category=allowed",
            user("authenticated-id")
          )

        assert conn.status == 200
        assert [%{"id" => "authenticated-id", "name" => "allowed"}] = body(conn)["data"]
        assert_receive {:ran, args}
        assert args == %{user_id: "authenticated-id", category: "allowed"}
      end
    end

    test "a spoof in a QUERY body is dropped as well" do
      conn =
        conn(
          :query,
          route(:mine),
          Jason.encode!(%{
            "arguments" => %{"CALLERID" => "x", "userId" => "y", "category" => "c"}
          })
        )
        |> put_req_header("content-type", "application/json")
        |> assign(:arc_principal, user("authenticated-id"))
        |> call()

      assert [%{"id" => "authenticated-id"}] = body(conn)["data"]
    end

    test "a spoof does not rescue an unidentified caller" do
      assert get_query(:mine, "userId=spoofed-id&category=c", nil).status == 403
      refute ran?()
    end

    test "the user name is the preferred_username claim" do
      principal = user("u1", %{"preferred_username" => "tess@example.com"})
      conn = get_query(:named, "UserName=spoofed", principal)

      assert [%{"name" => "tess@example.com"}] = body(conn)["data"]
    end

    test "the user name falls back to the principal name, also when the claim is blank" do
      for claims <- [%{}, %{"preferred_username" => "  "}] do
        conn = get_query(:named, "", user("u1", claims))
        assert [%{"name" => "Tess"}] = body(conn)["data"]
      end
    end

    test "the user name of an anonymous caller is refused" do
      assert get_query(:named, "", nil).status == 403
      refute ran?()
    end
  end

  describe "through the application API" do
    test "an anonymous caller is not authorized and the query does not run", %{arc: arc} do
      result = Cratis.Arc.query(arc.application, ArcCaller.Orders.Mine, :mine, %{category: "c"})

      refute result.authorized?
      refute ran?()
    end

    test "a spoof is dropped before the query sees the arguments", %{arc: arc} do
      result =
        Cratis.Arc.query(
          arc.application,
          ArcCaller.Orders.Mine,
          :mine,
          %{user_id: "spoofed", category: "c"},
          principal: user("authenticated-id")
        )

      assert QueryResult.success?(result)
      assert_receive {:ran, %{user_id: "authenticated-id"} = args}
      assert Map.keys(args) |> Enum.sort() == [:category, :user_id]
    end
  end

  describe "over Server-Sent Events" do
    setup do
      {:ok, server} = Bandit.start_link(plug: Host, port: 0, ip: :loopback)
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      %{port: port}
    end

    defp open(port, query, headers) do
      {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])

      lines =
        [
          "GET #{route(:live_mine)}?#{query} HTTP/1.1",
          "host: localhost",
          "accept: text/event-stream"
        ] ++
          for({k, v} <- headers, do: "#{k}: #{v}")

      :ok = :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n")
      on_exit(fn -> :gen_tcp.close(socket) end)
      socket
    end

    defp read(socket, until, acc \\ "") do
      if acc =~ until do
        acc
      else
        case :gen_tcp.recv(socket, 0, 3_000) do
          {:ok, data} -> read(socket, until, acc <> data)
          {:error, _} -> acc
        end
      end
    end

    test "an anonymous subscription is refused with 403 before the stream opens", %{port: port} do
      response = port |> open("", []) |> read("\r\n\r\n")

      assert response =~ "HTTP/1.1 403"
      refute response =~ "text/event-stream"
      refute ran?()
    end

    test "a malformed paging value does not turn the refusal into 400", %{port: port} do
      assert port |> open("page=-1", []) |> read("\r\n\r\n") =~ "HTTP/1.1 403"
    end

    test "an identified subscription gets the authenticated id, not a spoofed one", %{port: port} do
      response =
        port
        |> open("CALLERID=spoofed-id&category=allowed", [{"x-test-sub", "authenticated-id"}])
        |> read("\"authenticated-id\"")

      assert response =~ "HTTP/1.1 200"
      assert response =~ "authenticated-id"
      refute response =~ "spoofed-id"
      assert_receive {:ran, args}
      assert args == %{user_id: "authenticated-id", category: "allowed"}
    end
  end

  describe "over a direct WebSocket" do
    setup do
      {:ok, server} = Bandit.start_link(plug: Host, port: 0, ip: :loopback)
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      %{port: port}
    end

    defp handshake(port, headers) do
      {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])

      lines =
        [
          "GET #{route(:live_mine)} HTTP/1.1",
          "host: localhost",
          "connection: upgrade",
          "upgrade: websocket",
          "sec-websocket-version: 13",
          "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ=="
        ] ++ for({k, v} <- headers, do: "#{k}: #{v}")

      :ok = :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n")
      on_exit(fn -> :gen_tcp.close(socket) end)
      read(socket, "\r\n\r\n")
    end

    test "an anonymous handshake is refused with 403", %{port: port} do
      assert handshake(port, []) =~ "HTTP/1.1 403"
      refute ran?()
    end

    @tag capture_log: true
    test "an identified handshake is accepted", %{port: port} do
      assert handshake(port, [{"x-test-sub", "authenticated-id"}]) =~ "HTTP/1.1 101"
    end

    test "the socket delivers the authenticated id" do
      {descriptor, query} = lookup(:live_mine)
      ctx = %Context{application: ArcCaller.App, principal: user("authenticated-id")}

      assert {:ok, state} =
               DirectSocket.init(%{
                 app: ArcCaller.App,
                 descriptor: descriptor,
                 query: query,
                 ctx: ctx
               })

      assert_receive {:arc_query_result, :direct, result}

      assert {:push, {:text, json}, _} =
               DirectSocket.handle_info({:arc_query_result, :direct, result}, state)

      assert %{"type" => "Data", "data" => %{"data" => [%{"id" => "authenticated-id"}]}} =
               Jason.decode!(json)
    end

    test "the socket reports an anonymous caller as not authorized" do
      {descriptor, query} = lookup(:live_mine)
      ctx = %Context{application: ArcCaller.App}

      assert {:ok, state} =
               DirectSocket.init(%{
                 app: ArcCaller.App,
                 descriptor: descriptor,
                 query: query,
                 ctx: ctx
               })

      assert_receive {:arc_query_result, :direct, result}

      assert {:push, {:text, json}, _} =
               DirectSocket.handle_info({:arc_query_result, :direct, result}, state)

      assert %{"data" => %{"isAuthorized" => false}} = Jason.decode!(json)
      refute ran?()
    end
  end

  describe "over the multiplexed hub" do
    defp lookup(name) do
      [pair] =
        for d <- Cratis.Arc.Application.artifacts(ArcCaller.App).read_models,
            q <- d.queries,
            q.name == name,
            do: {d, q}

      pair
    end

    defp subscribe(principal, arguments, extra \\ %{}) do
      ctx = %Context{application: ArcCaller.App, principal: principal}
      {descriptor, query} = lookup(:live_mine)

      request =
        Map.merge(
          %{"queryName" => Descriptor.query_name(descriptor, query), "arguments" => arguments},
          extra
        )

      HubSession.handle(HubSession.new(ArcCaller.App, ctx), %{
        "type" => "Subscribe",
        "queryId" => "q",
        "revision" => 1,
        "payload" => request
      })
    end

    test "an anonymous subscription is answered Unauthorized and the query does not run" do
      {[message], _state} = subscribe(%Principal{}, %{})

      assert %{"type" => "Unauthorized", "queryId" => "q", "revision" => 1} =
               Jason.decode!(message)

      refute ran?()
    end

    test "an anonymous subscription is Unauthorized whatever its paging and sorting keys say" do
      extra = %{"page" => "not-a-page", "pageSize" => -4, "sortBy" => %{}, "sortDirection" => 7}
      {[message], state} = subscribe(%Principal{}, %{}, extra)

      assert %{"type" => "Unauthorized"} = Jason.decode!(message)
      assert state.subscriptions == %{}
      refute ran?()
    end

    test "a spoofed value is dropped and the authenticated id is used" do
      {[], state} =
        subscribe(user("authenticated-id"), %{"CALLERID" => "spoofed-id", "category" => "c"})

      assert_receive {:arc_query_result, "q", result}
      {[message], _state} = HubSession.result(state, "q", result)

      assert %{"type" => "QueryResult", "payload" => %{"data" => [%{"id" => "authenticated-id"}]}} =
               Jason.decode!(message)

      assert_receive {:ran, %{user_id: "authenticated-id"}}
    end
  end

  describe "before availability is decided" do
    alias Cratis.Arc.Availability.Memory

    setup do
      start_supervised!({ArcCallerAvail.App, []})
      start_supervised!({Memory, app: ArcCallerAvail.App})
      Memory.grant(:system, "Admin")
      # The availability condition cannot be decided: an identified caller gets a retryable 503.
      Process.put(:vessel, :fail)
      on_exit(fn -> Process.delete(:vessel) end)
      :ok
    end

    defp mine(principal),
      do:
        Cratis.Arc.query(ArcCallerAvail.App, ArcCallerAvail.Fleet.Mine, :mine, %{},
          principal: principal,
          tenant: "acme"
        )

    test "a caller without a sub is not authorized, not told to retry" do
      result = mine(Principal.new("has-an-id", "Tess"))

      refute result.authorized?
      assert QueryResult.status(result) == 403
    end

    @tag capture_log: true
    test "an identified caller still meets the unavailable decision" do
      result = mine(user("u1"))

      assert result.retryable?
      assert QueryResult.status(result) == 503
    end
  end

  describe "what clients can see" do
    test "the structure listing offers no caller-identity argument", %{arc: _arc} do
      conn =
        conn(:get, "/.cratis/queries")
        |> assign(:arc_principal, user("u1"))
        |> call()

      assert conn.status == 200
      mine = Enum.find(body(conn), &(&1["name"] == "Mine"))
      assert mine
      encoded = Jason.encode!(mine["argumentsSchema"])
      assert encoded =~ "category"
      refute encoded =~ "userId"
      refute encoded =~ "user_id"
    end

    test "generated proxies carry no caller-identity parameter" do
      artifacts = Cratis.Arc.ProxyGenerator.render(ArcCaller.App)
      assert Enum.any?(artifacts, &(&1.body =~ "category"))

      for artifact <- artifacts do
        refute artifact.body =~ "userId"
        refute artifact.body =~ "user_id"
        refute artifact.body =~ "userName"
      end
    end

    test "the descriptor lists the parameter as caller identity, not as an argument" do
      {_descriptor, query} = lookup(:mine)

      assert query.caller_identity == [user_id: :id]
      assert Enum.map(query.params, & &1.name) == [:category]
    end
  end

  describe "declaring a caller-identity parameter" do
    defp compile(params) do
      name = "ArcCaller.Declared#{System.unique_integer([:positive])}"

      Code.compile_string("""
      defmodule #{name} do
        use Cratis.Arc.ReadModel, model: ArcFixtures.Authors.Author
        @marker_with_options {{:caller_identity, :id}, optional: true}
        def marker, do: @marker_with_options
        query :bad, params: #{params} do
          {:ok, []}
        end
      end
      """)
    end

    test "a documentation string that mentions caller_identity is not a marker" do
      compile(~s([a: {:string, doc: "never a caller_identity parameter"}]))
    end

    test "accepts the id and the user name" do
      compile("[a: {:caller_identity, :id}]")
      compile("[b: {:caller_identity, :user_name}]")
    end

    for {label, params} <- [
          {"an unknown part", "[a: {:caller_identity, :email}]"},
          {"a bare marker", "[a: :caller_identity]"},
          {"an optional marker", "[a: {{:caller_identity, :id}, optional: true}]"},
          {"a marker with options", "[a: {:caller_identity, :id, optional: true}]"},
          {"a marker in a list", "[a: {:list, {:caller_identity, :id}}]"},
          {"a nested marker", "[a: {:list, {:optional, {:caller_identity, :id}}}]"},
          {"a paging key", "[page: {:caller_identity, :id}]"},
          {"a sorting key in camelCase", "[sort_by: {:caller_identity, :id}]"},
          {"a four-element marker", "[a: {:caller_identity, :id, :x, :y}]"},
          {"a marker deep inside a type",
           "[a: {:x, [{:y, %{k: {1, {2, [{:caller_identity, :id}]}}}}]}]"},
          {"a marker from an attribute", "[a: @marker_with_options]"},
          {"the culture hint", "[_cratisUiCulture: {:caller_identity, :id}]"},
          {"the culture hint in lower case", "[_cratisuiculture: {:caller_identity, :id}]"},
          {"a paging key in upper case", "[pageSize: {:caller_identity, :id}]"},
          {"a repeated params option", "[a: :string], params: [a: {:caller_identity, :id}]"},
          {"a name also declared as an argument", "[a: :string, a: {:caller_identity, :id}]"},
          {"a camelCase twin of an argument",
           "[user_id: :string, userId: {:caller_identity, :id}]"},
          {"a caller-identity name declared twice",
           "[a: {:caller_identity, :id}, a: {:caller_identity, :user_name}]"},
          {"a wait key", "[wait_for_first_result: {:caller_identity, :id}]"},
          {"an argument declared twice beside a caller identity",
           "[a: {:caller_identity, :id}, category: :string, category: :integer]"}
        ] do
      test "refuses #{label} at compile time, naming the parameter" do
        error = assert_raise CompileError, fn -> compile(unquote(params)) end
        assert error.description =~ "caller identity"
        assert error.description =~ ":bad"
      end
    end

    for {label, tenancy} <- [
          {"the query resolver", [resolver: :query]},
          {"a header resolver", [resolver: :header]},
          {"no tenancy configuration", []}
        ] do
      test "refuses a name that collides with the tenant query parameter at registration with #{label}" do
        previous = Application.get_env(:cratis_arc, ArcCaller.TenantApp)

        on_exit(fn ->
          if previous,
            do: Application.put_env(:cratis_arc, ArcCaller.TenantApp, previous),
            else: Application.delete_env(:cratis_arc, ArcCaller.TenantApp)
        end)

        Application.put_env(:cratis_arc, ArcCaller.TenantApp, tenancy: unquote(tenancy))

        assert_raise ArgumentError, ~r/tenant query parameter/, fn ->
          Cratis.Arc.Application.refresh(ArcCaller.TenantApp)
        end
      end
    end
  end
end
