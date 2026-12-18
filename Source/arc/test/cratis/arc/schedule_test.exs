# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule ScheduleFixtures.SabbaticalStarted do
  use Cratis.Chronicle.Events.EventType, id: "schedule-sabbatical-started"

  schema do
    field :name, :string
  end
end

defmodule ScheduleFixtures.SabbaticalEnded do
  use Cratis.Chronicle.Events.EventType, id: "schedule-sabbatical-ended"

  schema do
    field :ends_at, :string
  end
end

defmodule ScheduleFixtures.NotRegisteredWithKernel do
  use Cratis.Chronicle.Events.EventType, id: "schedule-not-registered-with-kernel"

  schema do
    field :note, :string
  end
end

defmodule ScheduleFixtures.StartSabbatical do
  @moduledoc "Records a sabbatical and schedules its end, in one append."
  use Cratis.Arc.Command
  allow_anonymous()

  schema do
    field :id, :uuid, key: true, required: true
    field :name, :string, required: true
    field :days, :integer, required: true
  end

  def handle(%__MODULE__{id: id, name: name, days: days}, _ctx) do
    ends = DateTime.add(~U[2026-12-01 10:00:00Z], days * 86_400, :second)

    {:append,
     [
       %ScheduleFixtures.SabbaticalStarted{name: name},
       # Same key, so a second sabbatical replaces the end of the first.
       Cratis.Arc.Schedule.append(
         "sabbatical:" <> to_string(id.value),
         ends,
         %ScheduleFixtures.SabbaticalEnded{ends_at: DateTime.to_iso8601(ends)}
       )
     ]}
  end
end

defmodule ScheduleFixtures.StartRoutedSabbatical do
  @moduledoc "Records a sabbatical with command-wide routing."
  use Cratis.Arc.Command,
    routing: [
      event_source_type: "Employees",
      event_stream_type: "Sabbaticals",
      event_stream_id: "leave-history",
      subject: "employee",
      tags: ["leave"]
    ]

  allow_anonymous()

  schema do
    field :id, :uuid, key: true, required: true
    field :days, :integer
    field :end_subject, :string
  end

  alias Cratis.Arc.Schedule
  alias ScheduleFixtures.{SabbaticalEnded, SabbaticalStarted}

  def handle(%__MODULE__{days: nil}, _ctx), do: {:append, %SabbaticalStarted{name: "Ada"}}

  def handle(%__MODULE__{days: days, end_subject: subject}, _ctx) do
    ends = DateTime.add(~U[2026-12-01 10:00:00Z], days * 86_400, :second)
    expired = %SabbaticalEnded{ends_at: DateTime.to_iso8601(ends)}
    routing = if subject, do: [subject: subject], else: []

    {:append,
     [%SabbaticalStarted{name: "Ada"}, Schedule.append("sabbatical", ends, expired, routing)]}
  end
end

defmodule ScheduleFixtures.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ScheduleFixtures.StartSabbatical, ScheduleFixtures.StartRoutedSabbatical]
end

defmodule Cratis.Arc.ScheduleTest do
  use Cratis.Arc.Test.Case,
    application: ScheduleFixtures.App,
    event_types: [ScheduleFixtures.SabbaticalStarted, ScheduleFixtures.SabbaticalEnded]

  alias ArcFixtures.Authors.AuthorId

  alias ScheduleFixtures.{
    SabbaticalEnded,
    SabbaticalStarted,
    StartRoutedSabbatical,
    StartSabbatical
  }

  alias Cratis.Chronicle.EventSequences.EventLog
  alias Cratis.Chronicle.Testing

  @id "7f4d0f4e-0f4e-4d0f-8f4e-0f4e4d0f8f4e"
  @default_routing %{
    event_source_type: "",
    event_stream_type: "",
    event_stream_id: "",
    subject: "",
    tags: []
  }
  @command_routing %{
    event_source_type: "Employees",
    event_stream_type: "Sabbaticals",
    event_stream_id: "leave-history",
    subject: "employee",
    tags: ["leave"]
  }

  defp routing(%{context: context}), do: Map.take(context, Map.keys(@command_routing))

  defp start(arc, days) do
    Cratis.Arc.Test.execute(arc, %StartSabbatical{
      id: struct(AuthorId, value: @id),
      name: "Ada",
      days: days
    })
  end

  test "appends the event at once and the scheduled event when it is due", %{arc: arc} do
    Testing.set_time(arc.client, ~U[2026-12-01 10:00:00Z])

    Cratis.Arc.Test.assert_success(start(arc, 14))

    Cratis.Arc.Test.assert_appended(arc, SabbaticalStarted, event_source_id: @id)
    Cratis.Arc.Test.refute_appended(arc, SabbaticalEnded)

    Testing.advance_time(arc.client, 14 * 86_400)
    Cratis.Arc.Test.assert_appended(arc, SabbaticalEnded, event_source_id: @id)

    assert Enum.map(Testing.appended_events(arc.client, @id), &routing/1) ==
             [@default_routing, @default_routing]
  end

  for {scenario, end_subject, expected_subject} <- [
        {"inherits routing", nil, @command_routing.subject},
        {"overrides only its subject", "end", "end"}
      ] do
    test "a schedule #{scenario}", %{arc: arc} do
      Testing.set_time(arc.client, ~U[2026-12-01 10:00:00Z])

      Cratis.Arc.Test.execute(arc, %StartRoutedSabbatical{
        id: struct(AuthorId, value: @id),
        days: 14,
        end_subject: unquote(end_subject)
      })
      |> Cratis.Arc.Test.assert_success()

      assert [%{event: %SabbaticalStarted{}} = immediate] =
               Testing.appended_events(arc.client, @id)

      assert routing(immediate) == @command_routing

      Testing.advance_time(arc.client, 14 * 86_400)

      assert [^immediate, %{event: %SabbaticalEnded{}} = scheduled] =
               Testing.appended_events(arc.client, @id)

      assert routing(scheduled) == %{@command_routing | subject: unquote(expected_subject)}
    end
  end

  test "an immediate event uses command routing without a schedule", %{arc: arc} do
    Cratis.Arc.Test.execute(arc, %StartRoutedSabbatical{id: struct(AuthorId, value: @id)})
    |> Cratis.Arc.Test.assert_success()

    assert [%{event: %SabbaticalStarted{}} = immediate] = Testing.appended_events(arc.client, @id)
    assert routing(immediate) == @command_routing
  end

  test "a second command with the same key replaces the pending end", %{arc: arc} do
    Testing.set_time(arc.client, ~U[2026-12-01 10:00:00Z])
    Cratis.Arc.Test.assert_success(start(arc, 7))
    Cratis.Arc.Test.assert_success(start(arc, 30))

    Testing.advance_time(arc.client, 7 * 86_400)
    Cratis.Arc.Test.refute_appended(arc, SabbaticalEnded)

    Testing.advance_time(arc.client, 23 * 86_400)
    Cratis.Arc.Test.assert_appended(arc, SabbaticalEnded, event_source_id: @id)

    assert {:ok, %{revision: 2}} =
             EventLog.get_scheduled_append("sabbatical:" <> @id, client: arc.client)
  end

  test "a refused schedule refuses the command and appends nothing", %{arc: arc} do
    ctx = %Cratis.Arc.Context{
      chronicle: [client: arc.client],
      correlation_id: "11111111-1111-4111-8111-111111111111"
    }

    refused =
      Cratis.Arc.Chronicle.append(
        [
          %SabbaticalStarted{name: "x"},
          Cratis.Arc.Schedule.append(
            "k",
            ~U[2027-01-01 00:00:00Z],
            @id,
            %ScheduleFixtures.NotRegisteredWithKernel{note: "n"}
          )
        ],
        @id,
        ctx
      )

    assert {:error, [%{reason: "schedulesRefused"}]} = refused
    Cratis.Arc.Test.refute_appended(arc, SabbaticalStarted)
  end

  test "the event model sees the scheduled event as one the command produces" do
    produced = Cratis.Arc.EventModel.Appends.in_module(ScheduleSupport.EndsSabbatical)

    assert ScheduleSupport.SabbaticalEnded in produced
    assert ArcFixtures.Authors.AuthorRegistered in produced
  end
end
