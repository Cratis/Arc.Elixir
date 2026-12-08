# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.AvailabilityLiveViewTest do
  use ExUnit.Case, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Cratis.Arc.Availability.Memory

  setup do
    start_supervised!({ArcAvail.App, []})
    start_supervised!({Memory, app: ArcAvail.App})

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        arc_application: ArcAvail.App,
        arc_tenant: "acme",
        arc_principal: Cratis.Arc.Principal.new("u", "U"),
        arc_availability: 0
      }
    }

    {:ok, socket: socket}
  end

  defp render_part(socket, version) do
    assigns = %{socket: socket, version: version}

    rendered_to_string(~H"""
    <Cratis.Arc.LiveView.Availability.available socket={@socket} version={@version} command={ArcAvail.Fleet.Gated.Dock}>
      <button>Dock</button>
      <:unavailable>Not in your plan</:unavailable>
    </Cratis.Arc.LiveView.Availability.available>
    """)
  end

  test "hides a part the caller cannot use and shows it once the audience is granted", %{
    socket: socket
  } do
    html = render_part(socket, 0)
    assert html =~ "Not in your plan"
    refute html =~ "<button>"

    Memory.grant({:tenant, "acme"}, "Plus")
    html = render_part(socket, 1)
    assert html =~ "<button>Dock</button>"
    refute html =~ "Not in your plan"
  end

  test "available?/3 answers for a query with its arguments", %{socket: socket} do
    part = {ArcAvail.Fleet.Plain.Vessels, :one}
    assert Cratis.Arc.LiveView.available?(socket, part, %{"vesselId" => "allowed"})
    refute Cratis.Arc.LiveView.available?(socket, part, %{"vesselId" => "x"})
  end
end

defmodule Cratis.Arc.AvailabilityPubSubTest do
  use ExUnit.Case, async: false

  alias Cratis.Arc.Availability.Memory

  setup do
    previous = Application.get_env(:cratis_arc, ArcAvail.App)

    Application.put_env(:cratis_arc, ArcAvail.App,
      availability: [
        definition: ArcAvail.Fleet.Vessels.Availability,
        audience_source: Memory,
        suspension_source: Memory,
        pubsub: ArcAvail.PubSub
      ]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cratis_arc, ArcAvail.App, previous),
        else: Application.delete_env(:cratis_arc, ArcAvail.App)

      Cratis.Arc.Application.refresh(ArcAvail.App)
    end)

    start_supervised!({Phoenix.PubSub, name: ArcAvail.PubSub})
    start_supervised!({ArcAvail.App, []})
    start_supervised!({Memory, app: ArcAvail.App})
    :ok
  end

  test "a change announced by another node re-runs the observers on this one" do
    Registry.register(
      Cratis.Arc.Notifier.registry(ArcAvail.App),
      Cratis.Arc.Availability.topic(),
      nil
    )

    # Another node: its notification reaches this node only through PubSub.
    Phoenix.PubSub.broadcast(
      ArcAvail.PubSub,
      Cratis.Arc.Availability.pubsub_topic(ArcAvail.App),
      {:arc_availability_changed, ArcAvail.App}
    )

    assert_receive {:arc_notify, :arc_availability}
  end

  test "a change on this node is announced to the other nodes" do
    Phoenix.PubSub.subscribe(ArcAvail.PubSub, Cratis.Arc.Availability.pubsub_topic(ArcAvail.App))
    task = Task.async(fn -> Memory.grant(:system, "Plus") end)
    Task.await(task)
    assert_receive {:arc_availability_changed, ArcAvail.App}
  end
end

defmodule Cratis.Arc.AvailabilityGateTest do
  use ExUnit.Case, async: false

  alias Cratis.Arc.Availability.Memory

  defmodule GatedView do
    use Phoenix.LiveView
    use Cratis.Arc.LiveView, application: ArcAvail.App

    gate("dock", ArcAvail.Fleet.Gated.Dock)
    gate(:ping, ArcAvail.Fleet.Open.Ping)
    gate(:gated_area, level: "Fleet.Gated")
    gate(:fleet, level: "Fleet")

    def render(assigns), do: ~H""
  end

  setup do
    start_supervised!({ArcAvail.App, []})
    start_supervised!({Memory, app: ArcAvail.App})

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        arc_application: ArcAvail.App,
        arc_tenant: "acme",
        arc_principal: Cratis.Arc.Principal.new("u", "U"),
        arc_availability: 0,
        arc_gates: GatedView.__arc_gates__(),
        available: %{}
      }
    }

    {:ok, socket: socket}
  end

  test "the gates are declared in order, by name" do
    assert [
             {"dock", ArcAvail.Fleet.Gated.Dock},
             {:ping, ArcAvail.Fleet.Open.Ping},
             {:gated_area, [level: "Fleet.Gated"]},
             {:fleet, [level: "Fleet"]}
           ] ==
             GatedView.__arc_gates__()
  end

  test "mounting declares the gates and attaches the hooks that fill and guard", %{socket: socket} do
    {:cont, mounted} =
      Cratis.Arc.LiveView.on_mount(
        {:default, ArcAvail.App, nil, GatedView},
        %{},
        %{},
        %{socket | private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}}
      )

    assert mounted.assigns.arc_gates == GatedView.__arc_gates__()
    assert mounted.assigns.available == %{}
    stages = Enum.map(mounted.private.lifecycle.handle_event, & &1.id)
    assert :arc_gates_events in stages
    # Not mounted at the router, so the params cannot be hooked.
    assert mounted.private.lifecycle.handle_params == []
  end

  test "an event of a gate that is not available is halted before the handler", %{socket: socket} do
    assert {:halt, _} = run_event(socket, "dock")
  end

  test "an event of a gate that is available continues to the handler", %{socket: socket} do
    Memory.grant({:tenant, "acme"}, "Plus")
    assert {:cont, _} = run_event(socket, "dock")
  end

  test "an event that no gate names is not touched", %{socket: socket} do
    assert {:cont, _} = run_event(socket, "something-else")
  end

  test "a router-mounted page hooks the params, so it decides after mount/3", %{socket: socket} do
    routed = %{
      socket
      | router: ArcAvail.Router,
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }

    {:cont, mounted} =
      Cratis.Arc.LiveView.on_mount({:default, ArcAvail.App, nil, GatedView}, %{}, %{}, routed)

    hook = Enum.find(mounted.private.lifecycle.handle_params, &(&1.id == :arc_gates_params))
    {:cont, after_params} = hook.function.(%{}, "http://localhost/", mounted)
    assert %{"dock" => false, ping: true} = after_params.assigns.available
  end

  test "available is filled for every gate, and follows the audience", %{socket: socket} do
    assert %{"dock" => false, ping: true} =
             Cratis.Arc.LiveView.refresh_available(socket).assigns.available

    Memory.grant({:tenant, "acme"}, "Plus")
    assert %{"dock" => true} = Cratis.Arc.LiveView.refresh_available(socket).assigns.available
  end

  defp mount(socket) do
    Cratis.Arc.LiveView.on_mount(
      {:default, ArcAvail.App, nil, GatedView},
      %{},
      %{},
      %{socket | private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}}
    )
  end

  defp run_event(socket, event) do
    {:cont, mounted} = mount(socket)
    hook = Enum.find(mounted.private.lifecycle.handle_event, &(&1.id == :arc_gates_events))
    hook.function.(event, %{}, mounted)
  end

  test "a level is available when at least one part below it is", %{socket: socket} do
    available = Cratis.Arc.LiveView.refresh_available(socket).assigns.available

    refute available[:gated_area]
    assert available[:fleet]

    Memory.grant({:tenant, "acme"}, "Plus")
    assert Cratis.Arc.LiveView.refresh_available(socket).assigns.available[:gated_area]
  end

  test "a level that is suspended is not available, and its siblings are", %{socket: socket} do
    Memory.grant({:tenant, "acme"}, "Plus")
    Memory.suspend("Fleet/Gated")
    available = Cratis.Arc.LiveView.refresh_available(socket).assigns.available

    refute available[:gated_area]
    assert available[:fleet]
  end

  test "a level the application does not have is a mistake, not an answer", %{socket: socket} do
    assert_raise ArgumentError, ~r/no module, feature or slice "Fleet.Typo"/, fn ->
      Cratis.Arc.LiveView.available?(socket, level: "Fleet.Typo")
    end
  end
end
