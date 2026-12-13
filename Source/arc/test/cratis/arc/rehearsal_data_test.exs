# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.RehearsalDataTest do
  # The fixture application and the Chronicle client name are global, so these specs are not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ArcFixtures.Authors.{AuthorRegistered, Registration.RegisterAuthor}
  alias Cratis.Arc.Audit
  alias Cratis.Arc.Chronicle.Rehearsals, as: ChronicleRehearsals
  alias Cratis.Arc.{Principal, Rehearsals}
  alias Cratis.Chronicle.Events.EventContext

  @app ArcRehearsals.ChronicleApp
  @client ArcRehearsals.Chronicle

  setup context do
    previous = Application.get_env(:cratis_arc, @app)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cratis_arc, @app, previous),
        else: Application.delete_env(:cratis_arc, @app)

      Cratis.Arc.Application.refresh(@app)
    end)

    Application.put_env(:cratis_arc, @app, Map.get(context, :config, []))
    Cratis.Arc.Application.refresh(@app)

    if Map.get(context, :chronicle, true) do
      {spec, _kernel} =
        ArcFixtures.ChronicleKernel.start(@client,
          test: self(),
          event_types: [AuthorRegistered | Audit.Chronicle.event_types()],
          refuse: Map.get(context, :refuse, [])
        )

      start_supervised!(spec)
      :ok = Cratis.Chronicle.Client.await_registration(@client, 5_000)
    end

    :ok
  end

  defp register(opts) do
    @app
    |> Cratis.Arc.execute(%RegisterAuthor{id: Cratis.Arc.new_id(), name: "Ada"}, opts)
    |> Cratis.Arc.CommandResult.success?()
  end

  # The specs log at :error only; this lowers the level while a function runs and captures what it logs.
  defp warnings(fun) do
    previous = Logger.level()
    Logger.configure(level: :warning)

    try do
      capture_log([level: :warning], fun)
    after
      Logger.configure(level: previous)
    end
  end

  defp appended do
    assert_receive {:chronicle_testing_appended, _store, namespace, _sequence, events}
    {namespace, Enum.map(events, & &1[:Context][:EventType][:Id])}
  end

  describe "the event store of a rehearsal" do
    test "a command in a rehearsal appends to the rehearsal's namespace, never production's" do
      start_supervised!(@app)
      assert_receive {:rehearsal_registered, "Default", "Demo", false}
      assert_receive {:rehearsal_registered, "Default", "Staging", true}

      assert register(rehearsal: "Staging")
      assert appended() == {"Default~staging", ["author-registered"]}

      assert register([])
      assert appended() == {"Default", ["author-registered"]}
    end

    test "a tenant's rehearsal is registered in the tenant's namespace before the first append, once" do
      start_supervised!(@app)
      assert_receive {:rehearsal_registered, "Default", "Staging", true}

      assert register(rehearsal: "staging", tenant: "acme")
      assert_receive {:rehearsal_registered, "acme", "Staging", true}
      assert appended() == {"acme~staging", ["author-registered"]}

      assert register(rehearsal: "Staging", tenant: "acme")
      assert appended() == {"acme~staging", ["author-registered"]}
      refute_receive {:rehearsal_registered, "acme", _, _}
    end

    @tag refuse: ["Demo"]
    test "a failed registration never fails the work and is tried again on the next append" do
      start_supervised!(@app)
      assert_receive {:rehearsal_registered, "Default", "Demo", false}

      log = warnings(fn -> assert register(rehearsal: "Demo") end)

      assert log =~ "could not be registered"
      assert_receive {:rehearsal_registered, "Default", "Demo", false}
      assert appended() == {"Default~demo", ["author-registered"]}

      capture_log(fn -> register(rehearsal: "Demo") end)
      assert_receive {:rehearsal_registered, "Default", "Demo", false}
    end

    test "the context of work in a rehearsal addresses its namespace" do
      assert Enum.sort(Cratis.Arc.context(@app, rehearsal: "Staging").chronicle) == [
               client: @client,
               namespace: "Default~staging"
             ]

      assert Cratis.Arc.context(@app, rehearsal: "Staging", tenant: "acme").chronicle[:namespace] ==
               "acme~staging"

      assert Cratis.Arc.context(@app).chronicle == [client: @client]
    end

    @tag chronicle: false
    test "the context falls back to the default namespace while the client has not started" do
      assert Cratis.Arc.context(@app, rehearsal: "Demo").chronicle[:namespace] == "Default~demo"
    end
  end

  describe "a reactor handling an event of a rehearsal" do
    defp event(namespace, rehearsal),
      do: %EventContext{
        namespace: namespace,
        rehearsal: rehearsal,
        correlation_id: "6c8f0a52-6c55-4bde-9b5c-1b55a1a1b0f1"
      }

    test "runs in the event's tenant and rehearsal" do
      ctx = Cratis.Arc.context(@app, event_context: event("acme~staging", "staging"))
      assert Rehearsals.name(ctx) == "Staging"
      assert ctx.tenant == "acme"
      assert ctx.chronicle[:namespace] == "acme~staging"
      assert ctx.correlation_id == "6c8f0a52-6c55-4bde-9b5c-1b55a1a1b0f1"

      production = Cratis.Arc.context(@app, event_context: event("Default", nil))
      assert Rehearsals.name(production) == nil
      assert production.tenant == nil
    end

    test "commands it runs append to the event's rehearsal" do
      start_supervised!(@app)
      assert register(event_context: event("acme~staging", "Staging"))
      assert appended() == {"acme~staging", ["author-registered"]}
    end

    test "a rehearsal the application no longer declares still runs as that rehearsal" do
      ctx = Cratis.Arc.context(@app, event_context: event("Default~retired", "retired"))
      assert Rehearsals.name(ctx) == "retired"
      assert ctx.chronicle[:namespace] == "Default~retired"
    end

    test "an event of a branch of production runs in production, and the namespace tells the rehearsal" do
      assert Rehearsals.of_event(@app, event("Default~main~abcdefghij", nil)) ==
               Rehearsals.Context.production()

      assert Rehearsals.name(Cratis.Arc.context(@app, event_context: event("Default~demo", nil))) ==
               "Demo"
    end

    test "reads the configuration of the event's rehearsal" do
      Application.put_env(:cratis_arc, ArcRehearsals.PartnerApi,
        base_url: "https://api",
        timeout: 30
      )

      Application.put_env(:cratis_arc, :rehearsals,
        Staging: [{ArcRehearsals.PartnerApi, base_url: "https://sandbox"}]
      )

      on_exit(fn ->
        Application.delete_env(:cratis_arc, ArcRehearsals.PartnerApi)
        Application.delete_env(:cratis_arc, :rehearsals)
      end)

      config = fn event ->
        Rehearsals.Configuration.get_env(:cratis_arc, ArcRehearsals.PartnerApi, event)
      end

      assert Enum.sort(config.(event("Default~staging", "staging"))) == [
               base_url: "https://sandbox",
               timeout: 30
             ]

      assert config.(event("Default", nil)) == [base_url: "https://api", timeout: 30]
    end
  end

  describe "namespaces" do
    test "a rehearsal's namespace is the production namespace and the lowercased name" do
      assert ChronicleRehearsals.namespace("acme", "Staging") == "acme~staging"
      assert ChronicleRehearsals.namespace("acme", nil) == "acme"
      assert ChronicleRehearsals.production_of("acme~staging~abcdefghij") == "acme"
      assert ChronicleRehearsals.rehearsal_of("acme~staging") == "staging"
      assert ChronicleRehearsals.rehearsal_of("acme~staging~abcdefghij") == "staging"
      assert ChronicleRehearsals.rehearsal_of("acme~main~abcdefghij") == nil
      assert ChronicleRehearsals.rehearsal_of("acme") == nil
    end

    test "a client per rehearsal runs reactors in it" do
      [demo, staging] = ChronicleRehearsals.clients(@app, name: MyClient, event_store: "store")

      assert {Cratis.Chronicle.Client, :start_link, [opts]} = staging.start

      assert opts[:rehearsal] == "Staging"
      assert opts[:name] == MyClient.Rehearsals.Staging
      assert opts[:event_store] == "store"
      assert demo.id == {Cratis.Chronicle.Client, MyClient.Rehearsals.Demo}
    end
  end

  describe "the audit trail in Chronicle" do
    @tag config: [audit: Cratis.Arc.Audit.Chronicle]
    test "every action is appended to production's event log of the tenant" do
      Audit.record(@app, %Audit.Record{
        action: :rehearsal_selection_refused,
        subject: "u",
        tenant: "acme",
        rehearsal: "Staging",
        detail: "none",
        refusal: "not-available"
      })

      assert_receive {:chronicle_testing_appended, _store, "acme", "event-log", [event]}
      assert event[:Context][:EventType][:Id] == "RehearsalSelectionRefused"
      assert event[:Context][:EventSourceId] == "u"

      assert Jason.decode!(event[:Content]) == %{
               "tenant" => "acme",
               "rehearsal" => "Staging",
               "detail" => "none",
               "refusal" => "not-available"
             }

      Audit.record(@app, %Audit.Record{action: :non_default_context_accepted, rehearsal: "Demo"})

      assert_receive {:chronicle_testing_appended, _store, "Default", "event-log", [event]}
      assert event[:Context][:EventSourceId] == "anonymous"

      assert Jason.decode!(event[:Content]) == %{
               "tenant" => "",
               "rehearsal" => "Demo",
               "detail" => ""
             }
    end

    test "every action has an event of Arc for .NET" do
      for action <- Audit.actions() do
        event = Audit.Chronicle.to_event(%Audit.Record{action: action})
        assert event.__struct__.__chronicle_event_type__(:id) == Audit.event_name(action)
      end
    end

    @tag config: [audit: Cratis.Arc.Audit.Chronicle], chronicle: false
    test "a failure to append is logged and never fails" do
      log =
        capture_log(fn ->
          assert Audit.record(@app, %Audit.Record{
                   action: :availability_overrides_used,
                   subject: Principal.anonymous().id
                 }) == :ok
        end)

      assert log =~ "could not"
    end
  end
end
