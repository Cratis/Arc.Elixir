# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.RehearsalsTest do
  # Application configuration and the in-memory availability store are global, so these specs are not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias ArcFixtures.Forwarding, as: F
  alias Cratis.Arc.Availability.{Memory, Overrides}
  alias Cratis.Arc.{Principal, Rehearsals}
  alias Cratis.Arc.Rehearsals.{Context, Duplicate, InvalidName, Rehearsal}

  @app ArcRehearsals.App

  setup do
    previous = Application.get_env(:cratis_arc, @app)
    :persistent_term.put({ArcRehearsals.Audit, :listener}, self())

    on_exit(fn ->
      :persistent_term.erase({ArcRehearsals.Audit, :listener})

      if previous,
        do: Application.put_env(:cratis_arc, @app, previous),
        else: Application.delete_env(:cratis_arc, @app)

      Cratis.Arc.Application.refresh(@app)
    end)

    :ok
  end

  defp start(opts) do
    Application.put_env(:cratis_arc, @app, Keyword.merge([audit: ArcRehearsals.Audit], opts))
    start_supervised!({@app, []})
    start_supervised!({Memory, app: @app})
    :ok
  end

  defp call(conn), do: Cratis.Arc.Plug.call(conn, Cratis.Arc.Plug.init(application: @app))

  # The specs log at :error only; this lowers the level while a function runs and captures what it logs.
  defp logged(level, fun, opts \\ []) do
    previous = Logger.level()
    Logger.configure(level: level)

    try do
      capture_log(Keyword.put(opts, :level, level), fun)
    after
      Logger.configure(level: previous)
    end
  end

  defp as(conn, principal), do: assign(conn, :arc_principal, principal)
  defp tester, do: Principal.new("t", "Tess", roles: ["tester"])
  defp visitor, do: Principal.new("v", "Vic")

  defp in_rehearsal(conn, name), do: put_req_header(conn, "x-cratis-rehearsal", name)

  defp me(conn) do
    conn = conn |> Map.put(:method, "GET") |> call()
    {conn.status, if(conn.status == 200, do: Jason.decode!(conn.resp_body))}
  end

  defp me_conn, do: conn(:get, "/.cratis/me")

  defp dock(rehearsal),
    do:
      Cratis.Arc.execute(
        @app,
        {ArcAvail.Fleet.Gated.Dock, %{"vesselId" => "v"}},
        principal: Principal.new("u", "U"),
        tenant: "acme",
        rehearsal: rehearsal
      )

  defp vessels(rehearsal),
    do: Cratis.Arc.query(@app, ArcAvail.Fleet.Plain.Vessels, :all, %{}, rehearsal: rehearsal)

  describe "declaring" do
    test "a name starts with a letter followed by up to 31 letters, digits or dashes" do
      assert Rehearsals.valid_name?("Staging")
      assert Rehearsals.valid_name?("a")
      assert Rehearsals.valid_name?("Partner-Sandbox-2")
      assert Rehearsals.valid_name?("A" <> String.duplicate("b", 31))
      refute Rehearsals.valid_name?("A" <> String.duplicate("b", 32))
      refute Rehearsals.valid_name?("2fast")
      refute Rehearsals.valid_name?("-staging")
      refute Rehearsals.valid_name?("stag ing")
      refute Rehearsals.valid_name?("staging~x")
      refute Rehearsals.valid_name?("")
      refute Rehearsals.valid_name?(nil)
    end

    test "Production and Main are reserved, without regard to case" do
      for name <- ["Production", "production", "MAIN", "Main"],
          do: refute(Rehearsals.valid_name?(name))
    end

    test "an invalid or reserved name is refused" do
      assert_raise InvalidName, ~r/'2fast' cannot name a rehearsal/, fn ->
        Rehearsals.build!([[name: "2fast"]])
      end

      assert_raise InvalidName, fn -> Rehearsals.build!([[name: "Production"]]) end
      assert_raise InvalidName, fn -> Rehearsals.build!([[description: "no name"]]) end
    end

    test "a name is declared once, without regard to case" do
      assert_raise Duplicate, ~r/'staging' is declared more than once/, fn ->
        Rehearsals.build!([[name: "Staging"], [name: "staging"]])
      end
    end

    test "grants and suspends are trimmed and de-duplicated, and the rehearsals sorted by name" do
      assert [%Rehearsal{name: "Demo"}, staging] =
               Rehearsals.build!([
                 %{
                   name: :Staging,
                   description: "Sandbox",
                   grants: [" Preview", "Preview", ""],
                   suspends: ["/Payments/Settlement/", "Payments/Settlement"]
                 },
                 [name: "Demo"]
               ])

      assert staging == %Rehearsal{
               name: "Staging",
               description: "Sandbox",
               grants: ["Preview"],
               suspends: ["Payments/Settlement"]
             }

      assert Rehearsal.physical_name(staging) == "staging"
    end

    test "gates, overrides and the merge setting are declared on the rehearsal" do
      definition = ArcAvail.Fleet.Vessels.Availability.__availability__()

      [staging] =
        Rehearsals.build!(
          [
            [
              name: "Staging",
              available: [for: ["Admin", "Plus"]],
              authorize: "testers",
              overrides: [permission: "widen", available: [[for: "Admin"], [not: "Preview"]]],
              chronicle: [allow_merge: true]
            ]
          ],
          policies: [testers: ArcRehearsals.TestersPolicy],
          availability: definition
        )

      assert staging.availability == %{
               "kind" => "any",
               "items" => [
                 %{"kind" => "for", "audience" => "Admin"},
                 %{"kind" => "for", "audience" => "Plus"}
               ]
             }

      assert staging.authorization.policy == :testers
      assert staging.overrides.permission == :widen
      assert staging.overrides.authorization == nil
      assert staging.overrides.availability["kind"] == "all"
      assert staging.allow_merge
      assert Rehearsal.gated?(staging)

      [demo] = Rehearsals.build!([[name: "Demo"]])
      refute demo.allow_merge
      refute Rehearsal.gated?(demo)
      assert demo.overrides == %Rehearsals.Overrides{}
    end

    test "a declaration naming what the application does not have is refused" do
      definition = ArcAvail.Fleet.Vessels.Availability.__availability__()
      opts = [policies: [testers: ArcRehearsals.TestersPolicy], availability: definition]
      build = fn declaration -> Rehearsals.build!([[name: "Staging"] ++ declaration], opts) end

      assert_raise ArgumentError,
                   ~r/policy :nobody, which the application does not register/,
                   fn ->
                     build.(authorize: :nobody)
                   end

      assert_raise ArgumentError, ~r/audience 'Gold', which the availability definition/, fn ->
        build.(available: [for: "Gold"])
      end

      assert_raise ArgumentError, ~r/block 'Nope'/, fn -> build.(available: [with: "Nope"]) end

      assert_raise ArgumentError, ~r/configures no availability/, fn ->
        Rehearsals.build!([[name: "Staging", available: [for: "Admin"]]], availability: nil)
      end

      assert_raise ArgumentError, ~r/need a permission/, fn ->
        build.(overrides: [authorize: :testers])
      end

      assert_raise ArgumentError, ~r/unknown key :roles/, fn -> build.(roles: ["tester"]) end

      assert_raise ArgumentError, ~r/unknown chronicle key/, fn ->
        build.(chronicle: [merge: true])
      end
    end

    test "the application refuses to start with an invalid declaration" do
      Application.put_env(:cratis_arc, @app, rehearsals: [[name: "Main"]])
      assert_raise InvalidName, fn -> Cratis.Arc.Application.refresh(@app) end
    end

    test "code enters a declared rehearsal by name, without regard to case" do
      start([])
      ctx = Cratis.Arc.context(@app, rehearsal: "staging")
      assert Rehearsals.name(ctx) == "Staging"
      assert Rehearsals.current(ctx).trust == :scope
      assert Rehearsals.name(Cratis.Arc.context(@app)) == nil

      assert_raise ArgumentError, ~r/does not declare the rehearsal "Nope"/, fn ->
        Cratis.Arc.context(@app, rehearsal: "Nope")
      end
    end
  end

  describe "the preset of a rehearsal" do
    setup do: start([])

    test "grants its audiences on top of the real grants" do
      refute dock(nil).authorized?
      assert dock("Staging").authorized?
      refute dock("Demo").authorized?
    end

    test "suspends its parts, and the suspension is never overridden" do
      assert vessels(nil).authorized?

      refused = vessels("Staging")
      refute refused.authorized?

      overriding = %Context{
        Rehearsals.enter(@app, "Staging")
        | overrides: "v1",
          permission: :widen,
          availability: %Overrides{enabled_paths: ["Fleet"]}
      }

      refute vessels(overriding).authorized?
    end

    test "sources grant and suspend for one rehearsal" do
      Memory.grant({:rehearsal, "demo"}, "Plus")
      assert dock("Demo").authorized?
      refute dock(nil).authorized?

      Memory.suspend_in("Demo", "Fleet/Gated")
      assert dock("Demo").authorization_failure_reason == "Suspended"
      Memory.resume_in("Demo", "Fleet/Gated")
      assert dock("Demo").authorized?
    end

    test "the observable answer of what is unavailable follows the rehearsal" do
      {:ok, production} = Cratis.Arc.Availability.unavailable(Cratis.Arc.context(@app))

      {:ok, staging} =
        Cratis.Arc.Availability.unavailable(Cratis.Arc.context(@app, rehearsal: "Staging"))

      assert Enum.any?(production, &(&1["name"] == "ArcAvail.Fleet.Gated.Dock"))
      refute Enum.any?(staging, &(&1["name"] == "ArcAvail.Fleet.Gated.Dock"))

      assert Enum.any?(
               staging,
               &(&1["name"] == "ArcAvail.Fleet.Plain.Vessels.All" and &1["reason"] == "Suspended")
             )
    end
  end

  describe "configuring a development host" do
    test "the removed automatic mode points to the explicit opt-in" do
      Application.put_env(:cratis_arc, @app, development_host: :auto)

      assert_raise ArgumentError, ~r/development_host: true.*config\/dev\.exs/, fn ->
        @app.config()
      end
    end

    for {enabled, warning_count} <- [{false, 0}, {true, 1}] do
      test "development_host: #{enabled} logs #{warning_count} development warnings at startup" do
        startup_log =
          logged(:warning, fn -> start(development_host: unquote(enabled)) end,
            format: "[$level] $message\n"
          )

        assert length(Regex.scan(~r/\[warning\].*development_host: true/, startup_log)) ==
                 unquote(warning_count)

        request_log =
          logged(:warning, fn ->
            assert {200, _} = me_conn() |> as(visitor()) |> me()
          end)

        refute request_log =~ "development_host: true"
      end
    end
  end

  describe "on a development host" do
    setup do: start(development_host: true)

    test "the header is accepted as sent" do
      assert {200, body} = me_conn() |> as(visitor()) |> in_rehearsal("staging") |> me()
      assert body["rehearsal"] == "Staging"
      assert_receive {:audited, %{action: :non_default_context_accepted, detail: "Development"}}
    end

    test "a request without the header runs in production" do
      assert {200, %{"rehearsal" => nil}} = me_conn() |> as(visitor()) |> me()
      refute_receive {:audited, _}
    end

    test "an undeclared rehearsal is refused, never run in production" do
      log =
        logged(:warning, fn ->
          conn = me_conn() |> as(visitor()) |> in_rehearsal("Nope") |> call()
          assert conn.status == 403
          assert Jason.decode!(conn.resp_body) == %{"refusal" => "undeclared"}
          assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
        end)

      assert log =~ "undeclared"
    end

    test "a header sent twice or naming no rehearsal is refused" do
      conn =
        %{
          me_conn()
          | req_headers: [{"x-cratis-rehearsal", "Staging"}, {"x-cratis-rehearsal", "Demo"}]
        }
        |> as(visitor())
        |> call()

      assert conn.status == 403
      assert (me_conn() |> as(visitor()) |> in_rehearsal("Production") |> call()).status == 403
      assert (me_conn() |> as(visitor()) |> in_rehearsal("not a name") |> call()).status == 403
    end

    test "the branch header is never read" do
      conn = me_conn() |> as(visitor()) |> put_req_header("x-cratis-branch", "anything") |> me()
      assert {200, %{"rehearsal" => nil}} = conn
    end

    test "commands run in the rehearsal of the request" do
      conn =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> in_rehearsal("Staging")
        |> call()

      assert conn.status == 200
    end

    test "the caller may widen availability" do
      manifest = Cratis.Arc.Application.state(@app).availability.overrides_manifest
      text = Overrides.encode(manifest, %{"audience:Plus" => :on})

      conn =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-cratis-availability-overrides", text)
        |> call()

      assert conn.status == 200
      assert_receive {:audited, %{action: :availability_overrides_used, detail: "widen"}}
    end

    test "/.cratis/me reports everything selectable" do
      assert {200, body} = me_conn() |> as(visitor()) |> me()

      assert body["switching"] == %{
               "tenant" => "selectable",
               "rehearsal" => "selectable",
               "user" => "selectable",
               "overrides" => "widen"
             }
    end
  end

  describe "expecting a rehearsal" do
    @expected_rehearsal "x-cratis-expected-rehearsal"
    @correlation "22222222-2222-4222-8222-222222222222"

    for {expected, selected, effective} <- [
          {" \t sTaGiNg \t ", "staging", "Staging"},
          {"production", nil, nil}
        ] do
      test "a request runs when it expects #{effective || "production"}" do
        start(development_host: unquote(selected != nil))

        request =
          me_conn()
          |> as(visitor())
          |> put_req_header(@expected_rehearsal, unquote(expected))
          |> then(&if(unquote(selected), do: in_rehearsal(&1, unquote(selected)), else: &1))

        assert {200, %{"rehearsal" => unquote(effective)}} = me(request)
      end
    end

    for {claim, selected, values, effective} <- [
          {"another rehearsal", "Staging", ["Demo"], "Staging"},
          {"production within a rehearsal", "Staging", ["production"], "Staging"},
          {"a rehearsal without selecting one", nil, ["Staging"], "production"},
          {"an empty value", nil, [""], "production"},
          {"only whitespace", nil, [" \t "], "production"},
          {"the effective context twice", nil, ["production", "production"], "production"}
        ] do
      test "a command is refused before it runs or is audited when it expects #{claim}" do
        start(development_host: true)
        handler = {__MODULE__, self()}

        :telemetry.attach(
          handler,
          [:arc, :command, :start],
          fn _event, _measurements, metadata, pid -> send(pid, {:command_started, metadata}) end,
          self()
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        request =
          conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
          |> as(visitor())
          |> put_req_header("content-type", "application/json")
          |> put_req_header("x-correlation-id", @correlation)
          |> then(&if(unquote(selected), do: in_rehearsal(&1, unquote(selected)), else: &1))

        headers = Enum.map(unquote(values), &{@expected_rehearsal, &1})
        response = call(%{request | req_headers: headers ++ request.req_headers})

        assert response.status == 409

        assert Jason.decode!(response.resp_body) == %{
                 "refusal" => "rehearsal-mismatch",
                 "effective" => unquote(effective)
               }

        assert get_resp_header(response, "x-correlation-id") == [@correlation]
        refute_received {:command_started, %{correlation_id: @correlation}}
        refute_received {:audited, _}
      end
    end

    test "a refused rehearsal gets its 403 before the expectation is checked" do
      start(development_host: false)

      response =
        me_conn()
        |> as(tester())
        |> in_rehearsal("Staging")
        |> put_req_header(@expected_rehearsal, "Demo")
        |> call()

      assert response.status == 403
      assert Jason.decode!(response.resp_body) == %{"refusal" => "switching-not-allowed"}
      assert_receive {:audited, %{action: :rehearsal_selection_refused, rehearsal: "Staging"}}
    end

    test "the mismatch preserves the refusal's no-store policy" do
      start(switching: [allow_rehearsal_switching: true])

      response =
        conn(:get, "/.cratis/rehearsals/selectable?purpose=select")
        |> as(tester())
        |> put_req_header(@expected_rehearsal, "Staging")
        |> call()

      assert response.status == 409
      assert get_resp_header(response, "cache-control") == ["no-store, private"]
      assert get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
    end

    for {transport, path, headers} <- [
          {"WebSocket", "/.cratis/queries/ws",
           [
             "connection: upgrade",
             "upgrade: websocket",
             "sec-websocket-version: 13",
             "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ=="
           ]},
          {"SSE", "/.cratis/queries/sse", ["accept: text/event-stream"]}
        ] do
      test "the #{transport} handshake is refused before it opens" do
        start([])

        server =
          start_supervised!(
            {Bandit, plug: {Cratis.Arc.Plug, application: @app}, port: 0, ip: :loopback}
          )

        {:ok, {ip, port}} = ThousandIsland.listener_info(server)
        {:ok, socket} = :gen_tcp.connect(ip, port, [:binary, active: false, packet: :http_bin])

        lines = [
          "GET #{unquote(path)} HTTP/1.1",
          "host: localhost",
          "#{@expected_rehearsal}: Staging"
        ]

        :ok = :gen_tcp.send(socket, Enum.join(lines ++ unquote(headers), "\r\n") <> "\r\n\r\n")

        assert {:ok, {:http_response, {1, 1}, 409, _}} = :gen_tcp.recv(socket, 0, 3_000)
      end
    end
  end

  describe "on a production host reached directly" do
    defp refusal(conn), do: {conn.status, Jason.decode!(conn.resp_body)["refusal"]}

    defp admin(principal), do: Memory.grant({:user, principal.id}, "Admin")

    test "Mix dev does not allow rehearsal switching without an explicit opt-in" do
      previous = Mix.env()
      on_exit(fn -> Mix.env(previous) end)
      Mix.env(:dev)

      start([])

      assert me_conn() |> as(tester()) |> in_rehearsal("Demo") |> call() |> refusal() ==
               {403, "switching-not-allowed"}
    end

    test "a rehearsal is refused while switching is not allowed" do
      start(development_host: false)

      log =
        logged(:warning, fn ->
          assert me_conn() |> as(tester()) |> in_rehearsal("Demo") |> call() |> refusal() ==
                   {403, "switching-not-allowed"}
        end)

      assert log =~ "switching_not_allowed"

      assert_receive {:audited,
                      %{
                        action: :rehearsal_selection_refused,
                        subject: "t",
                        rehearsal: "Demo",
                        refusal: "switching-not-allowed"
                      }}
    end

    test "availability decides first, over the caller's production audiences" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])

      assert me_conn() |> as(tester()) |> in_rehearsal("Staging") |> call() |> refusal() ==
               {403, "not-available"}

      assert_receive {:audited, %{action: :rehearsal_selection_refused, refusal: "not-available"}}

      # A rehearsal never grants access to itself: neither its preset nor rehearsal-level grants count.
      Memory.grant({:rehearsal, "staging"}, "Admin")

      assert me_conn() |> as(tester()) |> in_rehearsal("Staging") |> call() |> refusal() ==
               {403, "not-available"}

      admin(tester())

      assert {200, %{"rehearsal" => "Staging"}} =
               me_conn() |> as(tester()) |> in_rehearsal("Staging") |> me()

      assert_receive {:audited,
                      %{action: :non_default_context_accepted, detail: "Policy", subject: "t"}}
    end

    test "authorization decides next, and an anonymous caller is never admitted" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      admin(visitor())

      assert me_conn() |> as(visitor()) |> in_rehearsal("Staging") |> call() |> refusal() ==
               {403, "forbidden"}

      assert me_conn() |> as(visitor()) |> in_rehearsal("Demo") |> call() |> refusal() ==
               {403, "forbidden"}

      assert {200, %{"rehearsal" => "Demo"}} =
               me_conn() |> as(tester()) |> in_rehearsal("Demo") |> me()

      anonymous =
        conn(:post, "/api/fleet/gated/dock", Jason.encode!(%{"vesselId" => "v"}))
        |> put_req_header("content-type", "application/json")
        |> in_rehearsal("Demo")
        |> call()

      assert refusal(anonymous) == {403, "forbidden"}
      refute_receive {:audited, %{subject: nil}}
    end

    test "a rehearsal that declares no gate cannot be selected" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      admin(tester())

      assert me_conn() |> as(tester()) |> in_rehearsal("Sealed") |> call() |> refusal() ==
               {403, "forbidden"}

      assert me_conn() |> as(tester()) |> in_rehearsal("Nope") |> call() |> refusal() ==
               {403, "undeclared"}
    end

    test "a policy of the application decides who may select which rehearsal" do
      start(
        development_host: false,
        switching: [allow_rehearsal_switching: true, policy: ArcRehearsals.TesterPolicy]
      )

      assert {200, %{"rehearsal" => "Staging"}} =
               me_conn() |> as(tester()) |> in_rehearsal("Staging") |> me()

      assert (me_conn() |> as(tester()) |> in_rehearsal("Demo") |> call()).status == 403
      assert (me_conn() |> as(visitor()) |> in_rehearsal("Staging") |> call()).status == 403
    end

    test "overrides apply only inside a rehearsal that allows them for the caller" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      admin(tester())

      manifest = Cratis.Arc.Application.state(@app).availability.overrides_manifest
      text = Overrides.encode(manifest, %{"audience:Plus" => :on, "audience:Admin" => :off})

      model = fn principal, rehearsal ->
        conn(:get, "/.cratis/availability/model")
        |> as(principal)
        |> put_req_header("x-cratis-availability-overrides", text)
        |> then(&if(rehearsal, do: in_rehearsal(&1, rehearsal), else: &1))
        |> call()
        |> Map.get(:resp_body)
        |> Jason.decode!()
        |> Map.get("overrides")
      end

      # Production always runs as declared.
      assert model.(tester(), nil) == Overrides.to_wire(Overrides.none())
      refute_receive {:audited, %{action: :availability_overrides_used}}

      # Staging lets testers narrow.
      assert model.(tester(), "Staging") ==
               Overrides.to_wire(%Overrides{disabled_audiences: ["Admin"]})

      assert_receive {:audited, %{action: :availability_overrides_used, detail: "narrow"}}

      # Demo lets Preview holders widen, and the tester holds no Preview yet.
      assert model.(tester(), "Demo") == Overrides.to_wire(Overrides.none())
      Memory.grant({:user, "t"}, "Preview")

      assert model.(tester(), "Demo") ==
               Overrides.to_wire(%Overrides{
                 enabled_audiences: ["Plus"],
                 disabled_audiences: ["Admin"]
               })
    end

    test "/.cratis/me reports what the caller may switch and the permission it runs with" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      admin(tester())

      assert {200, %{"switching" => production}} = me_conn() |> as(tester()) |> me()

      assert production == %{
               "tenant" => "fixed",
               "rehearsal" => "selectable",
               "user" => "fixed",
               "overrides" => "none"
             }

      assert {200, %{"switching" => %{"overrides" => "narrow"}}} =
               me_conn() |> as(tester()) |> in_rehearsal("Staging") |> me()

      assert {200, %{"switching" => visitor_switching}} = me_conn() |> as(visitor()) |> me()
      assert visitor_switching["rehearsal"] == "not-allowed"
      assert visitor_switching["overrides"] == "none"
    end

    test "an application configured with the legacy switching options starts" do
      for legacy <- [
            [rehearsal_roles: ["tester"]],
            [override_permission: :narrow],
            [override_roles: ["tester"]],
            [rehearsal_roles: "tester", override_permission: :widen, override_roles: ["tester"]]
          ] do
        Application.put_env(:cratis_arc, @app, switching: legacy)
        assert %{} = Cratis.Arc.Application.refresh(@app)
      end
    end
  end

  describe "the rehearsal roles narrow who may select" do
    defp staging_for_tester(roles, host \\ false) do
      for child <- [Memory, @app], do: stop_supervised(child)

      start(
        development_host: host,
        switching: [allow_rehearsal_switching: true, rehearsal_roles: roles]
      )

      admin(tester())
      me_conn() |> as(tester()) |> in_rehearsal("Staging")
    end

    defp listed(principal),
      do: Jason.decode!(selectable("purpose=select", principal).resp_body)["rehearsals"]

    test "a caller who passes the gates and holds a role may select" do
      assert {200, %{"rehearsal" => "Staging"}} =
               ["Ops", "tester"] |> staging_for_tester() |> me()

      assert "Staging" in listed(tester())
    end

    test "a caller who passes the gates and holds no role is forbidden, and the rehearsal is not listed" do
      conn = staging_for_tester(["Ops"])
      assert conn |> call() |> refusal() == {403, "not-permitted"}
      assert_receive {:audited, %{action: :rehearsal_selection_refused, refusal: "not-permitted"}}
      refute "Staging" in listed(tester())

      body = Jason.decode!(selectable("purpose=select&rehearsal=Staging", tester()).resp_body)
      assert body["refusal"] == "not-permitted"
      assert body["overridePermission"] == "none"
    end

    test "a caller with missing or malformed principal roles is refused" do
      start(
        development_host: false,
        rehearsals: [[name: "Staging", authorize: :authenticated]],
        switching: [allow_rehearsal_switching: true, rehearsal_roles: ["tester"]]
      )

      for role_fields <- [
            %{roles: nil},
            %{},
            %{roles: "tester"},
            %{roles: ["tester", :invalid]},
            %{roles: ["tester" | nil]}
          ] do
        current_user = Map.merge(%{id: "t", name: "Tess"}, role_fields)

        assert me_conn()
               |> assign(:current_user, current_user)
               |> in_rehearsal("Staging")
               |> call()
               |> refusal() == {403, "not-permitted"}
      end
    end

    test "roles that are unset, empty or only blanks add no requirement" do
      for roles <- [[], "", " , ", [" ", ""]] do
        assert {200, %{"rehearsal" => "Staging"}} = roles |> staging_for_tester() |> me()
      end

      for child <- [Memory, @app], do: stop_supervised(child)
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      admin(tester())

      assert {200, %{"rehearsal" => "Staging"}} =
               me_conn() |> as(tester()) |> in_rehearsal("Staging") |> me()
    end

    test "roles never open a rehearsal the gates refuse" do
      start(
        development_host: false,
        switching: [allow_rehearsal_switching: true, rehearsal_roles: ["tester"]]
      )

      assert me_conn() |> as(tester()) |> in_rehearsal("Staging") |> call() |> refusal() ==
               {403, "not-available"}
    end

    test "a development host is open to a caller without the role" do
      assert {200, %{"rehearsal" => "Staging"}} = ["Ops"] |> staging_for_tester(true) |> me()
    end

    test "the roles are read from a list or a comma-separated string" do
      for {roles, expected} <- [
            {["Ops", " tester "], 200},
            {" Ops, tester ,", 200},
            {"Ops,,Auditor", 403},
            {["Ops", "Auditor"], 403}
          ] do
        assert (roles |> staging_for_tester() |> call()).status == expected
      end
    end

    test "the legacy override settings grant nothing and warn once" do
      log =
        logged(:warning, fn ->
          start(
            development_host: false,
            switching: [
              allow_rehearsal_switching: true,
              override_permission: :widen,
              override_roles: ["tester"]
            ]
          )
        end)

      assert length(String.split(log, "Deprecated rehearsal override settings are ignored")) == 2

      admin(tester())

      assert Jason.decode!(selectable("purpose=select&rehearsal=Staging", tester()).resp_body)[
               "overridePermission"
             ] == "narrow"

      assert Jason.decode!(selectable("purpose=select&rehearsal=Demo", tester()).resp_body)[
               "overridePermission"
             ] == "none"
    end

    test "an unreadable override permission warns and does not raise" do
      Application.put_env(:cratis_arc, @app, switching: [override_permission: %{"nope" => 1}])

      log = logged(:warning, fn -> Cratis.Arc.Application.refresh(@app) end)
      assert log =~ "Deprecated rehearsal override settings are ignored"
    end

    test "roles written as atoms are read as their names" do
      assert {200, %{"rehearsal" => "Staging"}} = [:Ops, :tester] |> staging_for_tester() |> me()
      assert "Staging" in listed(tester())

      assert [:Ops, :Auditor] |> staging_for_tester() |> call() |> refusal() ==
               {403, "not-permitted"}

      refute "Staging" in listed(tester())
    end

    test "a role is matched exactly, as authorization does" do
      assert ["Tester"] |> staging_for_tester() |> call() |> refusal() == {403, "not-permitted"}
    end

    test "malformed rehearsal roles stop the application from starting" do
      for malformed <- [42, %{"a" => 1}, ["Ops", 1], [nil], [true], [[:a]], true, 1.5, {:a}] do
        Application.put_env(:cratis_arc, @app, switching: [rehearsal_roles: malformed])

        assert_raise ArgumentError, ~r/rehearsal_roles/, fn ->
          Cratis.Arc.Application.refresh(@app)
        end
      end
    end

    test "an unset option is no requirement and no warning" do
      for switching <- [
            [rehearsal_roles: nil],
            [override_permission: nil],
            [override_roles: nil],
            [rehearsal_roles: nil, override_permission: nil, override_roles: nil]
          ] do
        Application.put_env(:cratis_arc, @app, switching: switching)
        log = logged(:warning, fn -> Cratis.Arc.Application.refresh(@app) end)
        refute log =~ "Deprecated rehearsal override settings"
      end

      assert {200, %{"rehearsal" => "Staging"}} = nil |> staging_for_tester() |> me()
    end

    test "malformed override settings never raise and warn once" do
      for switching <- [
            [override_permission: 42],
            [override_permission: "sideways"],
            [override_permission: %{}],
            [override_roles: 42],
            [override_roles: %{"a" => 1}],
            [override_roles: [1, nil]]
          ] do
        Application.put_env(:cratis_arc, @app, switching: switching)
        log = logged(:warning, fn -> Cratis.Arc.Application.refresh(@app) end)

        assert length(String.split(log, "Deprecated rehearsal override settings are ignored")) ==
                 2
      end
    end

    test "a malformed stored option refuses closed, in a selection and in the list" do
      conn = staging_for_tester(["tester"])
      state = Cratis.Arc.Application.state(@app)

      for malformed <- [42, %{"a" => 1}, ["tester", 1]] do
        switching = Keyword.put(state.config[:switching], :rehearsal_roles, malformed)
        config = Keyword.put(state.config, :switching, switching)
        :persistent_term.put({Cratis.Arc.Application, @app}, %{state | config: config})

        log =
          logged(:warning, fn -> assert conn |> call() |> refusal() == {403, "not-permitted"} end)

        assert log =~ "rehearsal_roles"
        refute "Staging" in listed(tester())
      end
    end

    test "an improper list or invalid UTF-8 in rehearsal roles stops the application from starting" do
      for malformed <- [["tester" | :bad_tail], "tester," <> <<255>>, ["tester", <<255>>]] do
        Application.put_env(:cratis_arc, @app, switching: [rehearsal_roles: malformed])

        assert_raise ArgumentError, ~r/rehearsal_roles/, fn ->
          Cratis.Arc.Application.refresh(@app)
        end
      end
    end

    test "an improper list or invalid UTF-8 stored as rehearsal roles refuses closed" do
      conn = staging_for_tester(["tester"])
      state = Cratis.Arc.Application.state(@app)

      for malformed <- [["tester" | :bad_tail], "tester," <> <<255>>, ["tester", <<255>>]] do
        switching = Keyword.put(state.config[:switching], :rehearsal_roles, malformed)
        config = Keyword.put(state.config, :switching, switching)
        :persistent_term.put({Cratis.Arc.Application, @app}, %{state | config: config})

        logged(:warning, fn -> assert conn |> call() |> refusal() == {403, "not-permitted"} end)
        refute "Staging" in listed(tester())
      end
    end

    test "improper or invalid override roles never raise and warn once" do
      for roles <- [["tester" | :bad_tail], <<255>>, ["tester", <<255>>]] do
        Application.put_env(:cratis_arc, @app, switching: [override_roles: roles])
        log = logged(:warning, fn -> Cratis.Arc.Application.refresh(@app) end)

        assert length(String.split(log, "Deprecated rehearsal override settings are ignored")) ==
                 2
      end
    end

    test "the request-time warning does not repeat the malformed value" do
      conn = staging_for_tester(["tester"])
      state = Cratis.Arc.Application.state(@app)
      switching = Keyword.put(state.config[:switching], :rehearsal_roles, ["tester", 12_345_678])
      config = Keyword.put(state.config, :switching, switching)
      :persistent_term.put({Cratis.Arc.Application, @app}, %{state | config: config})

      log = logged(:warning, fn -> call(conn) end)
      assert log =~ "rehearsal_roles"
      refute log =~ "12345678"
    end

    test "no warning without the legacy override settings" do
      log =
        logged(:warning, fn ->
          start(
            development_host: false,
            switching: [allow_rehearsal_switching: true, rehearsal_roles: ["tester"]]
          )
        end)

      refute log =~ "Deprecated rehearsal override settings"
    end
  end

  describe "behind AuthProxy" do
    @key F.vector_key()

    defp forwarded(opts) do
      start(
        Keyword.merge(
          [
            development_host: false,
            authentication: [Cratis.Arc.Authentication.MicrosoftIdentityPlatform],
            trust_forwarded_identity_headers: true,
            forwarded_identity: [
              enabled: true,
              audience: "arc-test",
              keys: [[key_id: "k1", secret_base64: Base.encode64(@key)]]
            ]
          ],
          opts
        )
      )
    end

    # Sends the identity headers and `sent`, and signs the identity headers and `opts[:signed]` (`sent` by default).
    defp signed(sent, opts \\ []) do
      identity = %{
        "x-ms-client-principal" => Base.encode64(F.vector_principal_json()),
        "x-ms-client-principal-id" => "u",
        "x-ms-client-principal-name" => "n"
      }

      signature =
        F.envelope(@key,
          version: Keyword.get(opts, :version, "v3"),
          audience: "arc-test",
          ts: System.os_time(:second),
          nonce: F.b64url(:crypto.strong_rand_bytes(32)),
          method: "GET",
          target: "/.cratis/me",
          headers: Map.merge(identity, Keyword.get(opts, :signed, sent))
        )

      identity
      |> Map.merge(sent)
      |> Enum.reduce(conn(:get, "/.cratis/me"), fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
      |> put_req_header("x-cratis-forwarded-identity-signature", signature)
    end

    test "a v3 proof covering the rehearsal and the overrides decides" do
      forwarded([])

      assert {200, %{"rehearsal" => "Staging"}} =
               signed(%{
                 "x-cratis-rehearsal" => "Staging",
                 "x-cratis-availability-override-permission" => "narrow"
               })
               |> me()

      # Trusted under a proof: AuthProxy audited the selection when it confirmed it.
      refute_receive {:audited, %{action: :non_default_context_accepted}}
    end

    test "a rehearsal the proof does not cover is refused" do
      forwarded([])

      conn =
        signed(%{"x-cratis-rehearsal" => "Staging"}, signed: %{"x-cratis-rehearsal" => "Demo"})
        |> call()

      assert conn.status == 401

      v1 = signed(%{"x-cratis-rehearsal" => "Staging"}, version: "v1", signed: %{}) |> call()
      assert v1.status == 403
      assert Jason.decode!(v1.resp_body) == %{"refusal" => "not-proven"}
    end

    test "a proven rehearsal must be declared" do
      forwarded([])
      assert (signed(%{"x-cratis-rehearsal" => "Nope"}) |> call()).status == 403
    end

    test "without a rehearsal the request runs in production and unproven overrides are dropped" do
      forwarded(switching: [allow_rehearsal_switching: true])

      assert {200, %{"rehearsal" => nil}} =
               signed(%{"x-cratis-availability-overrides" => "v1.0123456789abcdef.AQ"},
                 version: "v1",
                 signed: %{}
               )
               |> me()

      refute_receive {:audited, _}
    end
  end

  describe "confirming a selection for AuthProxy" do
    defp selectable(query, principal) do
      conn(:get, "/.cratis/rehearsals/selectable?" <> query)
      |> then(&if(principal, do: as(&1, principal), else: &1))
      |> call()
    end

    test "is not served unless switching is offered" do
      start(development_host: false)
      assert selectable("purpose=select", tester()).state == :unset
    end

    test "answers what the caller may select and how far it may override inside the one asked about" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      Memory.grant({:user, "t"}, "Admin")

      conn = selectable("purpose=select&rehearsal=Staging", tester())
      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["no-store, private"]

      assert Jason.decode!(conn.resp_body) == %{
               "rehearsals" => ["Demo", "Staging"],
               "overridePermission" => "narrow"
             }

      assert_receive {:audited,
                      %{
                        action: :rehearsal_selection_confirmed,
                        subject: "t",
                        rehearsal: "Staging",
                        detail: "narrow",
                        refusal: nil
                      }}

      assert Jason.decode!(selectable("purpose=select", tester()).resp_body) == %{
               "rehearsals" => ["Demo", "Staging"],
               "overridePermission" => "none"
             }

      assert Jason.decode!(selectable("purpose=select", visitor()).resp_body) == %{
               "rehearsals" => [],
               "overridePermission" => "none"
             }
    end

    test "tells why the rehearsal asked about is refused" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])

      assert Jason.decode!(selectable("purpose=select&rehearsal=Staging", tester()).resp_body) ==
               %{
                 "rehearsals" => ["Demo"],
                 "overridePermission" => "none",
                 "refusal" => "not-available"
               }

      assert_receive {:audited,
                      %{
                        action: :rehearsal_selection_refused,
                        rehearsal: "Staging",
                        refusal: "not-available"
                      }}

      body = fn query, principal -> Jason.decode!(selectable(query, principal).resp_body) end
      assert body.("purpose=select&rehearsal=Demo", visitor())["refusal"] == "forbidden"
      assert body.("purpose=select&rehearsal=Sealed", tester())["refusal"] == "forbidden"
      assert body.("purpose=select&rehearsal=Nope", tester())["refusal"] == "undeclared"
      assert body.("purpose=select&rehearsal=not%20a%20name", tester())["refusal"] == "undeclared"
    end

    test "audits refusals and revalidations that no longer hold, never ones that do" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])

      selectable("purpose=select&rehearsal=Demo", visitor())

      assert_receive {:audited,
                      %{
                        action: :rehearsal_selection_refused,
                        rehearsal: "Demo",
                        refusal: "forbidden"
                      }}

      selectable("purpose=revalidate&rehearsal=Demo", visitor())
      assert_receive {:audited, %{action: :rehearsal_revalidation_refused, refusal: "forbidden"}}

      selectable("purpose=revalidate&rehearsal=Demo", tester())
      refute_receive {:audited, _}

      selectable("purpose=select&rehearsal=not%20a%20name", visitor())

      assert_receive {:audited,
                      %{
                        action: :rehearsal_selection_refused,
                        rehearsal: nil,
                        refusal: "undeclared"
                      }}
    end

    test "needs an authenticated caller and a purpose" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      assert selectable("purpose=select", nil).status == 401
      assert selectable("", tester()).status == 400
      assert selectable("purpose=other", tester()).status == 400
    end
  end

  describe "listing the declared rehearsals" do
    test "lists them with their presets and whether the caller may select each" do
      start(development_host: false, switching: [allow_rehearsal_switching: true])
      conn = conn(:get, "/.cratis/rehearsals") |> as(tester()) |> call()
      assert conn.status == 200

      assert Jason.decode!(conn.resp_body) == [
               %{
                 "name" => "Demo",
                 "description" => "",
                 "grants" => [],
                 "suspends" => [],
                 "access" => "selectable"
               },
               %{
                 "name" => "Sealed",
                 "description" => "",
                 "grants" => [],
                 "suspends" => [],
                 "access" => "forbidden"
               },
               %{
                 "name" => "Staging",
                 "description" => "Against partners' test systems",
                 "grants" => ["Plus"],
                 "suspends" => ["Fleet/Plain"],
                 "access" => "not-available"
               }
             ]
    end

    test "reports every rehearsal forbidden while switching is not allowed, and selectable in development" do
      access = fn ->
        conn(:get, "/.cratis/rehearsals")
        |> as(tester())
        |> call()
        |> Map.get(:resp_body)
        |> Jason.decode!()
        |> Enum.map(& &1["access"])
      end

      start(development_host: false)
      assert access.() == ["forbidden", "forbidden", "forbidden"]

      stop_supervised!(@app)
      stop_supervised!(Memory)

      start(development_host: true)
      assert access.() == ["selectable", "selectable", "selectable"]
    end

    test "follows the introspection exposure" do
      start([])
      assert (conn(:get, "/.cratis/rehearsals") |> call()).status == 401
    end
  end

  describe "auditing" do
    test "the default audit writes a structured entry in the audit category and telemetry" do
      start(development_host: true, audit: Cratis.Arc.Audit.Logging)
      handler = "audit-#{inspect(self())}"
      test = self()

      :telemetry.attach_many(
        handler,
        [[:cratis, :arc, :audit], [:cratis, :arc, :request, :admitted]],
        fn event, _measurements, metadata, _ -> send(test, {:telemetry, event, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        logged(
          :info,
          fn -> me_conn() |> as(visitor()) |> in_rehearsal("Staging") |> me() end,
          metadata: [:category, :event_id]
        )

      assert log =~
               "Audit NonDefaultContextAccepted: subject 'v', tenant '', rehearsal 'Staging', refusal '', Development"

      assert log =~ "category=audit"
      assert log =~ "event_id=9106"

      assert_receive {:telemetry, [:cratis, :arc, :request, :admitted],
                      %{rehearsal: "Staging", elevated?: true}}

      assert_receive {:telemetry, [:cratis, :arc, :audit], %{event_id: 9106}}
    end

    test "a failure to record is logged and never fails the request" do
      start(development_host: true, audit: ArcRehearsals.FailingAudit)

      log =
        logged(:error, fn ->
          assert {200, _} = me_conn() |> as(visitor()) |> in_rehearsal("Staging") |> me()
        end)

      assert log =~ "NonDefaultContextAccepted could not be recorded"
    end

    test "every action has the shared event id" do
      assert Enum.map(Cratis.Arc.Audit.actions(), &Cratis.Arc.Audit.event_id/1) ==
               Enum.to_list(9100..9107)
    end
  end
end
