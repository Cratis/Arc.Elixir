# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Schedule do
  @moduledoc """
  An event a command wants Chronicle to append later, returned from `handle/2` beside the events to append now.

  A command that records a fact and the moment it ends makes two changes that belong together: the event,
  and the schedule of the event that ends it. Return both and Arc sends them in one append, which
  Chronicle commits in one transaction. Either both exist or neither does, so a refused event never leaves
  a schedule behind and a crash never leaves a fact that never ends:

      def handle(%__MODULE__{id: id, days: days}, _ctx) do
        ends = DateTime.add(DateTime.utc_now(), days * 86_400, :second)

        {:append,
         [
           {id, %TrialGranted{days: days}},
           # Same key, so granting again replaces the pending end.
           Cratis.Arc.Schedule.append("trial:\#{id}", ends, id, %TrialExpired{ends_at: DateTime.to_iso8601(ends)})
         ]}
      end

  The key names the schedule, unique in the event sequence. A pending schedule of the same key is
  replaced; the same content again changes nothing. The scheduled event is frozen when the command runs, so
  it carries what it needs. Event types with personal or protected data cannot be scheduled.

  Everything the append refuses (a constraint, a concurrency check) refuses the schedules too, and
  everything a schedule refuses (an invalid key, an unregistered event type) refuses the command: nothing is
  appended or scheduled, and the client gets a validation result. A key that is being delivered at that
  moment is `"schedulesDelivering"`, which a client may retry.

  The kernel must advertise `append-with-schedules` (Chronicle 19.245.0 or later); against an older one the
  command fails with a `"frameworkFailure"` and nothing is appended.
  """

  @enforce_keys [:key, :due, :event]
  defstruct [:key, :due, :source, :event]

  @type t :: %__MODULE__{
          key: String.t(),
          due: DateTime.t(),
          source: term() | nil,
          event: struct()
        }

  @doc """
  Schedules `event` for the command's own key, when `due`.
  """
  @spec append(String.t(), DateTime.t(), struct()) :: t()
  def append(key, %DateTime{} = due, event) when is_binary(key) and is_struct(event),
    do: %__MODULE__{key: key, due: due, source: nil, event: event}

  @doc """
  Schedules `event` for event source `source`, when `due`.
  """
  @spec append(String.t(), DateTime.t(), term(), struct()) :: t()
  def append(key, %DateTime{} = due, source, event) when is_binary(key) and is_struct(event),
    do: %__MODULE__{key: key, due: due, source: source, event: event}
end
