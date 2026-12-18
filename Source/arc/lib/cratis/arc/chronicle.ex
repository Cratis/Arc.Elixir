# Copyright (c) Cratis. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

defmodule Cratis.Arc.Chronicle do
  @moduledoc """
  Appends the events a command returned to Chronicle: to production, or to the event store of the
  [rehearsal](`Cratis.Arc.Chronicle.Rehearsals`) the command runs in, registered with its merge setting first.

  A command may also return `Cratis.Arc.Schedule`s: events for Chronicle to append when they are due. They go
  in one append with the events (`Cratis.Chronicle.EventSequences.EventLog.append_many_with_schedules/3`), which
  Chronicle commits in one transaction, so the events and the schedules exist together or not at all.

  Events are grouped by event source id, in the order returned, and each group is appended
  atomically (`Cratis.Chronicle.append_with_result/3` for one event, `append_many_with_result/3` for several). Constraint and concurrency violations
  become validation results (`"constraintViolation"`, `"concurrencyViolation"`) so a client can
  show them like any other rejection.
  """

  require Logger

  alias Cratis.Arc.{Context, Schedule, Validation}

  alias Cratis.Chronicle.EventSequences.{
    AppendResult,
    EventForEventSourceId,
    EventLog,
    ScheduledEvent
  }

  @routing_fields [:event_source_type, :event_stream_type, :event_stream_id, :subject, :tags]

  @doc """
  Appends `events` for a command whose key is `default_source`, with optional command `routing` defaults.

  Returns `:ok` or `{:error, results}`.
  """
  @spec append(term(), String.t() | nil, Context.t()) ::
          :ok | {:error, [Cratis.Arc.ValidationResult.t()]}
  @spec append(term(), String.t() | nil, Context.t(), keyword()) ::
          :ok | {:error, [Cratis.Arc.ValidationResult.t()]}
  def append(events, default_source, %Context{} = ctx, routing \\ []) do
    routing = Keyword.take(routing, @routing_fields)

    case events |> List.wrap() |> Enum.split_with(&match?(%Schedule{}, &1)) do
      {[], events} -> append_events(events, default_source, ctx, routing)
      batch -> append_with_schedules(batch, default_source, ctx, routing)
    end
  end

  defp append_events(events, default_source, ctx, routing) do
    events
    |> Enum.reduce_while({:ok, []}, fn event, {:ok, acc} ->
      case target(event, default_source) do
        {:ok, pair} -> {:cont, {:ok, [pair | acc]}}
        :error -> {:halt, :no_source}
      end
    end)
    |> case do
      :no_source ->
        {:error, [no_source()]}

      {:ok, pairs} ->
        Cratis.Arc.Chronicle.Rehearsals.ensure_registered(ctx)
        pairs |> Enum.reverse() |> group() |> append_groups(ctx, routing)
    end
  end

  # Events and schedules go in one append, which Chronicle commits in one transaction. The append is for one
  # event log, so the events and the schedules are sent together whatever their event sources are.
  defp append_with_schedules({schedules, events}, default_source, ctx, routing) do
    with {:ok, entries} <- entries(events, default_source, routing),
         {:ok, scheduled} <- scheduled(schedules, default_source, routing) do
      Cratis.Arc.Chronicle.Rehearsals.ensure_registered(ctx)

      case EventLog.append_many_with_schedules(entries, scheduled, options(ctx)) do
        {:ok, _results} ->
          :ok

        {:error, {:constraint_violations, violations}} ->
          {:error, constraint_errors(violations)}

        {:error, {:concurrency_violations, violations}} ->
          {:error, concurrency_errors(violations)}

        {:error, {:append_errors, errors}} ->
          {:error, schedule_errors(errors)}

        {:error, reason} ->
          {:error, [failure(reason)]}
      end
    else
      :no_source -> {:error, [no_source()]}
    end
  end

  defp entries(events, default_source, routing) do
    Enum.reduce_while(events, {:ok, []}, fn event, {:ok, acc} ->
      case target(event, default_source) do
        {:ok, {source, event}} ->
          entry =
            struct(EventForEventSourceId, [event_source_id: source, event: event] ++ routing)

          {:cont, {:ok, [entry | acc]}}

        :error ->
          {:halt, :no_source}
      end
    end)
    |> then(fn
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      other -> other
    end)
  end

  defp scheduled(schedules, default_source, routing) do
    Enum.reduce_while(schedules, {:ok, []}, fn %Schedule{} = schedule, {:ok, acc} ->
      case schedule_source(schedule, default_source) do
        nil ->
          {:halt, :no_source}

        source ->
          entry_opts = Keyword.merge(routing, Keyword.take(schedule.routing, @routing_fields))

          scheduled =
            ScheduledEvent.new(schedule.key, schedule.due, source, schedule.event, entry_opts)

          {:cont, {:ok, [scheduled | acc]}}
      end
    end)
    |> then(fn
      {:ok, scheduled} -> {:ok, Enum.reverse(scheduled)}
      other -> other
    end)
  end

  defp schedule_source(%Schedule{source: nil}, default) when is_binary(default), do: default
  defp schedule_source(%Schedule{source: nil}, _default), do: nil
  defp schedule_source(%Schedule{source: source}, _default), do: source_id(source)

  defp no_source do
    Validation.error(
      "The command returned an event but declares no key field and gave no event source id.",
      [],
      reason: "frameworkFailure"
    )
  end

  # A refusal of the schedules carries "SchedulesRefused" or "SchedulesDelivering" first, then the reasons.
  defp schedule_errors(["SchedulesDelivering" | _]),
    do: [
      Validation.error(
        "A schedule of this command is being delivered right now. Try again in a moment.",
        [],
        reason: "schedulesDelivering"
      )
    ]

  defp schedule_errors(["SchedulesRefused" | reasons]),
    do: [
      Validation.error(
        "A schedule of this command was refused: #{Enum.join(reasons, " ")}",
        [],
        reason: "schedulesRefused"
      )
    ]

  defp schedule_errors(errors),
    do: for(e <- errors, do: Validation.error(e, [], reason: "frameworkFailure"))

  defp target({source, event}, _default) when is_struct(event),
    do: {:ok, {source_id(source), event}}

  defp target(event, nil) when is_struct(event), do: :error
  defp target(event, default) when is_struct(event), do: {:ok, {default, event}}

  defp group(pairs) do
    pairs
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn chunk -> {elem(hd(chunk), 0), Enum.map(chunk, &elem(&1, 1))} end)
  end

  defp append_groups(groups, ctx, routing) do
    Enum.reduce_while(groups, :ok, fn {source, events}, :ok ->
      case append_group(source, events, routing ++ options(ctx)) do
        {:ok, _result} -> {:cont, :ok}
        {:error, %AppendResult{} = result} -> {:halt, {:error, violations(result)}}
        {:error, reason} -> {:halt, {:error, [failure(reason)]}}
      end
    end)
  end

  # A single event takes the single-event path; several append atomically in one call.
  defp append_group(source, [event], opts),
    do: Cratis.Chronicle.append_with_result(source, event, opts)

  defp append_group(source, events, opts),
    do: Cratis.Chronicle.append_many_with_result(source, events, opts)

  @doc false
  @spec options(Cratis.Arc.Context.t()) :: keyword()
  def options(ctx) do
    base = [correlation_id: ctx.correlation_id]

    identity =
      case ctx.principal do
        %{authenticated?: true, actor: %{id: actor_id, name: actor_name}, id: id, name: name} ->
          [
            identity:
              Cratis.Chronicle.Identity.new(
                actor_id,
                actor_name || actor_id,
                "",
                Cratis.Chronicle.Identity.new(id, name || id)
              )
          ]

        %{authenticated?: true, id: id, name: name} ->
          [identity: Cratis.Chronicle.Identity.new(id, name || id)]

        _ ->
          []
      end

    ctx.chronicle ++ base ++ identity
  end

  defp constraint_errors(violations) do
    for v <- violations do
      Validation.error(Map.get(v, :message, Map.get(v, :Message, "")), [],
        reason: "constraintViolation",
        reason_detail: Map.get(v, :constraint_name, Map.get(v, :ConstraintName))
      )
    end
  end

  defp concurrency_errors(violations) do
    for v <- violations do
      Validation.error(
        "The event source '#{Map.get(v, :event_source_id, Map.get(v, :EventSourceId, ""))}' changed since it was read.",
        [],
        reason: "concurrencyViolation"
      )
    end
  end

  defp violations(%AppendResult{} = result) do
    constraint = constraint_errors(result.constraint_violations)
    concurrency = concurrency_errors(result.concurrency_violations)

    other = for e <- result.errors, do: Validation.error(e, [], reason: "frameworkFailure")

    case constraint ++ concurrency ++ other do
      [] -> [Validation.error("Chronicle rejected the append.", [], reason: "frameworkFailure")]
      list -> list
    end
  end

  defp failure(reason) do
    Logger.error("Arc could not append events to Chronicle: #{inspect(reason)}")
    Validation.error("The events could not be recorded.", [], reason: "frameworkFailure")
  end

  @doc false
  @spec source_id(term()) :: String.t()
  def source_id(%{value: value}), do: source_id(value)
  def source_id(value) when is_binary(value), do: value
  def source_id(value), do: to_string(value)
end
