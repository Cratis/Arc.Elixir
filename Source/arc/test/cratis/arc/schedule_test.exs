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

defmodule ScheduleFixtures.App do
  use Cratis.Arc.Application,
    otp_app: :cratis_arc,
    artifacts: [ScheduleFixtures.StartSabbatical]
end

defmodule Cratis.Arc.ScheduleTest do
  use Cratis.Arc.Test.Case,
    application: ScheduleFixtures.App,
    event_types: [ScheduleFixtures.SabbaticalStarted, ScheduleFixtures.SabbaticalEnded]

  alias ArcFixtures.Authors.AuthorId
  alias ScheduleFixtures.{SabbaticalEnded, SabbaticalStarted, StartSabbatical}
  alias Cratis.Chronicle.EventSequences.EventLog
  alias Cratis.Chronicle.Testing

  @id "7f4d0f4e-0f4e-4d0f-8f4e-0f4e4d0f8f4e"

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
